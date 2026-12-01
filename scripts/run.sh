#!/usr/bin/env bash
# run.sh – pomiary latencji planisty (scenariusze A–G z dokumentu z teorią).
#
#   sudo ./scripts/run.sh check                 sprawdzenie systemu przed pomiarami
#   sudo ./scripts/run.sh boot1                 uruchomienie 1: A, B, C i F bez izolacji (~2 h)
#   sudo ./scripts/run.sh boot2                 uruchomienie 2 (drugi model preempt=): E (~40 min)
#   sudo ./scripts/run.sh boot3                 uruchomienie 3 (isolcpus): F z izolacją (~20 min)
#   sudo ./scripts/run.sh diagnose              scenariusz D: perf sched, trace-cmd, rtla timerlat
#   sudo ./scripts/run.sh deadline              scenariusz G (opcjonalny): cyclicdeadline
#   sudo ./scripts/run.sh scenario <A|B|C|E|F>  pojedynczy scenariusz
#
# Opcje:
#   --duration <czas>   nadpisuje czas każdego przebiegu, np. 30s do szybkiego testu
#   --out <katalog>     katalog wyników (domyślnie results/)
#   --force             nadpisuje istniejące wyniki (domyślnie gotowe przebiegi są pomijane)
#
# Zmienne środowiskowe (np. sudo ISO_CPU=2 ./scripts/run.sh boot1):
#   ISO_CPU, RT_PRIO, INTERVAL_US, HIST_MAX_US, WARMUP_S, COOLDOWN_S, RTLA_US, RTLA_SECS,
#   MODEL (ręczna nazwa modelu wywłaszczania, gdy automatyczne wykrycie zwróci "unknown").
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

# --- Argumenty -----------------------------------------------------------------
CMD="${1:-help}"; shift || true
SCEN_ARG=""
if [[ $CMD == scenario ]]; then SCEN_ARG="${1:-}"; shift || true; fi
DURATION_OVERRIDE=""
FORCE="${FORCE:-0}"
while (( $# )); do
  case "$1" in
    --duration) DURATION_OVERRIDE="$(to_seconds "${2:?podaj czas, np. 30s}")"; shift 2 ;;
    --out)      RESULTS="$(realpath -m "${2:?podaj katalog}")"; shift 2 ;;
    --force)    FORCE=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "Nieznana opcja: $1"; usage; exit 1 ;;
  esac
done

dur() {  # dur <domyślny_czas> -> sekundy (z uwzględnieniem --duration)
  if [[ -n $DURATION_OVERRIDE ]]; then echo "$DURATION_OVERRIDE"; else to_seconds "$1"; fi
}

iso_variant() {
  if cpu_in_list "$ISO_CPU" "$(isolated_cpus)"; then echo "cpu${ISO_CPU}-iso"; else echo "cpu${ISO_CPU}-noiso"; fi
}

# --- Jeden przebieg ------------------------------------------------------------
# run_one <scenariusz> <other|fifo> <none|cpu|io|mixed> <sekundy> [cpu] [wariant]
run_one() {
  local scen="$1" policy="$2" load="$3" secs="$4" cpu="${5:-}" variant="${6:-}"
  local model base prio=0
  model=$(preempt_model)
  base="${scen}_${policy}_${load}${variant:+_$variant}_${model}"
  [[ $policy == fifo ]] && prio="$RT_PRIO"

  if [[ -s $RESULTS/$base.txt && $FORCE != 1 ]]; then
    log "Pomijam $base – wynik już istnieje (--force nadpisuje)"
    return 0
  fi
  log "=== $base ($(fmt_dur "$secs")) ==="
  write_meta "$RESULTS/$base.meta.txt" \
    scenario="$scen" policy="$policy" load="$load" variant="$variant" \
    duration_s="$secs" interval_us="$INTERVAL_US" hist_max_us="$HIST_MAX_US" \
    rt_prio="$prio" cpu="${cpu:-all}"
  start_load "$load" $(( secs + WARMUP_S + 30 ))
  run_cyclictest "$base" "$policy" "$secs" "$cpu"
  stop_load
  print_summary "$RESULTS/$base.txt"
  log "Przerwa ${COOLDOWN_S} s"
  sleep "$COOLDOWN_S"
}

scenario() {
  case "$1" in
    A) local d; d=$(dur 10m)
       run_one A other none "$d"; run_one A fifo none "$d" ;;
    B|E) local d; d=$(dur 20m)
       run_one "$1" other mixed "$d"; run_one "$1" fifo mixed "$d" ;;
    C) local d; d=$(dur 20m)
       run_one C fifo cpu "$d"; run_one C fifo io "$d" ;;
    F) local d; d=$(dur 20m)
       (( ISO_CPU < $(getconf _NPROCESSORS_ONLN) )) || die "ISO_CPU=$ISO_CPU – ten komputer nie ma takiego rdzenia"
       run_one F fifo mixed "$d" "$ISO_CPU" "$(iso_variant)" ;;
    *) die "Nieznany scenariusz: '$1' (dostępne: A, B, C, E, F; D = diagnose, G = deadline)" ;;
  esac
}

# --- Scenariusz D: diagnoza ------------------------------------------------------
diagnose() {
  require_cmds perf trace-cmd rtla
  local model dir ct_pid
  model=$(preempt_model)
  dir="$RESULTS/D_$model"
  mkdir -p "$dir"
  log "=== D: diagnoza pod obciążeniem mieszanym → $dir ==="
  write_meta "$dir/meta.txt" scenario=D load=mixed rtla_threshold_us="$RTLA_US" rt_prio="$RT_PRIO"
  start_load mixed $(( 60 + RTLA_SECS + 60 ))

  log "1/3 perf sched: 10 s zapisu, w tle cyclictest SCHED_FIFO jako obserwowane zadanie RT"
  cyclictest -m -t -a -p "$RT_PRIO" -i "$INTERVAL_US" -D 15 -q > "$dir/cyclictest_during_perf.txt" 2>&1 &
  CT_PID=$!; ct_pid=$CT_PID
  sleep 2
  ( cd "$dir" && perf sched record -- sleep 10 ) > "$dir/perf_record.log" 2>&1 || warn "perf sched record: zobacz $dir/perf_record.log"
  wait "$CT_PID" || true; CT_PID=""
  ( cd "$dir" && perf sched latency --sort max ) > "$dir/perf_latency.txt" 2>&1 || warn "perf sched latency nie powiódł się"
  ( cd "$dir" && perf sched timehist -p "$ct_pid" ) > "$dir/perf_timehist_cyclictest.txt" 2>&1 || warn "perf sched timehist nie powiódł się"
  log "Najdłużej czekające zadania (perf sched latency --sort max):"
  { grep -E '\|' "$dir/perf_latency.txt" | head -14 | while IFS= read -r l; do log "  $l"; done; } || true

  log "2/3 trace-cmd: 5 s zdarzeń planisty i przerwań (do obejrzenia w KernelShark)"
  cyclictest -m -t -a -p "$RT_PRIO" -i "$INTERVAL_US" -D 8 -q > /dev/null 2>&1 &
  CT_PID=$!
  sleep 1
  ( cd "$dir" && trace-cmd record -e sched:sched_switch -e sched:sched_wakeup -e irq sleep 5 ) \
    > "$dir/trace_cmd.log" 2>&1 || warn "trace-cmd record: zobacz $dir/trace_cmd.log"
  wait "$CT_PID" || true; CT_PID=""

  log "3/3 rtla timerlat: zatrzyma się, gdy latencja wątku przekroczy ${RTLA_US} µs (maks. $(fmt_dur "$RTLA_SECS"))"
  ( cd "$dir" && rtla timerlat top -q -d "${RTLA_SECS}s" --dma-latency 0 -a "$RTLA_US" ) \
    > "$dir/rtla_timerlat.txt" 2>&1 || true
  tail -n 25 "$dir/rtla_timerlat.txt" | while IFS= read -r l; do log "  $l"; done

  stop_load
  log "Gotowe. Oś czasu: kernelshark $dir/trace.dat"
}

# --- Scenariusz G: SCHED_DEADLINE (eksperymentalny) --------------------------------
deadline() {
  require_cmds cyclicdeadline
  local model base secs
  model=$(preempt_model)
  secs=$(dur 20m)
  base="G_deadline_mixed_${model}"
  if [[ -s $RESULTS/$base.txt && $FORCE != 1 ]]; then log "Pomijam $base – wynik już istnieje"; return 0; fi
  log "=== $base ($(fmt_dur "$secs")) – scenariusz eksperymentalny ==="
  write_meta "$RESULTS/$base.meta.txt" scenario=G policy=deadline load=mixed variant= duration_s="$secs"
  start_load mixed $(( secs + WARMUP_S + 30 ))
  # Czas trwania przez timeout (SIGINT kończy pomiar i wypisuje podsumowanie), bo opcje
  # cyclicdeadline różnią się między wersjami rt-tests.
  timeout --signal=INT --kill-after=10 "${secs}s" cyclicdeadline > "$RESULTS/$base.txt" 2>&1 || true
  stop_load
  if ! grep -q 'Max' "$RESULTS/$base.txt"; then
    warn "cyclicdeadline nie dał wyników (częsty powód: brak obsługi cpuset w cgroup v2). Scenariusz G możesz pominąć."
  fi
}

# --- Sprawdzenie środowiska ----------------------------------------------------------
check_env() {
  local ok="[ OK ]" no="[UWAGA]" c v n iso sib
  echo "== Narzędzia =="
  for c in cyclictest stress-ng perf rtla trace-cmd kernelshark python3; do
    if command -v "$c" >/dev/null 2>&1; then echo "$ok $c"; else echo "$no brak: $c"; fi
  done
  if python3 -c 'import matplotlib, numpy' 2>/dev/null; then echo "$ok python3: matplotlib, numpy"
  else echo "$no brak modułów Pythona: sudo dnf install python3-matplotlib python3-numpy"; fi
  if command -v stress-ng >/dev/null 2>&1; then
    v=$(io_stressor); [[ -n $v ]] && echo "$ok stresor I/O: $v" || echo "$no stress-ng bez stresora io/iosync"
  fi

  echo; echo "== Uprawnienia i środowisko =="
  [[ $EUID -eq 0 ]] && echo "$ok uruchomione jako root" || echo "$no uruchom przez sudo (część odczytów wymaga roota)"
  v=$(systemd-detect-virt 2>/dev/null || true)
  [[ -z $v || $v == none ]] && echo "$ok sprzęt fizyczny (bez wirtualizacji)" || echo "$no wirtualizacja: $v – wyniki będą zaburzone przez hipernadzorcę"

  echo; echo "== Jądro =="
  echo "     wersja: $(uname -r)"
  echo "     model wywłaszczania: $(preempt_model)"
  echo "     lockdown: $(lockdown_state)  (integrity = zmiana modelu tylko przez parametr startowy)"
  echo "     RT throttling: $(cat /proc/sys/kernel/sched_rt_runtime_us 2>/dev/null) µs na $(cat /proc/sys/kernel/sched_rt_period_us 2>/dev/null) µs"
  echo "     parametry startowe: $(cat /proc/cmdline)"

  echo; echo "== Procesor =="
  n=$(getconf _NPROCESSORS_ONLN)
  iso=$(isolated_cpus)
  echo "     rdzenie logiczne online: $n"
  echo "     izolowane CPU: ${iso:-brak}"
  if (( ISO_CPU < n )); then
    sib=$(cat "/sys/devices/system/cpu/cpu$ISO_CPU/topology/thread_siblings_list" 2>/dev/null || echo "$ISO_CPU")
    echo "     rdzeń do scenariusza F: CPU $ISO_CPU (rdzeń fizyczny dzielą: $sib)"
  else
    echo "$no ISO_CPU=$ISO_CPU nie istnieje – ustaw np. ISO_CPU=1"
  fi
  echo "     governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo n/a)"

  echo; echo "== Zasilanie i usługi =="
  v=$(ac_online)
  [[ $v == 1 ]] && echo "$ok zasilacz podłączony" || echo "$no zasilacz: $v – podłącz ładowarkę"
  v=$(powerprofilesctl get 2>/dev/null || echo n/a)
  [[ $v == performance ]] && echo "$ok profil energii: performance" || echo "$no profil energii: $v – ustaw: powerprofilesctl set performance"
  v=$(systemctl is-active irqbalance 2>/dev/null || true)
  echo "     irqbalance: ${v:-n/a} (skrypt zatrzyma go na czas pomiarów i potem uruchomi)"

  echo; echo "== Inne programy =="
  local busy=()
  for c in firefox chrome chromium code steam discord slack spotify teams thunderbird; do
    pgrep -x "$c" >/dev/null 2>&1 && busy+=("$c")
  done
  (( ${#busy[@]} )) && echo "$no działają: ${busy[*]} – zamknij je przed pomiarami" || echo "$ok nie widać typowych ciężkich aplikacji"

  echo; echo "== Wyniki =="
  echo "     katalog: $RESULTS"
  ls "$RESULTS"/*.txt >/dev/null 2>&1 && echo "     istniejące pliki: $(ls "$RESULTS" | grep -c '\.txt$')" || echo "     brak wcześniejszych wyników"
}

# --- Przygotowanie długich pomiarów -----------------------------------------------
prepare() {
  require_root "$CMD"
  require_cmds cyclictest stress-ng
  mkdir -p "$RESULTS"
  LOG_FILE="$RESULTS/run_$(date +%Y%m%d_%H%M%S)_${CMD}.log"
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  log "Start: $CMD | model wywłaszczania: $(preempt_model) | wyniki: $RESULTS"
  [[ $(preempt_model) == unknown ]] && warn "Nie wykryto modelu wywłaszczania – podaj go ręcznie, np. sudo MODEL=lazy $0 $CMD"
  irqbalance_stop
}

# Długie pomiary nie mogą zostać przerwane uśpieniem laptopa ani zamknięciem klapy:
# skrypt uruchamia się ponownie pod systemd-inhibit z tymi samymi argumentami.
inhibit_sleep() {
  if [[ -z ${RT_INHIBITED:-} ]] && command -v systemd-inhibit >/dev/null 2>&1 \
     && systemd-inhibit --what=sleep --who=rt-latency --why=test true >/dev/null 2>&1; then
    local -a args=("$CMD")
    if [[ -n $SCEN_ARG ]]; then args+=("$SCEN_ARG"); fi
    if [[ -n $DURATION_OVERRIDE ]]; then args+=(--duration "$DURATION_OVERRIDE"); fi
    args+=(--out "$RESULTS")
    if (( FORCE )); then args+=(--force); fi
    export RT_INHIBITED=1
    exec systemd-inhibit --what=sleep:idle:handle-lid-switch --who=rt-latency \
      --why="Pomiary latencji planisty" --mode=block "$0" "${args[@]}"
  fi
  return 0
}

start_long() { require_root "$CMD"; inhibit_sleep; prepare; }

# --- Główne polecenia ----------------------------------------------------------------
case "$CMD" in
  help|-h|--help) usage ;;
  check) check_env ;;
  boot1)
    start_long
    [[ -n $(isolated_cpus) ]] && warn "Są izolowane CPU ($(isolated_cpus)) – uruchomienie 1 powinno być bez isolcpus"
    scenario A; scenario B; scenario C; scenario F
    log "Uruchomienie 1 zakończone. Dalej: diagnose, potem sudo ./scripts/boot.sh model <drugi model> i restart." ;;
  boot2)
    start_long
    cur=$(preempt_model)
    if ls "$RESULTS"/B_fifo_mixed_"$cur".txt >/dev/null 2>&1; then
      die "Scenariusz B ma już wyniki dla modelu '$cur'. Zmień model: sudo ./scripts/boot.sh model <full|lazy> i uruchom ponownie komputer."
    fi
    scenario E
    log "Uruchomienie 2 zakończone. Dalej: sudo ./scripts/boot.sh reset && sudo ./scripts/boot.sh iso $ISO_CPU, potem restart." ;;
  boot3)
    start_long
    cpu_in_list "$ISO_CPU" "$(isolated_cpus)" || die "CPU $ISO_CPU nie jest izolowany. Najpierw: sudo ./scripts/boot.sh iso $ISO_CPU i restart."
    scenario F
    log "Uruchomienie 3 zakończone. Przywróć ustawienia: sudo ./scripts/boot.sh reset i restart." ;;
  scenario)
    [[ -n $SCEN_ARG ]] || die "Podaj scenariusz, np.: sudo $0 scenario B"
    start_long
    scenario "$SCEN_ARG" ;;
  diagnose) start_long; diagnose ;;
  deadline) start_long; deadline ;;
  *) echo "Nieznane polecenie: $CMD"; usage; exit 1 ;;
esac
