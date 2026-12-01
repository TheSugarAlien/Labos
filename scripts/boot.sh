#!/usr/bin/env bash
# boot.sh – parametry startowe jądra dla kolejnych uruchomień (Fedora, grubby).
# Zmienia tylko domyślny wpis rozruchowy. Działa po restarcie komputera.
#
#   sudo ./scripts/boot.sh status          bieżące parametry i model wywłaszczania
#   sudo ./scripts/boot.sh model <m>       ustawia preempt=<m> (full | lazy | none | voluntary)
#   sudo ./scripts/boot.sh iso [cpu]       izoluje rdzeń (domyślnie 3) razem z jego bliźniakiem SMT
#   sudo ./scripts/boot.sh reset           usuwa wszystko, co dodał ten skrypt
#
# Między uruchomieniami nie aktualizuj systemu: nowe jądro dostanie nowy wpis rozruchowy.
set -euo pipefail
export LC_ALL=C

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

[[ $EUID -eq 0 ]] || { echo "Uruchom przez sudo: sudo $0 ${*:-status}"; exit 1; }
command -v grubby >/dev/null || { echo "Brak programu grubby (w Fedorze jest domyślnie)."; exit 1; }

KEYS=(preempt isolcpus nohz_full irqaffinity)

default_args() { grubby --info=DEFAULT | sed -n 's/^args="\(.*\)"$/\1/p'; }

remove_keys() {  # remove_keys klucz... – usuwa z domyślnego wpisu argumenty z tymi kluczami
  local arg key
  local -a rm=()
  for arg in $(default_args); do
    for key in "$@"; do
      if [[ $arg == "$key" || $arg == "$key="* ]]; then rm+=("$arg"); fi
    done
  done
  if (( ${#rm[@]} )); then
    grubby --update-kernel=DEFAULT --remove-args="${rm[*]}"
    echo "Usunięto: ${rm[*]}"
  fi
}

expand_cpus() {  # "0-2,5" -> "0 1 2 5"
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

compress_cpus() {  # "0 1 2 5 6" -> "0-2,5-6"
  local -a cpus
  read -ra cpus <<< "$1"
  local out="" start="" prev="" c
  for c in "${cpus[@]}"; do
    if [[ -z $start ]]; then start=$c; prev=$c; continue; fi
    if (( c == prev + 1 )); then prev=$c; continue; fi
    out+="${out:+,}$start"; (( prev != start )) && out+="-$prev"
    start=$c; prev=$c
  done
  if [[ -n $start ]]; then out+="${out:+,}$start"; (( prev != start )) && out+="-$prev"; fi
  echo "$out"
}

print_status() {
  echo "Bieżący rozruch:   $(cat /proc/cmdline)"
  echo "Domyślny wpis:     $(default_args)"
  echo "Izolowane CPU:     $(cat /sys/devices/system/cpu/isolated 2>/dev/null || true)"
  echo -n "Model wywłaszczania: "
  if uname -v | grep PREEMPT_RT >/dev/null; then echo "PREEMPT_RT"
  else journalctl -k -b 0 --no-pager 2>/dev/null | grep -o 'Dynamic Preempt: [a-z]*' | tail -1 || echo "nie wykryto"; fi
  if [[ -r /sys/kernel/debug/sched/preempt ]] && cat /sys/kernel/debug/sched/preempt >/dev/null 2>&1; then
    echo "Dostępne modele:   $(cat /sys/kernel/debug/sched/preempt)"
  else
    echo "Dostępne modele:   debugfs niedostępny (lockdown: $(cat /sys/kernel/security/lockdown 2>/dev/null || echo ?))"
  fi
}

done_msg() {
  echo
  echo "Nowy domyślny wpis: $(default_args)"
  echo "Zmiana zadziała po restarcie: sudo reboot"
  echo "Po restarcie sprawdź: cat /proc/cmdline && sudo ./scripts/run.sh check"
}

CMD="${1:-status}"
case "$CMD" in
  status) print_status ;;
  model)
    m="${2:-}"
    [[ $m =~ ^(none|voluntary|full|lazy)$ ]] || { echo "Podaj model: full | lazy | none | voluntary"; exit 1; }
    remove_keys preempt
    grubby --update-kernel=DEFAULT --args="preempt=$m"
    echo "Ustawiono preempt=$m."
    echo "Jeśli po restarcie dmesg pokaże inny model, ta architektura go nie obsługuje (na x86: tylko full i lazy)."
    done_msg ;;
  iso)
    cpu="${2:-3}"
    n=$(getconf _NPROCESSORS_ONLN)
    [[ $cpu =~ ^[0-9]+$ ]] && (( cpu >= 1 && cpu < n )) || { echo "CPU musi być z zakresu 1..$((n - 1)) (CPU 0 zostaje dla systemu)"; exit 1; }
    sib=$(cat "/sys/devices/system/cpu/cpu$cpu/topology/thread_siblings_list" 2>/dev/null || echo "$cpu")
    iso_list=$(expand_cpus "$sib")
    rest=()
    for (( i = 0; i < n; i++ )); do
      [[ " $iso_list " == *" $i "* ]] || rest+=("$i")
    done
    (( ${#rest[@]} )) || { echo "Nie można izolować wszystkich rdzeni"; exit 1; }
    iso=$(compress_cpus "$iso_list")
    house=$(compress_cpus "${rest[*]}")
    remove_keys isolcpus nohz_full irqaffinity
    grubby --update-kernel=DEFAULT --args="isolcpus=$iso nohz_full=$iso irqaffinity=$house"
    echo "Izolowane: $iso (CPU $cpu i jego bliźniak SMT, jeśli jest). Przerwania i system: $house."
    done_msg ;;
  reset)
    remove_keys "${KEYS[@]}"
    done_msg ;;
  -h|--help|help) usage ;;
  *) echo "Nieznane polecenie: $CMD"; usage; exit 1 ;;
esac
