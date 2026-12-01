# Pomiar opóźnień planisty Linuksa: SCHED_OTHER kontra SCHED_FIFO

Materiały do prezentacji „Zarządzanie zasobami i planowanie RT w jądrach wbudowanych”. Repozytorium zawiera skrypty do pomiaru opóźnień planisty (cyclictest), diagnozy ich przyczyn (rtla, perf, trace-cmd), surowe wyniki i wykresy.

**Wynik w jednym zdaniu:** pod obciążeniem SCHED_FIFO obniża maksymalne opóźnienie około 20 razy (31 ms → 1,46 ms), ale najgorszy przypadek wyznacza sterownik grafiki, który wyłącza przerwania na około 1,2 ms, a tego żadna polityka planowania nie naprawi.

## Najważniejsze wyniki

Okres pomiaru 1 ms, wątek cyclictest na każdym z 16 rdzeni, SCHED_FIFO z priorytetem 80, histogram do 1000 µs.

| Scenariusz | Polityka | Obciążenie | Średnia [µs] | p99,9 [µs] | Max [µs] | Próbki ≥ 100 µs |
|---|---|---|---|---|---|---|
| A | SCHED_OTHER | brak | 49,7 | 53 | 2860 | 0,0089% |
| A | SCHED_FIFO | brak | 1,0 | 2 | 1443 | 0,0005% |
| B | SCHED_OTHER | mieszane | 60,3 | > 1000 | 31 035 | 2,6281% |
| B | SCHED_FIFO | mieszane | 2,8 | 75 | 1457 | 0,0210% |
| C | SCHED_FIFO | CPU | 2,2 | 6 | 1471 | 0,0004% |
| C | SCHED_FIFO | I/O + pamięć | 1,4 | 54 | 1467 | 0,0017% |
| F | SCHED_FIFO | mieszane, jeden wątek na CPU 3 | 3,0 | 79 | 526 | 0,0365% |

Wnioski:

1. **SCHED_FIFO działa:** pod obciążeniem maksimum jest około 20 razy niższe, a próbek powyżej 100 µs około 125 razy mniej.
2. **Timer slack:** zwykły wątek (SCHED_OTHER) ma średnio około 50 µs opóźnienia nawet bez obciążenia, bo jądro celowo przesuwa budziki zwykłych wątków o maksymalnie 50 µs (`/proc/self/timerslack_ns`). Wątków czasu rzeczywistego to nie dotyczy.
3. **Ogon SCHED_FIFO zależy od rodzaju obciążenia:** samo CPU prawie nie szkodzi (p99,9 = 6 µs), I/O i pamięć wydłużają ogon do 54–75 µs.
4. **Maksimum około 1,45 ms we wszystkich przebiegach SCHED_FIFO, także bez obciążenia.** `rtla timerlat` pokazał, że to opóźnienie przerwania: sterownik grafiki Intel (i915) podczas wyświetlania klatki trzyma spinlock z wyłączonymi przerwaniami (`drm_vblank_get`). Dzieje się to przed planistą, więc priorytet RT nie pomaga.

## System testowy

- Laptop z Fedorą, standardowe jądro (bez PREEMPT_RT), model wywłaszczania `preempt=lazy`
- 16 rdzeni logicznych, zintegrowana grafika Intel
- Obciążenie: `stress-ng` (CPU, I/O, pamięć)

Wersja jądra i parametry każdego przebiegu są zapisane w plikach `*.meta.txt` obok wyników.

## Wymagania

```bash
sudo dnf install realtime-tests stress-ng perf trace-cmd kernelshark rtla python3-numpy python3-matplotlib
```

`realtime-tests` zawiera `cyclictest`.

## Struktura

```
scripts/run.sh     pomiary: scenariusze, diagnoza, demo
scripts/boot.sh    parametry startowe jądra (model wywłaszczania, izolacja rdzenia)
scripts/lib.sh     funkcje wspólne
analysis/plot.py   histogramy, percentyle, tabela wyników (summary.md, summary.csv)
results/           surowe wyniki cyclictest, metadane, eksporty rtla i perf
demo/              nagranie zapasowe demo
```

## Jak uruchomić

Sprawdzenie systemu:

```bash
sudo ./scripts/run.sh check
```

Szybkie demo (około minuty): dwa przebiegi po 20 s, SCHED_OTHER i SCHED_FIFO pod obciążeniem mieszanym.

```bash
sudo COOLDOWN_S=0 WARMUP_S=5 ./scripts/run.sh scenario B --duration 20s --out results/demo --force
python3 analysis/plot.py results/demo --overlay --show
sudo rtla timerlat top -a 500
```

Pełne pomiary i wykresy:

```bash
sudo ./scripts/run.sh boot1                    # scenariusze A, B, C, F (około 2 h)
sudo RTLA_US=1000 ./scripts/run.sh diagnose    # perf sched, trace-cmd, rtla timerlat
python3 analysis/plot.py results/
```

Zmienne środowiskowe podaje się po `sudo`, bo inaczej `sudo` ich nie przekaże. Wszystkie opcje: `./scripts/run.sh --help`.

## Scenariusze

| | Co się zmienia | Status |
|---|---|---|
| A | SCHED_OTHER kontra SCHED_FIFO bez obciążenia, 10 min | wykonany |
| B | SCHED_OTHER kontra SCHED_FIFO pod obciążeniem mieszanym, 20 min | wykonany |
| C | SCHED_FIFO pod obciążeniem CPU oraz I/O z pamięcią, 20 min | wykonany |
| D | diagnoza: perf sched, trace-cmd, rtla timerlat | wykonany |
| E | inny model wywłaszczania (`preempt=full`) | niewykonany |
| F | jeden wątek SCHED_FIFO przypięty do CPU 3, bez izolacji | wykonany |
| F z izolacją | to samo z `isolcpus` | niewykonany |
| G | SCHED_DEADLINE (`cyclicdeadline`) | niewykonany |

## Ograniczenia

- Jeden laptop i po jednym przebiegu każdego scenariusza.
- Brak pomiaru z jądrem PREEMPT_RT i z izolowanym rdzeniem; oba powinny usunąć skoki od sterownika grafiki, ale tego nie sprawdzono.
- W scenariuszu A laptop był chwilami używany.

## Źródła

- [Dokumentacja jądra: rtla timerlat](https://docs.kernel.org/tools/rtla/rtla-timerlat.html)
- [Dokumentacja jądra: SCHED_DEADLINE](https://docs.kernel.org/scheduler/sched-deadline.html)
- [Dokumentacja jądra: RT throttling](https://docs.kernel.org/scheduler/sched-rt-group.html)
- [Linux Foundation, Real-Time Linux: cyclictest](https://wiki.linuxfoundation.org/realtime/documentation/howto/tools/cyclictest/start)
- `man 7 sched`, `man 2 PR_SET_TIMERSLACK`
- C. L. Liu, J. W. Layland, *Scheduling Algorithms for Multiprogramming in a Hard-Real-Time Environment*, JACM, 1973
