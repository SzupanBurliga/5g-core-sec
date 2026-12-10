#!/usr/bin/env python3
"""Faza 3/4 — statystyki z powtórzonych przebiegów (results/{before,after}/runs/).

Tylko biblioteka standardowa. Dla każdej metryki: n, mediana, min, max, średnia,
odchylenie standardowe. Format pliku wejściowego: results/<stan>/runs/<test>_<nr>.txt
(surowe dane; plik "<test>_warmup.txt" jest odrzucany z obliczeń, ale zachowany na dysku).

Użycie:
  python3 scripts/stats.py                 # tabela markdown dla wszystkich metryk, before+after
  python3 scripts/stats.py --json          # to samo jako JSON (dla innych narzędzi)
"""
from __future__ import annotations
import argparse
import glob
import json
import os
import re
import statistics as st
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Nazwa_metryki -> (wzorzec_pliku_bez_nr, regex z jedną grupą = wartość liczbowa, jednostka)
METRICS = {
    "ping_rtt_avg_ms":   ("ping",      r"rtt min/avg/max/mdev = [0-9.]+/([0-9.]+)/", "ms"),
    "ping_loss_pct":     ("ping",      r"([0-9.]+)% packet loss", "%"),
    "iperf_ul_mbps":     ("iperf_ul",  "json:end.sum_received.bits_per_second", "Mbit/s"),
    "iperf_dl_mbps":     ("iperf_dl",  "json:end.sum_received.bits_per_second", "Mbit/s"),
    "s6_ue_loss_pct":    ("s6@_ue_ping", r"([0-9.]+)% packet loss", "%"),
    "s6_ue_rtt_max_ms":  ("s6@_ue_ping", r"rtt min/avg/max/mdev = [0-9.]+/[0-9.]+/([0-9.]+)/", "ms"),
    "s9_ue_loss_pct":    ("s9@_ue_ping", r"([0-9.]+)% packet loss", "%"),
    "s9_ue_rtt_max_ms":  ("s9@_ue_ping", r"rtt min/avg/max/mdev = [0-9.]+/[0-9.]+/([0-9.]+)/", "ms"),
    "s9_new_reg_time_s": ("s9@_new_registration", r"Czas do uesimtun0 \(lub timeout\): ([0-9.]+) s", "s"),
    "reg_baseline_time_s": ("reg_baseline", r"Czas do uesimtun0 \(lub timeout\): ([0-9.]+) s", "s"),
}


def runs_dir(state: str) -> str:
    return os.path.join(REPO_ROOT, "results", state, "runs")


FAILED = {}  # (stan, prefix) -> liczba przebiegów iperf3 zakończonych błędem (nie wchodzą do statystyk)


def collect(state: str, prefix: str, pattern: str):
    """Zwraca listę (nr, wartość) dla plików <prefix>_<nr>.txt (nr != 'warmup')."""
    d = runs_dir(state)
    out = []
    prefix0 = prefix
    FAILED[(state, prefix0)] = 0
    prefix, _, suffix = prefix.partition("@")  # "s6@_ue_ping" -> pliki s6_<nr>_ue_ping.txt
    for path in sorted(glob.glob(os.path.join(d, f"{prefix}_*{suffix}.txt"))):
        base = os.path.basename(path)[len(prefix) + 1:-4 - len(suffix)]
        if not re.fullmatch(r"(?:[0-9]+|warmup)(?:_retry)?", base):
            continue
        if base == "warmup":
            continue
        try:
            text = open(path, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        if pattern.startswith("json:"):
            try:
                obj, _ = json.JSONDecoder().raw_decode(text[text.index("{"):])
                if obj.get("error"):
                    FAILED[(state, prefix0)] = FAILED.get((state, prefix0), 0) + 1
                    continue
                for key in pattern[5:].split("."):
                    obj = obj[key]
                out.append((base, float(obj) / 1e6))
            except (ValueError, KeyError, TypeError):
                pass
            continue
        m = re.search(pattern, text)
        if m:
            try:
                out.append((base, float(m.group(1))))
            except ValueError:
                pass
    return out


def summarize(values):
    if not values:
        return None
    vals = [v for _, v in values]
    return {
        "n": len(vals),
        "median": round(st.median(vals), 3),
        "min": round(min(vals), 3),
        "max": round(max(vals), 3),
        "mean": round(st.mean(vals), 3),
        "stdev": round(st.pstdev(vals), 3) if len(vals) > 1 else 0.0,
    }


def fmt_cell(summary, unit):
    if not summary:
        return "brak danych"
    return f"{summary['median']} [{summary['min']}-{summary['max']}] {unit}, n={summary['n']}"


def ranges_overlap(a, b):
    if not a or not b:
        return None
    return not (a["max"] < b["min"] or b["max"] < a["min"])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--json", action="store_true", help="wypisz JSON zamiast tabeli markdown")
    args = ap.parse_args()

    result = {}
    for name, (prefix, pattern, unit) in METRICS.items():
        before = summarize(collect("before", prefix, pattern))
        after = summarize(collect("after", prefix, pattern))
        overlap = ranges_overlap(before, after)
        fb, fa = FAILED.get(("before", prefix), 0), FAILED.get(("after", prefix), 0)
        result[name] = {"unit": unit, "before": before, "after": after, "overlap": overlap,
                        "failed_before": fb, "failed_after": fa}

    if args.json:
        print(json.dumps(result, indent=2, ensure_ascii=False))
        return

    print("| Metryka | Przed (mediana [min-max], n) | Po (mediana [min-max], n) | Wniosek |")
    print("| --- | --- | --- | --- |")
    for name, d in result.items():
        before_cell = fmt_cell(d["before"], d["unit"]) + (f" (+{d['failed_before']} nieudanych)" if d["failed_before"] else "")
        after_cell = fmt_cell(d["after"], d["unit"]) + (f" (+{d['failed_after']} nieudanych)" if d["failed_after"] else "")
        if d["failed_before"] or d["failed_after"]:
            concl = "porównanie NIEWIARYGODNE: przebiegi zakończone błędem (zawieszenie iperf3), liczą się osobno"
        elif d["overlap"] is None:
            concl = "brak danych w co najmniej jednym stanie"
        elif d["overlap"]:
            concl = "brak rozróżnialnej różnicy (zakresy min-max nakładają się)"
        else:
            concl = "różnica (zakresy min-max NIE nakładają się)"
        print(f"| {name} | {before_cell} | {after_cell} | {concl} |")


if __name__ == "__main__":
    sys.exit(main())
