#!/usr/bin/env bash
# lib.sh – wspólne funkcje skryptów pomiarowych.
# Nie uruchamiaj bezpośrednio: ładuje go scripts/run.sh (source).

export LC_ALL=C   # stały format liczb i komunikatów narzędzi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESULTS="${RESULTS:-$ROOT/results}"

# --- Parametry pomiaru (można nadpisać zmiennymi środowiskowymi) -------------
INTERVAL_US="${INTERVAL_US:-1000}"   # okres wątku pomiarowego cyclictest [µs]
HIST_MAX_US="${HIST_MAX_US:-1000}"   # zakres histogramu [µs]; wyższe wartości = przepełnienia
RT_PRIO="${RT_PRIO:-80}"             # priorytet SCHED_FIFO
ISO_CPU="${ISO_CPU:-3}"              # rdzeń pomiarowy w scenariuszu F
WARMUP_S="${WARMUP_S:-10}"           # obciążenie startuje tyle sekund przed pomiarem
COOLDOWN_S="${COOLDOWN_S:-30}"       # przerwa między przebiegami
RTLA_US="${RTLA_US:-100}"            # próg zatrzymania rtla timerlat (scenariusz D) [µs]
RTLA_SECS="${RTLA_SECS:-600}"        # maks. czas rtla timerlat (scenariusz D) [s]

LOAD_PID=""
CT_PID=""
IRQBALANCE_WAS_ACTIVE=0

# --- Komunikaty --------------------------------------------------------------
log()  { printf '[%(%H:%M:%S)T] %s\n' -1 "$*" | tee -a "${LOG_FILE:-/dev/null}"; }
warn() { log "UWAGA: $*"; }
die()  { log "BŁĄD: $*"; exit 1; }

# --- Pomocnicze --------------------------------------------------------------
to_seconds() {  # 30s | 10m | 1h | 45  ->  liczba sekund
  local v="$1"
  [[ $v =~ ^([0-9]+)([smh]?)$ ]] || { echo "Nieprawidłowy czas: '$v' (użyj np. 30s, 10m, 1h)" >&2; return 1; }
  local n="${BASH_REMATCH[1]}"
  case "${BASH_REMATCH[2]}" in
    m) echo $(( n * 60 )) ;;
    h) echo $(( n * 3600 )) ;;
    *) echo "$n" ;;
  esac
}

fmt_dur() { local s="$1"; if (( s >= 60 )); then printf '%d min %d s' $((s / 60)) $((s % 60)); else printf '%d s' "$s"; fi; }

require_root() { [[ $EUID -eq 0 ]] || die "Uruchom przez sudo, np.: sudo $0 ${*:-help}"; }

require_cmds() {
  local c missing=()
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  (( ${#missing[@]} == 0 )) || die "Brak programów: ${missing[*]}. Fedora: sudo dnf install rt-tests stress-ng perf rtla trace-cmd kernelshark"
}

# Rozwija listę CPU w formacie jądra ("0-2,5") do listy liczb oddzielonych spacjami.
expand_cpus() {
  local part a b i out=()
  local -a parts
  IFS=, read -ra parts <<< "$1"
  for part in "${parts[@]}"; do
    [[ -z $part ]] && continue
    if [[ $part == *-* ]]; then
      a=${part%-*}; b=${part#*-}
      for (( i = a; i <= b; i++ )); do out+=("$i"); done
    else
      out+=("$part")
    fi
  done
  echo "${out[*]}"
}

cpu_in_list() {  # cpu_in_list 3 "1,3-5"
  local c
  for c in $(expand_cpus "$2"); do [[ $c == "$1" ]] && return 0; done
  return 1
}

# --- Stan systemu ------------------------------------------------------------
# Aktywny model wywłaszczania: none | voluntary | full | lazy | rt | unknown
preempt_model() {
  if [[ -n ${MODEL:-} ]]; then echo "$MODEL"; return; fi          # ręczne nadpisanie
  if uname -v | grep 'PREEMPT_RT' >/dev/null; then echo rt; return; fi
  local m=""
  local f=/sys/kernel/debug/sched/preempt
  if [[ -r $f ]]; then m=$(grep -o '([a-z]*)' "$f" 2>/dev/null | tr -d '()' || true); fi
  if [[ -z $m ]]; then
    m=$(journalctl -k -b 0 --no-pager 2>/dev/null | grep -o 'Dynamic Preempt: [a-z]*' | tail -1 | awk '{print $3}' || true)
  fi
  if [[ -z $m ]]; then
    m=$(dmesg 2>/dev/null | grep -o 'Dynamic Preempt: [a-z]*' | tail -1 | awk '{print $3}' || true)
  fi
  echo "${m:-unknown}"
}

lockdown_state() {
  local f=/sys/kernel/security/lockdown s=""
  [[ -r $f ]] && s=$(grep -o '\[[a-z]*\]' "$f" 2>/dev/null | tr -d '[]' || true)
  echo "${s:-unknown}"
}

isolated_cpus() { cat /sys/devices/system/cpu/isolated 2>/dev/null || true; }

ac_online() {
  local f
  for f in /sys/class/power_supply/*/type; do
    [[ -r $f && $(cat "$f") == Mains ]] && { cat "${f%/type}/online" 2>/dev/null; return; }
  done
  echo "n/a"
}

# Zapisuje metadane przebiegu w formacie "klucz: wartość" (czyta je plot.py).
write_meta() {  # write_meta <plik> klucz=wartość ...
  local f="$1" kv; shift
  {
    echo "date: $(date --iso-8601=seconds)"
    for kv in "$@"; do echo "${kv%%=*}: ${kv#*=}"; done
    echo "kernel: $(uname -r)"
    echo "uname: $(uname -a)"
    echo "cmdline: $(cat /proc/cmdline)"
    echo "preempt_model: $(preempt_model)"
    echo "lockdown: $(lockdown_state)"
    echo "isolated_cpus: $(isolated_cpus)"
    echo "cpu_model: $(lscpu 2>/dev/null | sed -n 's/^Model name:[[:space:]]*//p' | head -1)"
    echo "cpus_online: $(getconf _NPROCESSORS_ONLN)"
    echo "governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo n/a)"
    echo "power_profile: $(powerprofilesctl get 2>/dev/null || echo n/a)"
    echo "ac_online: $(ac_online)"
    echo "irqbalance: $(systemctl is-active irqbalance 2>/dev/null || true)"
    echo "sched_rt_runtime_us: $(cat /proc/sys/kernel/sched_rt_runtime_us 2>/dev/null || echo n/a)"
    echo "rt_tests: $(rpm -q rt-tests 2>/dev/null || echo n/a)"
    echo "stress_ng: $(stress-ng --version 2>/dev/null | head -1 || echo n/a)"
  } > "$f"
}

# --- irqbalance --------------------------------------------------------------
irqbalance_stop() {
  if systemctl is-active --quiet irqbalance 2>/dev/null; then
    if systemctl stop irqbalance; then
      IRQBALANCE_WAS_ACTIVE=1
      log "irqbalance zatrzymany na czas pomiarów"
    else
      warn "Nie udało się zatrzymać irqbalance"
    fi
  fi
  return 0
}

irqbalance_restore() {
  if (( IRQBALANCE_WAS_ACTIVE )); then
    systemctl start irqbalance && log "irqbalance uruchomiony ponownie" || warn "Uruchom ręcznie: sudo systemctl start irqbalance"
    IRQBALANCE_WAS_ACTIVE=0
  fi
}

# --- Obciążenie (stress-ng) --------------------------------------------------
# grep bez -q: -q kończy czytanie wcześniej, a przy pipefail SIGPIPE dałby fałszywy błąd
have_stressor() { stress-ng --stressors 2>/dev/null | tr ' ' '\n' | grep -x "$1" >/dev/null; }

io_stressor() {  # nowsze stress-ng mogą nazywać stresor sync() "iosync"
  if have_stressor io; then echo io; elif have_stressor iosync; then echo iosync; else echo ""; fi
}

start_load() {  # start_load <none|cpu|io|mixed> <czas_całkowity_s>
  local kind="$1" secs="$2" io args=()
  io=$(io_stressor)
  case "$kind" in
    none)  return 0 ;;
    cpu)   args=(--cpu 0) ;;
    io)    args=(--vm 2 --vm-bytes 25%) ;;
    mixed) args=(--cpu 0 --vm 2 --vm-bytes 25%) ;;
    *) die "Nieznany rodzaj obciążenia: $kind" ;;
  esac
  if [[ $kind == io || $kind == mixed ]]; then
    if [[ -n $io ]]; then args+=("--$io" 2); else warn "stress-ng nie ma stresora io/iosync – obciążenie I/O pominięte"; fi
  fi
  stress-ng "${args[@]}" --timeout "${secs}s" --quiet >/dev/null 2>&1 &
  LOAD_PID=$!
  log "Obciążenie '$kind': stress-ng ${args[*]} (PID $LOAD_PID), rozgrzewka ${WARMUP_S} s"
  sleep "$WARMUP_S"
  kill -0 "$LOAD_PID" 2>/dev/null || die "stress-ng zakończył się od razu. Sprawdź ręcznie: stress-ng ${args[*]} --timeout 5s"
}

stop_load() {  # INT, potem TERM, na końcu KILL – każdy sygnał ma 5 s na zadziałanie
  [[ -n $LOAD_PID ]] || return 0
  local sig i
  for sig in INT TERM KILL; do
    kill -"$sig" "$LOAD_PID" 2>/dev/null || break
    for (( i = 0; i < 50; i++ )); do
      kill -0 "$LOAD_PID" 2>/dev/null || break 2
      sleep 0.1
    done
  done
  wait "$LOAD_PID" 2>/dev/null || true
  # osierocone procesy robocze stress-ng (gdy potrzebny był KILL)
  if pgrep -f '^stress-ng' >/dev/null 2>&1; then pkill -KILL -f '^stress-ng' 2>/dev/null || true; fi
  LOAD_PID=""
}

# --- cyclictest --------------------------------------------------------------
# run_cyclictest <nazwa_bazowa> <other|fifo> <sekundy> [cpu]
# Bez cpu: jeden wątek na każdy rdzeń, każdy przypięty do swojego (-t -a).
# Z cpu: jeden wątek przypięty do wskazanego rdzenia.
run_cyclictest() {
  local base="$1" policy="$2" secs="$3" cpu="${4:-}" rc=0
  local -a args=(-m -i "$INTERVAL_US" -h "$HIST_MAX_US" -D "$secs" -q)
  if [[ -n $cpu ]]; then args+=(-t1 "-a$cpu"); else args+=(-t -a); fi
  case "$policy" in
    other) ;;                             # bez -p cyclictest używa SCHED_OTHER
    fifo)  args+=(-p "$RT_PRIO") ;;
    *) die "Nieznana polityka: $policy" ;;
  esac
  if cyclictest --help 2>&1 | grep -- '--json' >/dev/null; then args+=("--json=$RESULTS/$base.json"); fi

  log "cyclictest ${args[*]}"
  cyclictest "${args[@]}" > "$RESULTS/$base.txt" 2> "$RESULTS/$base.err" &
  CT_PID=$!
  # Kontrola: jaką politykę i priorytet faktycznie mają wątki (zapis po 3 s).
  ( sleep 3; ps -eLo tid,cls,rtprio,psr,comm | awk 'NR==1 || $5=="cyclictest"' > "$RESULTS/$base.threads.txt" ) &
  wait "$CT_PID" || rc=$?
  CT_PID=""
  [[ -s $RESULTS/$base.err ]] || rm -f "$RESULTS/$base.err"
  (( rc == 0 )) || warn "cyclictest zakończył się kodem $rc – zobacz $RESULTS/$base.err"
  grep -q '^# Max Latencies' "$RESULTS/$base.txt" || warn "W $base.txt brak podsumowania histogramu"
}

print_summary() {  # krótkie podsumowanie z pliku wyników
  grep -E '^# (Min|Avg|Max) Latencies|^# Histogram Overflows' "$1" 2>/dev/null | while read -r line; do log "  $line"; done || true
}

# --- Sprzątanie --------------------------------------------------------------
fix_owner() {
  if [[ -n ${SUDO_USER:-} && -d $RESULTS ]]; then chown -R "$SUDO_USER:" "$RESULTS" 2>/dev/null || true; fi
}

cleanup() {
  local rc=$?
  trap - EXIT
  if [[ -n $CT_PID ]]; then kill -INT "$CT_PID" 2>/dev/null || true; fi
  stop_load
  irqbalance_restore
  fix_owner
  exit "$rc"
}
