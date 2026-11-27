# Controlled baseline: same collectors, same ballots, same checks, three ledgers

```
date_utc: 2026-11-27T05:44:14Z
git_commit: 384e475
host: Apple M2, 16 GB
docker: 8 CPUs, 11.8 GB
pulsar: apachepulsar/pulsar:3.1.0, 4 bookies, E=3 Qw=2 Qa=2
etcd: gcr.io/etcd-development/etcd:v3.5.17, 3 members
cometbft: cometbft/cometbft:v0.38.17, 4 validators, timeout_commit 200ms, persistent_kvstore
repeats: 3; votes: 20000; rate: 100; duration: 60; storage_seconds: 20
```

## A. Storage layer alone (no ballot checks), 2-candidate ballot records

| Ledger | Runs | Writes/s (mean ± sd over runs) | Per run | Ack p50 ms | Ack p99 ms | Failed |
|---|---|---|---|---|---|---|
| Pulsar + BookKeeper (no consensus per vote) | 3 | 11,306 ± 1,034 | 10,118, 12,002, 11,797 | 318.3 | 1,727.6 | 0 |
| etcd, 3 members (Raft per vote) | 3 | 1,023 ± 107 | 1,066, 901, 1,101 | 476.6 | 1,010.0 | 0 |
| CometBFT, 4 validators (BFT per vote) | 3 | 110 ± 5 | 109, 106, 116 | 4,404.1 | 6,946.9 | 0 |

## B. End-to-end ceiling (closed loop, concurrency 100, every proof and signature verified)

| Ledger | Runs | Accepted votes/s (mean ± sd) | Per run | p50 ms | p99 ms | Not accepted |
|---|---|---|---|---|---|---|
| Pulsar + BookKeeper (no consensus per vote) | 3 | 130.7 ± 11.1 | 117.9, 135.9, 138.3 | 473.0 | 2,918.6 | 64 |
| etcd, 3 members (Raft per vote) | 3 | 123.6 ± 13.1 | 134.7, 127.1, 109.1 | 335.4 | 3,224.5 | 102 |
| CometBFT, 4 validators (BFT per vote) | 3 | 41.5 ± 6.6 | 47.8, 34.6, 42.2 | 2,243.7 | 6,498.3 | 76 |

## C. Latency at a fixed offered rate (open loop)

| Ledger | Runs | Offered/s | Accepted/s | p50 ms (mean ± sd) | p95 ms | p99 ms (mean ± sd) | Not accepted |
|---|---|---|---|---|---|---|---|
| Pulsar + BookKeeper (no consensus per vote) | 3 | 100.0 | 98.7 | 593.7 ± 917.3 | 1,998.6 | 2,680.2 ± 3,240.6 | 146 |
| etcd, 3 members (Raft per vote) | 3 | 100.0 | 99.9 | 40.4 ± 0.8 | 63.9 | 143.8 ± 46.3 | 0 |
| CometBFT, 4 validators (BFT per vote) | 3 | 100.0 | 62.9 | 6,881.0 ± 736.6 | 10,220.1 | 11,801.9 ± 921.6 | 5,924 |

## Ratios

- Storage alone: Pulsar/BookKeeper accepted 11.1× the writes per second of etcd, 3 members (Raft per vote).
- End to end: 1.06× the accepted votes per second of etcd, 3 members (Raft per vote).
- At 100.0/s: p50 40 ms with etcd, 3 members (Raft per vote) vs 594 ms with Pulsar.
- Storage alone: Pulsar/BookKeeper accepted 102.6× the writes per second of CometBFT, 4 validators (BFT per vote).
- End to end: 3.15× the accepted votes per second of CometBFT, 4 validators (BFT per vote).
- At 100.0/s: p50 6881 ms with CometBFT, 4 validators (BFT per vote) vs 594 ms with Pulsar.
