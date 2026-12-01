#!/usr/bin/env python3
"""Histogramy latencji i tabela wyników z plików cyclictest.

Użycie:
  python3 analysis/plot.py results/                 wszystkie przebiegi -> results/plots/
  python3 analysis/plot.py results/B_* results/E_*  wybrane pliki
  python3 analysis/plot.py results/ --show          dodatkowo otwiera okna z wykresami
  python3 analysis/plot.py results/demo --overlay   jeden wykres ze wszystkich podanych przebiegów

Pliki wejściowe to wyjście `cyclictest -h <max> -q` (histogram + podsumowanie).
Metadane przebiegu są czytane z pliku <nazwa>.meta.txt (zapisuje go scripts/run.sh);
bez niego scenariusz, politykę i obciążenie odczytuje się z nazwy pliku:
<scenariusz>_<polityka>_<obciążenie>[_<wariant>]_<model>.txt

Wyniki:
  plots/1_polityka_i_obciazenie.png   scenariusze A i B
  plots/2_rodzaj_obciazenia.png       scenariusze A, B i C (SCHED_FIFO)
  plots/3_model_wywlaszczania.png     scenariusze B i E
  plots/4_izolacja_rdzenia.png        scenariusz F
  plots/5_podsumowanie.png            p99,9 i maksimum wszystkich przebiegów
  plots/overlay.png                   tylko z --overlay
  summary.csv, summary.md             tabela wyników (min, średnia, percentyle, maksimum)
"""
from __future__ import annotations

import argparse
import csv
import math
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

# ---------------------------------------------------------------------------
# Wygląd: kolory kategorii w stałej kolejności (sprawdzone pod kątem daltonizmu),
# cienkie linie, delikatna siatka. Kolor należy do pozycji w definicji wykresu,
# więc brak jednego przebiegu nie przemalowuje pozostałych.
SLOTS = ["#257de0", "#f47230", "#00b894", "#f2a600"]
INK = "#191919"
INK_2 = "#666666"
GRID = "#e6e6e6"

POLICY = {"other": "SCHED_OTHER", "fifo": "SCHED_FIFO", "deadline": "SCHED_DEADLINE"}
LOAD = {
    "none": "bez obciążenia",
    "cpu": "obciążenie CPU",
    "io": "obciążenie I/O + pamięć",
    "mixed": "obciążenie mieszane",
}
LOAD_ORDER = {k: i for i, k in enumerate(["none", "cpu", "io", "mixed"])}
POLICY_ORDER = {k: i for i, k in enumerate(["other", "fifo", "deadline"])}
SKIP_SUFFIXES = (".meta.txt", ".threads.txt", ".err", ".log")

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
STAT = re.compile(r"#\s*(Total|Min Latencies|Avg Latencies|Max Latencies|Histogram Overflows):\s*(.*)")
TLINE = re.compile(
    r"T:\s*(?P<t>\d+)\s*\(\s*\d+\).*?(?:C:\s*(?P<c>\d+))?.*?Min:\s*(?P<min>\d+)"
    r".*?Avg:\s*(?P<avg>\d+)\s+Max:\s*(?P<max>\d+)"
)


@dataclass
class Run:
    path: Path
    name: str
    meta: dict
    hist: np.ndarray | None          # suma histogramów wszystkich wątków; indeks = µs
    overflows: int
    samples: int
    min_us: int | None
    avg_us: float | None
    max_us: int | None
    hist_max: int
    pct: dict = field(default_factory=dict)  # {99.0: µs lub None (= poza zakresem)}

    def get(self, key: str, default: str = "") -> str:
        return self.meta.get(key, default) or default

    @property
    def scenario(self) -> str: return self.get("scenario")
    @property
    def policy(self) -> str: return self.get("policy")
    @property
    def load(self) -> str: return self.get("load")
    @property
    def variant(self) -> str: return self.get("variant")
    @property
    def model(self) -> str: return self.get("preempt_model")

    def label(self, *parts: str) -> str:
        parts = parts or ("policy", "load", "variant", "model")
        out = []
        for p in parts:
            if p == "policy" and self.policy:
                out.append(POLICY.get(self.policy, self.policy))
            elif p == "load" and self.load:
                out.append(LOAD.get(self.load, self.load))
            elif p == "variant" and self.variant:
                out.append(variant_label(self.variant))
            elif p == "model" and self.model:
                out.append(model_label(self.model))
            elif p == "scenario" and self.scenario:
                out.append(f"scen. {self.scenario}")
        return ", ".join(out) or self.name

    def count_at_least(self, us: int) -> int | None:
        if self.hist is None:
            return None
        if us >= self.hist_max:
            return self.overflows
        return int(self.hist[us:].sum()) + self.overflows


def variant_label(v: str) -> str:
    m = re.fullmatch(r"cpu(\d+)-(iso|noiso)", v)
    if m:
        return f"CPU {m.group(1)} {'izolowany' if m.group(2) == 'iso' else 'bez izolacji'}"
    return v


def model_label(m: str) -> str:
    return "PREEMPT_RT" if m == "rt" else f"preempt={m}"


def fmt_us(v) -> str:
    if v is None:
        return "–"
    if isinstance(v, float):
        return f"{v:.1f}".replace(".", ",")
    return str(v)


def fmt_pct(run: Run, p: float) -> str:
    if p not in run.pct:
        return "–"
    v = run.pct[p]
    return f"> {run.hist_max}" if v is None else str(v)


# ---------------------------------------------------------------------------
# Wczytywanie

def read_meta(path: Path) -> dict:
    meta = {}
    mpath = path.with_name(path.name[: -len(".txt")] + ".meta.txt")
    if mpath.exists():
        for line in mpath.read_text(errors="replace").splitlines():
            if ":" in line:
                k, v = line.split(":", 1)
                meta[k.strip()] = v.strip()
    # Uzupełnienie z nazwy pliku: <scen>_<polityka>_<obciążenie>[_<wariant>]_<model>
    parts = path.stem.split("_")
    if len(parts) >= 4:
        meta.setdefault("scenario", parts[0])
        meta.setdefault("policy", parts[1])
        meta.setdefault("load", parts[2])
        meta.setdefault("preempt_model", parts[-1])
        if len(parts) >= 5:
            meta.setdefault("variant", "_".join(parts[3:-1]))
    return meta


def parse_cyclictest(path: Path) -> Run | None:
    text = ANSI.sub("", path.read_text(errors="replace")).replace("\r", "\n")
    rows: list[tuple[int, list[int]]] = []
    stats: dict[str, list[int]] = {}
    threads: dict[int, dict] = {}
    for line in text.splitlines():
        s = line.strip()
        if not s:
            continue
        if s[0].isdigit():
            parts = s.split()
            if len(parts) >= 2 and all(p.isdigit() for p in parts):
                rows.append((int(parts[0]), [int(p) for p in parts[1:]]))
            continue
        m = STAT.match(s)
        if m:
            vals = m.group(2).split()
            if all(v.isdigit() for v in vals):
                stats[m.group(1)] = [int(v) for v in vals]
            continue
        m = TLINE.search(s)
        if m:  # ostatnie wystąpienie wątku wygrywa (wyjście bez -q odświeża linie)
            threads[int(m.group("t"))] = {k: int(v) for k, v in m.groupdict().items() if v is not None}

    if not rows and not stats and not threads:
        return None

    meta = read_meta(path)
    hist = None
    hist_max = int(meta.get("hist_max_us", 0) or 0)
    per_thread_samples = None
    if rows:
        ncols = max(len(c) for _, c in rows)
        size = max(b for b, _ in rows) + 1
        hist_max = hist_max or size
        mat = np.zeros((max(size, hist_max), ncols), dtype=np.int64)
        for b, counts in rows:
            mat[b, : len(counts)] = counts
        hist = mat.sum(axis=1)
        per_thread_samples = mat.sum(axis=0)

    ovf_list = stats.get("Histogram Overflows", [])
    overflows = int(sum(ovf_list))
    if per_thread_samples is not None and ovf_list and len(ovf_list) == len(per_thread_samples):
        per_thread_samples = per_thread_samples + np.array(ovf_list)

    mins = stats.get("Min Latencies") or [t["min"] for t in threads.values()]
    maxs = stats.get("Max Latencies") or [t["max"] for t in threads.values()]
    avgs = stats.get("Avg Latencies") or [t["avg"] for t in threads.values()]

    if hist is not None:
        samples = int(hist.sum()) + overflows
    elif threads and all("c" in t for t in threads.values()):
        samples = sum(t["c"] for t in threads.values())
    else:
        samples = 0

    min_us = min(mins) if mins else (int(np.flatnonzero(hist)[0]) if hist is not None and hist.any() else None)
    max_us = max(maxs) if maxs else (int(np.flatnonzero(hist)[-1]) if hist is not None and hist.any() else None)
    if avgs and per_thread_samples is not None and len(avgs) == len(per_thread_samples) and per_thread_samples.sum():
        avg_us = float(np.average(avgs, weights=per_thread_samples))
    elif avgs:
        avg_us = float(np.mean(avgs))
    elif hist is not None and hist.sum():
        avg_us = float((np.arange(hist.size) * hist).sum() / hist.sum())
    else:
        avg_us = None

    run = Run(path, path.stem, meta, hist, overflows, samples, min_us, avg_us, max_us, hist_max)
    if hist is not None and samples:
        cum = np.cumsum(hist)
        for p in (99.0, 99.9, 99.99):
            target = math.ceil(p / 100 * samples)
            idx = int(np.searchsorted(cum, target))
            run.pct[p] = idx if idx < hist.size else None
    return run


def collect(inputs: list[str]) -> list[Run]:
    files: list[Path] = []
    for item in inputs:
        p = Path(item)
        if p.is_dir():
            files += sorted(p.glob("*.txt"))
        elif p.is_file():
            files.append(p)
        else:
            print(f"Pomijam: {item} (nie istnieje)", file=sys.stderr)
    runs, seen = [], set()
    for f in files:
        if f.name.endswith(SKIP_SUFFIXES) or f.name.startswith("run_") or f in seen:
            continue
        seen.add(f)
        run = parse_cyclictest(f)
        if run is None:
            print(f"Pomijam: {f.name} (to nie jest wynik cyclictest)", file=sys.stderr)
            continue
        runs.append(run)
    runs.sort(key=lambda r: (r.scenario, LOAD_ORDER.get(r.load, 9), POLICY_ORDER.get(r.policy, 9),
                         r.variant.endswith("-iso"), r.variant, r.model, r.name))
    return runs


# ---------------------------------------------------------------------------
# Wykresy

def style():
    import matplotlib
    matplotlib.rcParams.update({
        "font.size": 11,
        "axes.titlesize": 14,
        "axes.titleweight": "bold",
        "axes.titlelocation": "left",
        "axes.edgecolor": "#cccccc",
        "axes.labelcolor": INK_2,
        "axes.spines.top": False,
        "axes.spines.right": False,
        "axes.grid": True,
        "grid.color": GRID,
        "grid.linewidth": 0.8,
        "grid.linestyle": "-",
        "xtick.color": INK_2,
        "ytick.color": INK_2,
        "text.color": INK,
        "legend.frameon": False,
        "figure.dpi": 100,
        "savefig.dpi": 150,
        "savefig.bbox": "tight",
    })


def legend_label(run: Run, parts: tuple[str, ...]) -> str:
    tail = f"max {fmt_us(run.max_us)} µs, p99,9 {fmt_pct(run, 99.9)} µs"
    if run.overflows:
        tail += f", powyżej {run.hist_max} µs: {run.overflows}"
    return f"{run.label(*parts)}  ({tail})"


def plot_hist(plt, entries: list[tuple[int, Run]], title: str, subtitle: str, parts: tuple[str, ...], out: Path):
    """entries: (numer koloru, przebieg) – numer koloru jest stały dla danej pozycji wykresu."""
    fig, ax = plt.subplots(figsize=(10, 5.6))
    xmax = 20
    for slot, run in entries:
        if run.hist is None or not run.samples:
            continue
        share = run.hist / run.samples
        x = np.arange(run.hist.size)
        color = SLOTS[slot % len(SLOTS)]
        ax.step(x, share, where="mid", color=color, linewidth=1.8, label=legend_label(run, parts))
        nz = np.flatnonzero(run.hist)
        # pojedyncze, rzadkie skoki (najważniejsze w RT) byłyby na linii schodkowej prawie niewidoczne
        ax.plot(x[nz], share[nz], linestyle="none", marker="o", markersize=2.6, color=color)
        if nz.size:
            xmax = max(xmax, int(nz[-1]))
    hist_max = max(r.hist_max for _, r in entries)
    ax.set_xlim(0, min(hist_max, int(xmax * 1.08) + 2))
    ax.set_yscale("log", nonpositive="mask")
    ax.set_xlabel("latencja [µs]")
    ax.set_ylabel("udział próbek (skala logarytmiczna)")
    ax.set_title(title, pad=24)
    ax.text(0, 1.015, subtitle, transform=ax.transAxes, color=INK_2, fontsize=10)
    ax.legend(loc="upper right", fontsize=9.5)
    fig.savefig(out)
    print(f"  zapisano {out}")
    return fig


def pick(runs: list[Run], **want) -> Run | None:
    """Pierwszy przebieg pasujący do kryteriów (np. scenario='B', policy='fifo')."""
    for r in runs:
        if all(getattr(r, k) == v for k, v in want.items()):
            return r
    return None


def first_model(runs: list[Run], scenario: str) -> str | None:
    r = pick(runs, scenario=scenario)
    return r.model if r else None


def standard_figures(plt, runs: list[Run], outdir: Path, threshold: int):
    figs = []

    def make(spec, title, subtitle, parts, fname):
        entries = [(slot, r) for slot, r in enumerate(spec) if r is not None]
        if len(entries) < 2:
            return
        figs.append(plot_hist(plt, entries, title, subtitle, parts, outdir / fname))

    # 1. Polityka i obciążenie (A, B) – kolory: OTHER/brak, FIFO/brak, OTHER/mieszane, FIFO/mieszane
    make([pick(runs, scenario="A", policy="other"), pick(runs, scenario="A", policy="fifo"),
          pick(runs, scenario="B", policy="other"), pick(runs, scenario="B", policy="fifo")],
         "SCHED_OTHER i SCHED_FIFO bez obciążenia i pod obciążeniem",
         "Scenariusze A i B. Im dalej w prawo sięga krzywa, tym dłuższe najgorsze opóźnienia.",
         ("policy", "load"), "1_polityka_i_obciazenie.png")

    # 2. Rodzaj obciążenia (SCHED_FIFO)
    make([pick(runs, scenario="A", policy="fifo"), pick(runs, scenario="C", policy="fifo", load="cpu"),
          pick(runs, scenario="C", policy="fifo", load="io"), pick(runs, scenario="B", policy="fifo")],
         "SCHED_FIFO przy różnych rodzajach obciążenia",
         "Scenariusze A, B i C. Ten sam wątek pomiarowy, zmienia się tylko obciążenie w tle.",
         ("load",), "2_rodzaj_obciazenia.png")

    # 3. Model wywłaszczania (B kontra E)
    make([pick(runs, scenario="B", policy="fifo"), pick(runs, scenario="E", policy="fifo"),
          pick(runs, scenario="B", policy="other"), pick(runs, scenario="E", policy="other")],
         "Modele wywłaszczania przy obciążeniu mieszanym",
         f"Scenariusze B ({first_model(runs, 'B') or '?'}) i E ({first_model(runs, 'E') or '?'}).",
         ("policy", "model"), "3_model_wywlaszczania.png")

    # 4. Izolacja rdzenia (F)
    f_runs = [r for r in runs if r.scenario == "F"]
    make([next((r for r in f_runs if r.variant.endswith("-noiso")), None),
          next((r for r in f_runs if r.variant.endswith("-iso")), None)],
         "Izolacja rdzenia pomiarowego",
         "Scenariusz F: SCHED_FIFO na jednym rdzeniu, obciążenie mieszane.",
         ("variant",), "4_izolacja_rdzenia.png")

    if len(runs) >= 2:
        figs.append(plot_summary(plt, runs, outdir / "5_podsumowanie.png"))
    return figs


def plot_summary(plt, runs: list[Run], out: Path):
    """Wykres kropkowy: p99,9 i maksimum każdego przebiegu, skala logarytmiczna."""
    runs = [r for r in runs if r.max_us is not None]
    fig, ax = plt.subplots(figsize=(10, 0.42 * len(runs) + 1.8))
    ys = np.arange(len(runs))[::-1]
    for y, r in zip(ys, runs):
        mx = max(r.max_us, 1)
        if 99.9 in r.pct:  # percentyl tylko dla przebiegów z histogramem
            p = r.pct[99.9]
            p_x = max(p if p is not None else r.hist_max, 1)
            ax.plot([p_x, mx], [y, y], color="#bbbbbb", linewidth=1, zorder=1)
            ax.scatter([p_x], [y], s=55, color=SLOTS[1], zorder=3, edgecolors="white", linewidths=1.5,
                       marker="o" if p is not None else ">")
        ax.scatter([mx], [y], s=55, color=SLOTS[0], zorder=3, edgecolors="white", linewidths=1.5)
        ax.annotate(f"{r.max_us} µs", (max(r.max_us, 1), y), xytext=(8, 0), textcoords="offset points",
                    va="center", fontsize=9, color=INK)
    ax.set_yticks(ys)
    ax.set_yticklabels([f"{r.scenario}: {r.label('policy', 'load', 'variant', 'model')}" for r in runs], fontsize=9)
    ax.set_xscale("log")
    ax.set_xlabel("latencja [µs] (skala logarytmiczna)")
    ax.grid(axis="y", visible=False)
    ax.set_title("Najgorszy przypadek we wszystkich przebiegach", pad=24)
    ax.text(0, 1.015, "Maksimum i percentyl 99,9 każdego przebiegu. Trójkąt: percentyl powyżej zakresu histogramu.",
            transform=ax.transAxes, color=INK_2, fontsize=10)
    xmax = max(r.max_us for r in runs)
    ax.set_xlim(left=1, right=xmax * 3)
    ax.scatter([], [], s=55, color=SLOTS[0], label="maksimum")
    ax.scatter([], [], s=55, color=SLOTS[1], label="percentyl 99,9")
    ax.legend(loc="lower right", fontsize=9.5)
    fig.savefig(out)
    print(f"  zapisano {out}")
    return fig


def overlay_figure(plt, runs: list[Run], out: Path):
    if len(runs) > len(SLOTS):
        print(f"Uwaga: --overlay rysuje najwyżej {len(SLOTS)} przebiegi; pomijam: "
              + ", ".join(r.name for r in runs[len(SLOTS):]), file=sys.stderr)
    entries = list(enumerate(runs[: len(SLOTS)]))
    parts = ("policy", "load", "variant", "model")
    return plot_hist(plt, entries, "Porównanie przebiegów", "Histogram latencji cyclictest.", parts, out)


# ---------------------------------------------------------------------------
# Tabela

COLUMNS = ["przebieg", "scenariusz", "polityka", "obciążenie", "wariant", "model",
           "próbki", "min [µs]", "średnia [µs]", "p99 [µs]", "p99,9 [µs]", "p99,99 [µs]", "max [µs]",
           "≥ próg [%]", "powyżej histogramu"]


def table_rows(runs: list[Run], threshold: int) -> list[list[str]]:
    rows = []
    for r in runs:
        over = r.count_at_least(threshold)
        share = "–" if over is None or not r.samples else f"{100 * over / r.samples:.4f}".replace(".", ",")
        rows.append([
            r.name, r.scenario, POLICY.get(r.policy, r.policy), LOAD.get(r.load, r.load),
            variant_label(r.variant) if r.variant else "", model_label(r.model) if r.model else "",
            str(r.samples), fmt_us(r.min_us), fmt_us(r.avg_us),
            fmt_pct(r, 99.0), fmt_pct(r, 99.9), fmt_pct(r, 99.99), fmt_us(r.max_us),
            share, str(r.overflows),
        ])
    return rows


def write_tables(runs: list[Run], outdir: Path, threshold: int) -> str:
    cols = [c.replace("próg", f"{threshold} µs") for c in COLUMNS]
    rows = table_rows(runs, threshold)
    with open(outdir / "summary.csv", "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(cols)
        w.writerows(rows)
    # Wersja do README i slajdów: bez kolumn technicznych
    keep = [1, 2, 3, 4, 5, 7, 8, 10, 12, 13]
    md = ["| " + " | ".join(cols[i] for i in keep) + " |",
          "| " + " | ".join("---" for _ in keep) + " |"]
    md += ["| " + " | ".join(row[i] for i in keep) + " |" for row in rows]
    text = "\n".join(md) + "\n"
    (outdir / "summary.md").write_text(text, encoding="utf-8")
    return text


# ---------------------------------------------------------------------------

def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("inputs", nargs="*", default=["results"], help="katalogi lub pliki wyników (domyślnie results/)")
    ap.add_argument("--out", help="katalog na wykresy (domyślnie <pierwszy katalog wejściowy>/plots)")
    ap.add_argument("--threshold", type=int, default=100, help="próg w µs do kolumny „≥ próg” (domyślnie 100)")
    ap.add_argument("--overlay", action="store_true", help="jeden wykres ze wszystkich podanych przebiegów")
    ap.add_argument("--show", action="store_true", help="otwórz okna z wykresami (np. podczas demo)")
    args = ap.parse_args(argv)

    runs = collect(args.inputs)
    if not runs:
        print("Nie znaleziono wyników cyclictest.", file=sys.stderr)
        return 1

    first = Path(args.inputs[0])
    base = first if first.is_dir() else first.parent
    outdir = Path(args.out) if args.out else base / "plots"
    outdir.mkdir(parents=True, exist_ok=True)

    import matplotlib
    if not args.show:
        matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    style()

    print(f"Przebiegi: {len(runs)}")
    print(write_tables(runs, outdir, args.threshold))
    print(f"Tabela: {outdir / 'summary.csv'}, {outdir / 'summary.md'}")
    if args.overlay:
        overlay_figure(plt, runs, outdir / "overlay.png")
    else:
        standard_figures(plt, runs, outdir, args.threshold)
    if args.show:
        plt.show()
    return 0


if __name__ == "__main__":
    sys.exit(main())
