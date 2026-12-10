#!/usr/bin/env python3
"""Wykresy do prezentacji z aktualnych wyników (results/ + docs/threat-model.md).

Użycie:  python scripts/make_charts.py <katalog_repo> <katalog_wyjściowy>
         np.  python scripts/make_charts.py . charts

Zależności: matplotlib + stdlib. Statystyki powtórzeń przez import scripts/stats.py
(bez duplikowania logiki). Wszystkie liczby czytane z plików; gdy czegoś brakuje,
wykres jest pomijany z wyraźnym komunikatem (kod wyjścia 1).
"""
from __future__ import annotations

import glob
import json
import os
import re
import sys
import textwrap

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
from matplotlib.patches import Patch, Rectangle  # noqa: E402

# --- styl -------------------------------------------------------------------------------------
BLUE, ORANGE, YELLOW, GREY, RED, GREEN = "#257de0", "#f47230", "#f2a600", "#a9a9a9", "#dc3c3d", "#0aac23"
INK, WHITE_INK = "#1b1b1b", "#ffffff"
FIG_W, FIG_H, DPI = 12.0, 6.75, 200
MIN_PT = 14

plt.rcParams.update({
    "font.family": "sans-serif",
    "font.sans-serif": ["Segoe UI", "DejaVu Sans"],
    "font.size": MIN_PT,
    "axes.titlesize": MIN_PT,
    "axes.labelsize": MIN_PT,
    "xtick.labelsize": MIN_PT,
    "ytick.labelsize": MIN_PT,
    "legend.fontsize": MIN_PT,
    "figure.facecolor": "white",
    "axes.facecolor": "white",
    "savefig.facecolor": "white",
    "axes.spines.top": False,
    "axes.spines.right": False,
})


class ChartError(Exception):
    """Brak danych potrzebnych do wykresu."""


def ink_for(color: str) -> str:
    return WHITE_INK if color in (BLUE, RED) else INK


def fmt(x: float) -> str:
    s = f"{x:.1f}" if abs(x) < 1000 else f"{x:.0f}"
    if s.endswith(".0"):
        s = s[:-2]
    return s.replace(".", ",")


def read(path: str) -> str:
    if not os.path.isfile(path):
        raise ChartError(f"brak pliku {path}")
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


# --- ramka wykresu ------------------------------------------------------------------------------
def frame(title: str, subtitle: str, footer: str):
    """Tworzy figurę z tytułem-wnioskiem, podtytułem i stopką. Zwraca (fig, (l, b, w, h)) obszaru treści."""
    fig = plt.figure(figsize=(FIG_W, FIG_H), dpi=DPI)
    t_lines = textwrap.wrap(title, 58)
    s_lines = textwrap.wrap(subtitle, 100)
    f_lines = textwrap.wrap(footer, 112)
    y = 0.975
    fig.text(0.04, y, "\n".join(t_lines), fontsize=22, fontweight="bold", va="top", ha="left", linespacing=1.15)
    y -= 0.062 * len(t_lines)
    fig.text(0.04, y, "\n".join(s_lines), fontsize=15, va="top", ha="left", color="#333333", linespacing=1.15)
    y -= 0.045 * len(s_lines) + 0.015
    fig.text(0.04, 0.012, "\n".join(f_lines), fontsize=MIN_PT, va="bottom", ha="left", color="#444444", linespacing=1.15)
    bottom = 0.012 + 0.04 * len(f_lines) + 0.02
    return fig, (0.04, bottom, 0.92, y - bottom)


def fit_text(ax, x, y, text, max_in, **kw):
    """Tekst skrócony wielokropkiem tak, by zmieścił się w max_in cali (nie zmniejsza czcionki)."""
    fig = ax.figure
    t = ax.text(x, y, text, **kw)
    r = fig.canvas.get_renderer()
    while len(text) > 4 and t.get_window_extent(r).width / fig.dpi > max_in:
        text = text[:-2].rstrip() + "…" if not text.endswith("…") else text[:-2].rstrip() + "…"
        t.set_text(text)
    return t


def shorten(text: str, maxlen: int) -> str:
    m = re.search(r"\s*\((\d{2}(?:,\s?\d{2})*)\)\s*$", text)
    suffix = f" ({m.group(1)})" if m else ""
    main = text[: m.start()] if m else text
    if len(main) + len(suffix) <= maxlen:
        return main + suffix
    return main[: maxlen - len(suffix) - 1].rstrip() + "…" + suffix


# --- parsowanie summary.md -------------------------------------------------------------------
def load_summary(repo):
    return read(os.path.join(repo, "results", "summary.md"))


def parse_matrices(summary: str):
    out = {}
    for key, head in (("przed", "### Przed"), ("po", "### Po")):
        m = re.search(re.escape(head) + r"\s*```\n(.*?)```", summary, re.S)
        if not m:
            raise ChartError(f"summary.md: brak macierzy S3 ({head})")
        lines = [ln.rstrip() for ln in m.group(1).splitlines() if ln.strip()]
        cols = lines[0].split()[1:]
        rows = {}
        for ln in lines[1:]:
            tok = ln.split()
            rows[tok[0]] = tok[1:]
        out[key] = (cols, rows)
    return out


def matrix_counts(cols, rows):
    c = {"OK": 0, "REF": 0, "BLK": 0}
    for r in rows.values():
        for v in r:
            if v in c:
                c[v] += 1
    return c


def parse_state(cell: str):
    cell = cell.strip()
    m = re.search(r"\*\*PODATNE\*\* \(P=(\d+) B=(\d+)\)", cell)
    if m:
        return {"kind": "PODATNE", "p": int(m.group(1)), "b": int(m.group(2))}
    m = re.match(r"OK \(P=(\d+) B=(\d+)\)", cell)
    if m:
        return {"kind": "OK", "p": int(m.group(1)), "b": int(m.group(2))}
    m = re.match(r"BLOCKED (\d+)/(\d+), POSSIBLE (\d+)/(\d+)", cell)
    if m:
        k, n, x = int(m.group(1)), int(m.group(2)), int(m.group(3))
        return {"kind": "OK" if x == 0 else ("MIXED" if k > x else "PODATNE"), "k": k, "n": n, "p": x, "b": k, "runs": True}
    raise ChartError(f"summary.md: nie rozumiem komórki werdyktu: {cell!r}")


def parse_verdicts(summary: str):
    """Zwraca listę wierszy: id, nazwa, przed, po, mechanizm."""
    rows = []
    for ln in summary.splitlines():
        m = re.match(r"\|\s*([SX]\d+)\s+—\s+(.*?)\s*\|(.*)$", ln)
        if not m:
            continue
        cells = [c.strip() for c in ("|" + m.group(0).split("|", 2)[2]).split("|")][1:]
        # cells: przed, po, mechanizm, wpływ, plik, ''
        if len(cells) < 4:
            continue
        rows.append({"id": m.group(1), "name": re.sub(r"\s*\(.*?\)\s*$", "", m.group(2)).strip(),
                     "before": parse_state(cells[0]), "after": parse_state(cells[1]), "mech": cells[2]})
    if not rows:
        raise ChartError("summary.md: brak tabeli werdyktów")
    return rows


def parse_stability(summary: str):
    out = {}
    m = re.search(r"## Stabilność werdyktów.*?\n(\|.*?)(?:\n\n|\Z)", summary, re.S)
    if not m:
        return out
    for ln in m.group(1).splitlines():
        c = [x.strip() for x in ln.strip().strip("|").split("|")]
        if len(c) >= 5 and re.match(r"^[sx]\d+$", c[0]):
            out[c[0].upper()] = (c[2].startswith("TAK"), c[4].startswith("TAK"))
    return out


def parse_threat_model(repo):
    txt = read(os.path.join(repo, "docs", "threat-model.md"))
    out = {}
    for ln in txt.splitlines():
        c = [x.strip() for x in ln.strip().strip("|").split("|")]
        if len(c) >= 7:
            m = re.match(r"^([SX]\d+)\s+—", c[1])
            if m:
                state = "WNIOSEK" if c[5].upper().startswith("WNIOSEK") else ("ZMIERZONE" if c[5].upper().startswith("ZMIERZONE") else "?")
                risk = re.search(r"\d", c[6])
                out[m.group(1)] = {"mech": c[4], "state": state, "risk": int(risk.group()) if risk else None}
    if not out:
        raise ChartError("threat-model.md: brak tabeli macierzy")
    return out


# --- wykres 1: macierze ruchu -----------------------------------------------------------------
def chart1(repo, outdir, summary):
    mats = parse_matrices(summary)
    cb, rb = mats["przed"]
    ca, ra = mats["po"]
    cnt_b, cnt_a = matrix_counts(cb, rb), matrix_counts(ca, ra)
    total = sum(cnt_a.values())
    fig, (l, b, w, h) = frame(
        f"Po hardeningu {cnt_a['BLK']} z {total} połączeń między CNF jest zablokowanych",
        f"S3: z poda każdej funkcji (wiersz) do usług pozostałych (kolumna). Zablokowane: przed {cnt_b['BLK']}, po {cnt_a['BLK']}.",
        f"Źródło: results/summary.md (macierz S3 z results/before|after/s3_east_west.txt), pojedynczy przebieg macierzy; werdykt S3 powtórzony 3x. Ruch Multus (N2/N3/N4) poza NetworkPolicy.")
    colmap = {"OK": (ORANGE, "OK"), "REF": (YELLOW, "REF"), "BLK": (BLUE, "BLK")}
    ax_w = 0.425
    for i, (name, cols, rows) in enumerate((("PRZED", cb, rb), ("PO", ca, ra))):
        x0 = 0.115 if i == 0 else 0.565
        ax = fig.add_axes([x0, b + 0.09, ax_w - 0.045, h - 0.27])
        names = list(rows.keys())
        ax.set_xlim(0, len(cols))
        ax.set_ylim(len(names), 0)
        for r, rn in enumerate(names):
            for c, cn in enumerate(cols):
                v = rows[rn][c]
                if v in colmap:
                    col, txt = colmap[v]
                else:
                    col, txt = "#eeeeee", ""
                ax.add_patch(Rectangle((c, r), 1, 1, facecolor=col, edgecolor="white", linewidth=1.5))
                if txt:
                    ax.text(c + 0.5, r + 0.5, txt, ha="center", va="center", fontsize=MIN_PT, color=ink_for(col), fontweight="bold")
        ax.set_xticks([c + 0.5 for c in range(len(cols))])
        ax.set_xticklabels(cols, rotation=40, ha="left", rotation_mode="anchor")
        ax.xaxis.tick_top()
        ax.set_yticks([r + 0.5 for r in range(len(names))])
        ax.set_yticklabels(names if i == 0 else [""] * len(names))
        ax.tick_params(length=0, labelsize=MIN_PT)
        for s in ax.spines.values():
            s.set_visible(False)
        ax.set_title(name, fontsize=16, fontweight="bold", pad=52)
    fig.legend(handles=[Patch(facecolor=ORANGE, label="OK: połączenie nawiązane"),
                        Patch(facecolor=YELLOW, label="REF: port zamknięty, pakiet doszedł"),
                        Patch(facecolor=BLUE, label="BLK: zablokowane")],
               loc="lower center", ncol=3, frameon=False, bbox_to_anchor=(0.5, b - 0.005), fontsize=MIN_PT, handlelength=1.2, columnspacing=1.2)
    p = os.path.join(outdir, "1_macierz_ruchu_przed_po.png")
    fig.savefig(p)
    plt.close(fig)
    return p


# --- wykres 2: liczba połączeń -------------------------------------------------------------------
def chart2(repo, outdir, summary):
    mats = parse_matrices(summary)
    cnt = {k: matrix_counts(*mats[k]) for k in ("przed", "po")}
    m = re.search(r"S3: komórki macierzy E-W \| OK=(\d+) REF=(\d+) BLK=(\d+) \| OK=(\d+) REF=(\d+) BLK=(\d+)", summary)
    if m:
        exp = list(map(int, m.groups()))
        got = [cnt["przed"]["OK"], cnt["przed"]["REF"], cnt["przed"]["BLK"], cnt["po"]["OK"], cnt["po"]["REF"], cnt["po"]["BLK"]]
        if exp != got:
            raise ChartError(f"niespójność: macierz {got} vs wiersz metryk {exp}")
    total = sum(cnt["po"].values())
    open_b = cnt["przed"]["OK"] + cnt["przed"]["REF"]
    open_a = cnt["po"]["OK"] + cnt["po"]["REF"]
    fig, (l, b, w, h) = frame(
        (f"Wszystkie {total} ścieżek między CNF było otwartych, po hardeningu zostało {open_a}" if open_b == total else f"Otwartych ścieżek między CNF było {open_b} z {total}, po hardeningu zostało {open_a}"),
        "Liczba par źródło → cel w stanie OK / REF (otwarte) i BLK (zablokowane); NetworkPolicy default-deny + allow (01, 02).",
        "Źródło: results/summary.md (macierz S3), results/before|after/s3_east_west.txt; pojedynczy przebieg, werdykt S3 powtórzony 3x.")
    ax = fig.add_axes([0.12, b + 0.2, 0.84, h - 0.24])
    cats = [("OK", ORANGE, "OK (nawiązane)"), ("REF", YELLOW, "REF (port zamknięty, pakiet doszedł)"), ("BLK", BLUE, "BLK (zablokowane)")]
    ys = {"PRZED": cnt["przed"], "PO": cnt["po"]}
    for yi, (lab, c) in enumerate(ys.items()):
        left = 0
        for key, col, _ in cats:
            v = c[key]
            if v:
                ax.barh(yi, v, left=left, color=col, edgecolor="white", height=0.55)
                ax.text(left + v / 2, yi, f"{key} {v}", ha="center", va="center", fontsize=MIN_PT, fontweight="bold", color=ink_for(col))
            left += v
    ax.set_yticks(range(len(ys)))
    ax.set_yticklabels(list(ys.keys()), fontsize=16, fontweight="bold")
    ax.set_ylim(1.6, -0.6)
    ax.set_xlim(0, total)
    fig.legend(handles=[Patch(facecolor=col, label=lab) for _, col, lab in cats], loc="lower center", ncol=3, frameon=False,
               bbox_to_anchor=(0.5, b - 0.005), handlelength=1.2, columnspacing=1.0, fontsize=MIN_PT)
    p = os.path.join(outdir, "2_liczba_polaczen_przed_po.png")
    fig.savefig(p)
    plt.close(fig)
    return p


# --- wykres 3: werdykty scenariuszy ---------------------------------------------------------------
def state_cell(st, stable):
    """(tekst, kolor) komórki werdyktu."""
    if st.get("runs"):
        if st["kind"] == "OK":
            return f"OK {st['k']}/{st['n']}", GREEN
        if st["kind"] == "MIXED":
            return f"NIESTAB. {st['k']}/{st['n']} OK", YELLOW
        return f"PODATNE {st['p']}/{st['n']}", ORANGE
    n = "3/3" if stable is True else ("NIESTAB." if stable is False else "n=1")
    return (f"OK {n}" if st["kind"] == "OK" else f"PODATNE {n}"), (GREEN if st["kind"] == "OK" else ORANGE)


def chart3(repo, outdir, summary):
    rows = parse_verdicts(summary)
    stab = parse_stability(summary)
    ncl = sum(1 for r in rows if r["before"]["kind"] == "PODATNE" and r["after"]["kind"] == "OK")
    closed_ids = [r["id"] for r in rows if r["before"]["kind"] == "PODATNE" and r["after"]["kind"] == "OK"]
    part = [r["id"] for r in rows if r["before"]["kind"] == "PODATNE" and r["after"]["kind"] == "PODATNE" and r["after"]["p"] < r["before"]["p"]]
    unchanged = [r["id"] for r in rows if r["before"]["kind"] == r["after"]["kind"] and r["id"] not in part]
    fig, (l, b, w, h) = frame(
        f"Hardening zamknął w pełni {ncl} z {len(rows)} dróg ataku ({', '.join(closed_ids)}), {len(part)} częściowo ({', '.join(part)})",
        f"Werdykt przed i po; liczba = zgodne powtórzenia (3/3 lub k/n z serii), n=1 = jeden przebieg; żółty = częściowo lub niestabilnie. Bez zmiany werdyktu: {len(unchanged)} z {len(rows)} ({', '.join(unchanged)}).",
        "Źródło: results/summary.md (tabela werdyktów i stabilność, results/stability.md); S6/S9: serie n=5 z results/*/runs/. PODATNE = co najmniej jedna linia POSSIBLE, OK = same BLOCKED. CZĘŚCIOWO = mniej linii POSSIBLE niż przed.")
    ax = fig.add_axes([l, b, w, h])
    ax.axis("off")
    colw = [3.15, 1.95, 2.0, 3.9]  # cale
    tot = sum(colw)
    ax.set_xlim(0, tot)
    nrow = len(rows) + 1
    ax.set_ylim(nrow, 0)
    xs = [0]
    for cw in colw:
        xs.append(xs[-1] + cw)
    for ci, head in enumerate(("Scenariusz", "Przed", "Po", "Mechanizm (krok hardeningu)")):
        ax.text(xs[ci] + 0.08, 0.5, head, va="center", ha="left", fontsize=15, fontweight="bold")
    ax.plot([0, tot], [1, 1], color="#555555", linewidth=1.2)
    for ri, r in enumerate(rows, start=1):
        sb = stab.get(r["id"], (None, None))
        for ci, (st, stable) in enumerate(((r["before"], sb[0]), (r["after"], sb[1])), start=1):
            if st.get("runs"):
                stable = True
            if r["id"] not in stab and not st.get("runs"):
                stable = None
            txt, col = state_cell(st, stable if not st.get("runs") else None)
            if ci == 2 and r["id"] in part:
                txt, col = txt.replace("PODATNE", "CZĘŚCIOWO"), YELLOW
            ax.add_patch(Rectangle((xs[ci] + 0.03, ri + 0.07), colw[ci] - 0.06, 0.86, facecolor=col, edgecolor="white"))
            ax.text(xs[ci] + colw[ci] / 2, ri + 0.5, txt, ha="center", va="center", fontsize=MIN_PT, fontweight="bold", color=ink_for(col))
        fit_text(ax, xs[0] + 0.08, ri + 0.5, f"{r['id']}  {r['name']}", colw[0] - 0.12, va="center", ha="left", fontsize=MIN_PT)
        fit_text(ax, xs[3] + 0.08, ri + 0.5, shorten(r["mech"].replace("`", ""), 34), colw[3] - 0.12, va="center", ha="left", fontsize=MIN_PT, color="#222222")
    p = os.path.join(outdir, "3_werdykty_scenariuszy.png")
    fig.savefig(p)
    plt.close(fig)
    return p


# --- wykres 4: pomiary powtórzone -----------------------------------------------------------------
def load_stats(repo):
    sdir = os.path.join(repo, "scripts")
    if not os.path.isfile(os.path.join(sdir, "stats.py")):
        raise ChartError("brak scripts/stats.py")
    sys.path.insert(0, sdir)
    import importlib

    st = importlib.import_module("stats")
    st.REPO_ROOT = os.path.abspath(repo)
    return st


def dotpanel(ax, groups, unit, title, note=None):
    """groups: [(etykieta, punkty, kolor)]. Punkty = każdy przebieg; mediana (kreska), zakres min-max (pasek)."""
    ymax = max((max(g[1]) for g in groups if g[1]), default=1)
    ymin = min((min(g[1]) for g in groups if g[1]), default=0)
    span = (ymax - 0) or 1
    for i, (lab, pts, col) in enumerate(groups):
        if not pts:
            continue
        lo, hi = min(pts), max(pts)
        srt = sorted(pts)
        med = srt[len(srt) // 2] if len(srt) % 2 else (srt[len(srt) // 2 - 1] + srt[len(srt) // 2]) / 2
        ax.add_patch(Rectangle((i - 0.3, lo), 0.6, max(hi - lo, span * 0.004), facecolor=col, alpha=0.22, edgecolor="none", zorder=1))
        ax.plot([i - 0.3, i + 0.3], [med, med], color="#222222", linewidth=2.4, zorder=3)
        n = len(pts)
        for j, v in enumerate(pts):
            off = ((j % 5) - 2) * 0.09
            ax.scatter(i + off, v, s=70, color=col, edgecolor="#222222", linewidth=0.8, zorder=4)
        ax.text(i, ymax + span * 0.30, f"{fmt(med)} [{fmt(lo)}–{fmt(hi)}]", ha="center", va="bottom", fontsize=MIN_PT)
    ax.set_xticks(range(len(groups)))
    ax.set_xticklabels([f"{g[0]}\nn={len(g[1])}" if not g[0].endswith("|") else g[0][:-1] for g in groups])
    ax.set_xlim(-0.6, len(groups) - 0.4)
    ax.set_ylim(0, ymax + span * 0.62)
    ax.set_ylabel(unit)
    ax.set_title(title, fontsize=MIN_PT, fontweight="bold", loc="left", pad=6)
    ax.grid(axis="y", color="#dddddd", linewidth=0.8, zorder=0)
    ax.set_axisbelow(True)


def chart4(repo, outdir, summary):
    st = load_stats(repo)

    def pts(metric, state):
        prefix, pattern, _unit = st.METRICS[metric]
        vals = [v for _, v in st.collect(state, prefix, pattern)]
        failed = st.FAILED.get((state, prefix), 0)
        return vals, failed

    ping_b, _ = pts("ping_rtt_avg_ms", "before")
    ping_a, _ = pts("ping_rtt_avg_ms", "after")
    reg_b, _ = pts("s9_new_reg_time_s", "before")
    reg_a, _ = pts("s9_new_reg_time_s", "after")
    base_b, _ = pts("reg_baseline_time_s", "before")
    base_a, _ = pts("reg_baseline_time_s", "after")
    ul_b, ul_bf = pts("iperf_ul_mbps", "before")
    ul_a, ul_af = pts("iperf_ul_mbps", "after")
    dl_b, dl_bf = pts("iperf_dl_mbps", "before")
    dl_a, dl_af = pts("iperf_dl_mbps", "after")
    for nm, v in (("ping", ping_b + ping_a), ("rejestracja", reg_b + reg_a), ("iperf UL", ul_b + ul_a), ("iperf DL", dl_b + dl_a)):
        if not v:
            raise ChartError(f"brak przebiegów w results/*/runs/ dla: {nm}")

    def verdict(b, a):
        ov = st.ranges_overlap(st.summarize([("x", v) for v in b]), st.summarize([("x", v) for v in a]))
        return "brak rozróżnialnej różnicy" if ov else "różnica: zakresy min–max rozłączne"

    v_ping, v_reg = verdict(ping_b, ping_a), verdict(reg_b, reg_a)
    iperf_bad = bool(ul_bf or dl_bf or ul_af or dl_af)
    tot_ul = len(ul_b) + ul_bf
    tot_dl = len(dl_b) + dl_bf
    title = (f"Ping i rejestracja UE: {v_ping if v_ping == v_reg else 'wyniki rozbieżne'} (n={len(ping_b)} i n={len(reg_b)}); "
             f"iperf3 nieporównywalny" if iperf_bad else f"Ping: {v_ping}; rejestracja: {v_reg}")
    fig, (l, b, w, h) = frame(
        title,
        "Każdy punkt to jeden przebieg (przed: szary, po: niebieski); kreska = mediana, pasek = zakres min–max; nad grupą: mediana [min–max].",
        f"Źródło: results/before|after/runs/ping_*, s9_*_new_registration, reg_baseline_*, iperf_{{ul,dl}}_* (stats.py). Różnicę ogłaszamy tylko przy rozłącznych zakresach min–max.")
    gs = fig.add_gridspec(2, 2, left=0.08, right=0.985, bottom=b + 0.07, top=b + h - 0.01, hspace=1.05, wspace=0.28)
    ax1, ax2, ax3, ax4 = (fig.add_subplot(gs[i // 2, i % 2]) for i in range(4))
    dotpanel(ax1, [("Przed", ping_b, GREY), ("Po", ping_a, BLUE)], "RTT [ms]", f"Ping RTT: {v_ping}")
    dotpanel(ax2, [("Przed\nz DoS", reg_b, GREY), ("Po\nz DoS", reg_a, BLUE), ("Przed\nbez DoS", base_b, GREY), ("Po\nbez DoS", base_a, BLUE)],
             "czas [s]", f"Nowa rejestracja UE: {v_reg}")
    for ax, lab, bb, bf, aa, af, tot in ((ax3, "UL", ul_b, ul_bf, ul_a, ul_af, tot_ul), (ax4, "DL", dl_b, dl_bf, dl_a, dl_af, tot_dl)):
        dotpanel(ax, [("Przed", bb, GREY), ("Po", aa, BLUE)], "Mbit/s", f"iperf3 {lab}: porównanie niewiarygodne")
        ax.set_xticklabels([f"Przed\nn={len(bb)} z {len(bb) + bf}", f"Po\nn={len(aa)} z {len(aa) + af}"])
    p = os.path.join(outdir, "4_pomiary_powtorzone.png")
    fig.savefig(p)
    plt.close(fig)
    return p


# --- wykres 5: obrazy -----------------------------------------------------------------------------
def trivy_counts(repo, state):
    files = sorted(glob.glob(os.path.join(repo, "results", state, "trivy", "*.json")))
    if not files:
        raise ChartError(f"brak results/{state}/trivy/*.json")
    out = []
    for p in files:
        with open(p, encoding="utf-8") as f:
            d = json.load(f)
        ids = {"CRITICAL": set(), "HIGH": set()}
        for res in d.get("Results") or []:
            for v in res.get("Vulnerabilities") or []:
                if v.get("Severity") in ids:
                    ids[v["Severity"]].add(v["VulnerabilityID"])
        name = d.get("ArtifactName", os.path.basename(p))
        name = re.sub(r"^(docker\.io|ghcr\.io)/", "", name)
        out.append((name, ids))
    return out


def chart5(repo, outdir, summary):
    before = trivy_counts(repo, "before")
    after = trivy_counts(repo, "after")
    same = [(n, len(i["CRITICAL"]), len(i["HIGH"])) for n, i in before] == [(n, len(i["CRITICAL"]), len(i["HIGH"])) for n, i in after]
    crit_sum = sum(len(i["CRITICAL"]) for _, i in before)
    crit_uni = len(set().union(*[i["CRITICAL"] for _, i in before]))
    m = re.search(r"S5: unikalne CVE CRITICAL \| (\d+) \(suma po obrazach\) / (\d+) unikalnych", summary)
    if m and (int(m.group(1)), int(m.group(2))) != (crit_sum, crit_uni):
        raise ChartError(f"niespójność CVE: JSON {crit_sum}/{crit_uni} vs summary {m.group(1)}/{m.group(2)}")
    fig, (l, b, w, h) = frame(
        f"Trzy obrazy niosą {crit_sum} CVE CRITICAL, a hardening namespace'u tego nie zmienia" if same else f"Obrazy: {crit_sum} CVE CRITICAL",
        f"Unikalne CVE na obraz (Trivy). {crit_sum} suma po obrazach, {crit_uni} unikalnych CVE CRITICAL; wynik identyczny przed i po" + ("." if same else " (UWAGA: różni się)."),
        "Źródło: results/before|after/trivy/*.json (unikalne VulnerabilityID per obraz i poziom); zgodne z results/summary.md. Łańcuch dostaw leży poza k8s (skan w CI, aktualizacja obrazów).")
    names = [n for n, _ in before]
    gs = fig.add_gridspec(1, 2, left=0.31, right=0.97, bottom=b + 0.08, top=b + h - 0.02, wspace=0.12)
    for gi, (sev, col, label) in enumerate((("CRITICAL", RED, "CRITICAL"), ("HIGH", ORANGE, "HIGH"))):
        ax = fig.add_subplot(gs[0, gi])
        vals = [len(i[sev]) for _, i in before]
        ax.barh(range(len(names)), vals, color=col, height=0.55)
        for yi, v in enumerate(vals):
            ax.text(v + max(vals) * 0.02, yi, str(v), va="center", fontsize=16, fontweight="bold")
        ax.set_xlim(0, max(vals) * 1.25)
        ax.set_ylim(len(names) - 0.4, -0.6)
        ax.set_title(f"CVE {label} (unikalne)", fontsize=16, fontweight="bold", loc="left")
        ax.set_yticks(range(len(names)))
        ax.set_yticklabels(names if gi == 0 else [""] * len(names))
        ax.tick_params(axis="y", length=0)
        ax.set_xlabel("liczba CVE")
    p = os.path.join(outdir, "5_podatnosci_obrazow.png")
    fig.savefig(p)
    plt.close(fig)
    return p


# --- wykres 6: pokrycie rdzenia ----------------------------------------------------------------------
TARGETS = [
    # (cel, scenariusze, scenariusz dla opisu mechanizmu)
    ("UDR i MongoDB", ["S8", "S4"], "S8"),
    ("WebUI", ["X3"], "X3"),
    ("NRF", ["S7"], "S7"),
    ("AMF / SMF (zasoby)", ["S6", "S9"], "S9"),
    ("UPF", ["S1", "S3"], "S3"),
    ("Multus N2/N3/N4", ["S10"], "S10"),
    ("Obrazy kontenerów", ["S5"], "S5"),
    ("Każda CNF (kontener, SA, sieć)", ["S1", "S2", "S3"], "S2"),
    ("Węzeł / control plane", ["X2"], "X2"),
]
STATE_STYLE = {"closed": ("zamknięte", GREEN), "partial": ("częściowo", YELLOW), "open": ("otwarte", ORANGE)}


def scen_state(row, which):
    st = row[which]
    if st["kind"] == "OK" or st["kind"] == "MIXED":
        return "closed"
    if which == "after" and st["p"] < row["before"]["p"]:
        return "partial"
    return "open"


def chart6(repo, outdir, summary):
    rows = {r["id"]: r for r in parse_verdicts(summary)}
    tm = parse_threat_model(repo)
    items = []
    for name, ids, mech_id in TARGETS:
        for i in ids:
            if i not in rows:
                raise ChartError(f"brak scenariusza {i} w summary.md")
            if i not in tm:
                raise ChartError(f"brak scenariusza {i} w docs/threat-model.md")
        agg = {}
        for which in ("before", "after"):
            sts = [scen_state(rows[i], which) for i in ids]
            agg[which] = "closed" if all(s == "closed" for s in sts) else ("open" if all(s == "open" for s in sts) else "partial")
        inferred = any(tm[i]["state"] != "ZMIERZONE" for i in ids)
        risk = max((tm[i]["risk"] or 0) for i in ids)
        items.append({"name": name, "ids": ids, "agg": agg, "inferred": inferred, "mech": tm[mech_id]["mech"], "risk": risk})
    cnt = {k: sum(1 for it in items if it["agg"]["after"] == k) for k in STATE_STYLE}
    fig, (l, b, w, h) = frame(
        f"Po hardeningu {cnt['closed']} z {len(items)} celów w rdzeniu zamknięte, {cnt['partial']} częściowo, {cnt['open']} otwarte",
        "Stan celu wynika ze scenariuszy przypisanych do niego (kolumna S): zamknięte = wszystkie BLOCKED, otwarte = żaden nie zamknięty, reszta = częściowo.",
        "Źródło: werdykty z results/summary.md; mechanizm, rodzaj dowodu i ryzyko 1–3 z docs/threat-model.md. Kreskowana ramka = wniosek z architektury (nie pomiar).")
    ax = fig.add_axes([l, b + 0.07, w, h - 0.07])
    ax.axis("off")
    colw = [3.0, 1.5, 1.5, 1.25, 3.75]
    tot = sum(colw)
    ax.set_xlim(0, tot)
    ax.set_ylim(len(items) + 1, 0)
    xs = [0]
    for cw in colw:
        xs.append(xs[-1] + cw)
    for ci, head in enumerate(("Cel w rdzeniu", "Przed", "Po", "Ryzyko 1–3", "Mechanizm k8s")):
        ax.text(xs[ci] + 0.06, 0.5, head, va="center", fontsize=15, fontweight="bold")
    ax.plot([0, tot], [1, 1], color="#555555", linewidth=1.2)
    for ri, it in enumerate(items, start=1):
        fit_text(ax, 0.06, ri + 0.5, f"{it['name']}", colw[0] - 0.1, va="center", fontsize=MIN_PT)
        for ci, which in ((1, "before"), (2, "after")):
            label, col = STATE_STYLE[it["agg"][which]]
            ax.add_patch(Rectangle((xs[ci] + 0.04, ri + 0.07), colw[ci] - 0.08, 0.86, facecolor=col, linewidth=2.0,
                                   edgecolor="#222222" if it["inferred"] else "white", linestyle="--" if it["inferred"] else "-"))
            ax.text(xs[ci] + colw[ci] / 2, ri + 0.5, label, ha="center", va="center", fontsize=MIN_PT, fontweight="bold", color=ink_for(col))
        ax.text(xs[3] + colw[3] / 2, ri + 0.5, str(it["risk"]), ha="center", va="center", fontsize=MIN_PT, fontweight="bold")
        fit_text(ax, xs[4] + 0.06, ri + 0.5, shorten(it["mech"].replace("`", "").split(";")[0], 36), colw[4] - 0.1, va="center", fontsize=MIN_PT, color="#222222")
    fig.legend(handles=[Patch(facecolor=GREEN, label="zamknięte"), Patch(facecolor=YELLOW, label="częściowo"), Patch(facecolor=ORANGE, label="otwarte"),
                        Patch(facecolor="white", edgecolor="#222222", linestyle="--", linewidth=2, label="wniosek z architektury")],
               loc="lower center", ncol=4, frameon=False, bbox_to_anchor=(0.5, b - 0.005), handlelength=1.4, columnspacing=1.2, fontsize=MIN_PT)
    p = os.path.join(outdir, "6_pokrycie_rdzenia.png")
    fig.savefig(p)
    plt.close(fig)
    return p


CHARTS = [("1", chart1), ("2", chart2), ("3", chart3), ("4", chart4), ("5", chart5), ("6", chart6)]


def main(argv):
    if len(argv) != 3:
        print("Użycie: python scripts/make_charts.py <katalog_repo> <katalog_wyjściowy>", file=sys.stderr)
        return 2
    repo, outdir = os.path.abspath(argv[1]), os.path.abspath(argv[2])
    os.makedirs(outdir, exist_ok=True)
    try:
        summary = load_summary(repo)
    except ChartError as e:
        print(f"BŁĄD: {e}", file=sys.stderr)
        return 1
    skipped = 0
    for num, fn in CHARTS:
        try:
            print(f"[+] wykres {num}: {fn(repo, outdir, summary)}")
        except ChartError as e:
            skipped += 1
            print(f"BŁĄD wykres {num}: {e} — POMINIĘTO", file=sys.stderr)
    return 1 if skipped else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
