#!/usr/bin/env python3
# backend/tools/summarise_baseline.py
"""
Summarise the controlled-baseline runs (Section 6.3) into three tables:
storage-layer capacity, end-to-end ceiling, and latency at a fixed rate.
Means are over runs; ± is the sample standard deviation over runs.

  python -m tools.summarise_baseline --dir /app/paper/results/baseline
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import statistics

LEDGERS = [("pulsar", "Pulsar + BookKeeper (no consensus per vote)"),
           ("etcd", "etcd, 3 members (Raft per vote)"),
           ("cometbft", "CometBFT, 4 validators (BFT per vote)")]


def ms(xs):
    xs = [x for x in xs if x is not None]
    if not xs:
        return None, None
    return statistics.mean(xs), (statistics.stdev(xs) if len(xs) > 1 else 0.0)


def fmt(m, s, nd=1):
    if m is None:
        return "—"
    return f"{m:,.{nd}f} ± {s:,.{nd}f}" if s else f"{m:,.{nd}f}"


def load(path):
    with open(path) as f:
        return json.load(f)


def runs(d, pattern):
    files = sorted(glob.glob(os.path.join(d, pattern)), key=lambda p: int(re.search(r"_r(\d+)\.json$", p).group(1)) if re.search(r"_r(\d+)\.json$", p) else 0)
    return [load(p) for p in files]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", default=os.environ.get("RESULTS_DIR", "/app/paper/results/baseline"))
    a = ap.parse_args()
    d = a.dir
    summary = {}
    out = []
    out.append("# Controlled baseline: same collectors, same ballots, same checks, three ledgers\n")
    setup = os.path.join(d, "setup.txt")
    if os.path.exists(setup):
        out.append("```\n" + open(setup).read().strip() + "\n```\n")

    out.append("## A. Storage layer alone (no ballot checks), 2-candidate ballot records\n")
    out.append("| Ledger | Runs | Writes/s (mean ± sd over runs) | Per run | Ack p50 ms | Ack p99 ms | Failed |")
    out.append("|---|---|---|---|---|---|---|")
    for key, name in LEDGERS:
        rs = runs(d, f"baseline_storage_{key}_k2_r*.json")
        if not rs:
            continue
        m, s = ms([r["throughput_mean"] for r in rs])
        p50, _ = ms([r.get("ack_p50_ms") for r in rs])
        p99, _ = ms([r.get("ack_p99_ms") for r in rs])
        per = ", ".join(format(r["throughput_mean"], ",.0f") for r in rs)
        out.append(f"| {name} | {len(rs)} | {fmt(m, s, 0)} | {per} | "
                   f"{fmt(p50, 0)} | {fmt(p99, 0)} | {sum(r['failed'] for r in rs):,} |")
        summary.setdefault(key, {})["storage"] = {"runs": len(rs), "mean": m, "sd": s, "per_run": [r["throughput_mean"] for r in rs],
                                                   "ack_p50_ms": p50, "ack_p99_ms": p99, "failed": sum(r["failed"] for r in rs),
                                                   "payload_bytes": rs[0].get("payload_bytes")}

    out.append("\n## B. End-to-end ceiling (closed loop, concurrency 100, every proof and signature verified)\n")
    out.append("| Ledger | Runs | Accepted votes/s (mean ± sd) | Per run | p50 ms | p99 ms | Not accepted |")
    out.append("|---|---|---|---|---|---|---|")
    for key, name in LEDGERS:
        rs = runs(d, f"load_closed_{key}_r*.json")
        if not rs:
            continue
        m, s = ms([r["throughput_per_s"] for r in rs])
        p50, _ = ms([r.get("p50_ms") for r in rs])
        p99, _ = ms([r.get("p99_ms") for r in rs])
        rej = sum(r.get("rejected_or_failed", 0) for r in rs)
        per = ", ".join(str(r["throughput_per_s"]) for r in rs)
        out.append(f"| {name} | {len(rs)} | {fmt(m, s)} | {per} | "
                   f"{fmt(p50, 0)} | {fmt(p99, 0)} | {rej:,} |")
        summary.setdefault(key, {})["ceiling"] = {"runs": len(rs), "mean": m, "sd": s, "per_run": [r["throughput_per_s"] for r in rs],
                                                   "p50_ms": p50, "p99_ms": p99, "not_accepted": rej,
                                                   "votes": rs[0].get("votes")}

    out.append("\n## C. Latency at a fixed offered rate (open loop)\n")
    out.append("| Ledger | Runs | Offered/s | Accepted/s | p50 ms (mean ± sd) | p95 ms | p99 ms (mean ± sd) | Not accepted |")
    out.append("|---|---|---|---|---|---|---|---|")
    for key, name in LEDGERS:
        rs = runs(d, f"load_open_{key}_r*.json")
        if not rs:
            continue
        L = [r["legit"] for r in rs]
        acc, _ = ms([x["throughput_per_s"] for x in L])
        p50, s50 = ms([x.get("p50_ms") for x in L])
        p95, _ = ms([x.get("p95_ms") for x in L])
        p99, s99 = ms([x.get("p99_ms") for x in L])
        rej = sum(x.get("rejected_or_failed", 0) for x in L)
        offered = rs[0].get("offered_rate", "—")
        out.append(f"| {name} | {len(rs)} | {offered} | {fmt(acc, 0)} | {fmt(p50, s50)} | {fmt(p95, 0)} | {fmt(p99, s99)} | {rej:,} |")
        summary.setdefault(key, {})["latency"] = {"runs": len(rs), "offered": offered, "accepted": acc,
                                                   "p50_ms": p50, "p50_sd": s50, "p95_ms": p95, "p99_ms": p99, "p99_sd": s99,
                                                   "not_accepted": rej}

    p = summary.get("pulsar", {})
    lines = []
    for key, name in LEDGERS[1:]:
        o = summary.get(key, {})
        if "storage" in p and "storage" in o and o["storage"]["mean"]:
            lines.append(f"- Storage alone: Pulsar/BookKeeper accepted {p['storage']['mean'] / o['storage']['mean']:.1f}× the writes per second of {name}.")
        if "ceiling" in p and "ceiling" in o and o["ceiling"]["mean"]:
            lines.append(f"- End to end: {p['ceiling']['mean'] / o['ceiling']['mean']:.2f}× the accepted votes per second of {name}.")
        if "latency" in p and "latency" in o and p["latency"]["p50_ms"]:
            lines.append(f"- At {o['latency']['offered']}/s: p50 {o['latency']['p50_ms']:.0f} ms with {name} vs {p['latency']['p50_ms']:.0f} ms with Pulsar.")
    if lines:
        out.append("\n## Ratios\n")
        out += lines

    with open(os.path.join(d, "baseline_summary.json"), "w") as f:
        json.dump(summary, f, indent=2)
    print("\n".join(out))


if __name__ == "__main__":
    main()
