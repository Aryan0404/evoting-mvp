#!/usr/bin/env python3
# backend/tools/bench_baseline_storage.py
"""
Section 6.3 — storage-layer capacity of the three ledgers, no ballot checks.
───────────────────────────────────────────────────────────────────────────

Drives one ledger as fast as it will acknowledge, with real ballot records of
the size the collectors write, and reports acknowledged writes per second
(mean, min, max over the run) and acknowledgement latency (p50, p99).

  pulsar    Pulsar + 4 BookKeeper nodes (E=3, Qw=2, Qa=2); reuses the Section
            6.9 stress driver (async producer, up to 20,000 writes in flight).
  etcd      3-member Raft cluster; one PUT per record, spread over the members.
  cometbft  4-validator BFT network; one broadcast_tx_commit per record, spread
            over the validators; a write counts only once it is in a block.

For etcd and CometBFT, PROCS client processes each keep INFLIGHT/PROCS
requests outstanding, so the Python client is not the bottleneck.

Run (inside the backend container):
  python -m tools.bench_baseline_storage --backend etcd --size k2 --seconds 20 --tag r1
"""

from __future__ import annotations

import argparse
import asyncio
import json
import multiprocessing as mp
import os
import statistics
import sys
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from app import baseline_ledgers as bl    # noqa: E402

OUT_DIR = os.environ.get("RESULTS_DIR", "/app/paper/results/docker")


def pct(xs, p):
    if not xs:
        return None
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(len(xs) * p))]


async def _drive(backend, eps, payloads, seconds, inflight, t0, proc_idx):
    import httpx
    acks, lat, fails, errs = [], [], 0, {}
    limits = httpx.Limits(max_connections=inflight, max_keepalive_connections=inflight)
    await asyncio.sleep(max(0.0, t0 - time.time()))   # all processes start together
    async with httpx.AsyncClient(timeout=httpx.Timeout(60.0), limits=limits) as c:
        counter = [proc_idx * 1_000_000_000]

        async def worker(w):
            nonlocal fails
            i = w
            while time.time() - t0 < seconds:
                p = payloads[i % len(payloads)]
                key = uuid.uuid4().hex
                url = eps[i % len(eps)]
                i += inflight
                ts = time.time()
                try:
                    if backend == "etcd":
                        r = await c.post(f"{url}/v3/kv/put", json=bl.etcd_put_body(key, p))
                        r.raise_for_status()
                        bl.parse_etcd(r.json())
                    else:
                        counter[0] += 1
                        r = await c.post(url, json=bl.cometbft_rpc_body(bl.cometbft_tx(key, p), counter[0]))
                        r.raise_for_status()
                        bl.parse_cometbft(r.json())
                    now = time.time()
                    acks.append(now - t0)
                    lat.append(now - ts)
                except Exception as e:           # counted, never retried: a failed write is a failure
                    fails += 1
                    k = type(e).__name__ + ": " + str(e)[:80]
                    errs[k] = errs.get(k, 0) + 1

        await asyncio.gather(*(worker(w) for w in range(inflight)))
    return acks, lat, fails, errs


def _proc(args):
    backend, eps, payloads, seconds, inflight, t0, idx = args
    return asyncio.run(_drive(backend, eps, payloads, seconds, inflight, t0, idx))


def run_http(backend, size, seconds, payloads, inflight, procs):
    eps = bl.endpoints(backend)
    per = max(1, inflight // procs)
    t0 = time.time() + 1.0                     # common start for all processes
    with mp.get_context("fork").Pool(procs) as pool:
        parts = pool.map(_proc, [(backend, eps, payloads, seconds, per, t0, i) for i in range(procs)])
    acks = [a for p in parts for a in p[0]]
    lat = [x for p in parts for x in p[1]]
    fails = sum(p[2] for p in parts)
    errs = {}
    for p in parts:
        for k, v in p[3].items():
            errs[k] = errs.get(k, 0) + v
    per_sec = {}
    for a in acks:
        if a >= 0:
            per_sec[int(a)] = per_sec.get(int(a), 0) + 1
    secs = [per_sec.get(i, 0) for i in range(int(seconds))]
    wall = max(acks) if acks else seconds
    return {"backend": backend, "payload": size, "payload_bytes": len(payloads[0]), "seconds": seconds,
            "inflight": per * procs, "client_procs": procs, "acked": len(acks), "failed": fails,
            "errors": errs, "wall_s": wall,
            "throughput_mean": statistics.mean(secs) if secs else 0,
            "throughput_min": min(secs) if secs else 0, "throughput_max": max(secs) if secs else 0,
            "throughput_overall": len(acks) / wall if wall else 0,
            "mb_per_s": len(acks) * len(payloads[0]) / wall / 1e6 if wall else 0,
            "ack_p50_ms": pct(lat, .5) * 1000 if lat else None,
            "ack_p99_ms": pct(lat, .99) * 1000 if lat else None,
            "per_second": secs}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--backend", choices=["pulsar", "etcd", "cometbft"], required=True)
    ap.add_argument("--size", default="k2", choices=["tiny", "k2", "k5"])
    ap.add_argument("--seconds", type=float, default=20)
    ap.add_argument("--inflight", type=int, default=int(os.environ.get("BASELINE_INFLIGHT", "512")))
    ap.add_argument("--procs", type=int, default=int(os.environ.get("BASELINE_CLIENT_PROCS", "4")))
    ap.add_argument("--tag", default="")
    args = ap.parse_args()

    from tools import bench_ledger_stress as bls
    import redis
    bb = redis.from_url(os.environ.get("BULLETIN_URL", "redis://bulletin:6379/0"), decode_responses=True)
    n_hex = bb.get("election:public_n")
    if not n_hex:
        sys.exit("No election key on the bulletin board — run tools.election_setup first.")
    print(f"  {args.backend}/{args.size}: preparing payloads ...", flush=True)
    payloads = bls.make_payloads(args.size, n_hex)
    print(f"  {args.backend}/{args.size}: {len(payloads[0]):,}-byte records for {args.seconds:.0f}s ...", flush=True)
    if args.backend == "pulsar":
        row = bls.run(args.size, args.seconds, payloads, os.environ.get("PULSAR_URL", "pulsar://pulsar:6650"))
        row.update({"backend": "pulsar", "inflight": 20000, "client_procs": 1, "errors": {}})
    else:
        row = run_http(args.backend, args.size, args.seconds, payloads, args.inflight, args.procs)

    os.makedirs(OUT_DIR, exist_ok=True)
    name = f"baseline_storage_{args.backend}_{args.size}{('_' + args.tag) if args.tag else ''}.json"
    with open(os.path.join(OUT_DIR, name), "w") as f:
        json.dump(row, f, indent=2)
    print(f"  {row['backend']:<9} {row['payload']:<5} acked {row['acked']:>9,}  failed {row['failed']:>6,}  "
          f"mean {row['throughput_mean']:>8,.0f}/s  (min {row['throughput_min']:,}, max {row['throughput_max']:,})  "
          f"ack p50 {(row['ack_p50_ms'] or 0):.1f} ms  p99 {(row['ack_p99_ms'] or 0):.1f} ms", flush=True)
    if row.get("errors"):
        print(f"  errors: {row['errors']}", flush=True)


if __name__ == "__main__":
    main()
