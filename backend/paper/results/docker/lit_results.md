# Literature-matched benchmarks

Published figures are copied from each paper; ours are measured on this machine with every ballot proof and device signature verified. 'n/a' = not run yet.

## Two voting modes: write and read speed (Razaque Sec. 4.2 modes; N as in Razaque Fig. 10 and Patel Table 2)

| Mode | Votes | Write votes/s | First try | Write p50 / p99 ms | Ledger read/s | PostgreSQL read/s | Receipt lookups/s | Audit paths/s | Count s | Correct |
|---|---|---|---|---|---|---|---|---|---|---|
| even | 1,000 | 16.7 | 1,000/1,000 | 42.8 / 2914.5 | 3337.8 | 9282.9 | 3885.2 | 92.6 | 0.429 | True |
| even | 2,000 | 33.3 | 2,000/2,000 | 42.3 / 47.4 | 5821.4 | 16312.8 | 7062.9 | 87.4 | 0.538 | True |
| even | 3,000 | 50.0 | 3,000/3,000 | 42.6 / 70.4 | 6427.3 | 15652.3 | 6565.9 | 34.5 | 0.7 | True |
| even | 4,000 | 66.6 | 4,000/4,000 | 59.9 / 119.8 | 7557.8 | 14536.2 | 4893.6 | 25.0 | 0.917 | True |
| even | 5,000 | 83.2 | 5,000/5,000 | 72.6 / 307.1 | 8495.7 | 15554.1 | 4509.9 | 19.4 | 1.014 | True |
| burst | 1,000 | 95.2 | 753/1,000 | 4635.0 / 7340.5 | 6474.2 | 13044.5 | 5525.6 | 171.4 | 0.459 | True |
| burst | 2,000 | 86.5 | 819/2,000 | 9511.9 / 16471.1 | 11122.0 | 18182.3 | 7110.0 | 89.1 | 0.547 | True |
| burst | 3,000 | 89.9 | 1,832/3,000 | 15102.3 / 26730.9 | 11536.5 | 16756.0 | 6200.8 | 53.8 | 0.754 | True |
| burst | 4,000 | 94.9 | 2,529/4,000 | 18616.6 / 35317.4 | 13669.1 | 15188.9 | 5732.1 | 30.6 | 0.862 | True |
| burst | 5,000 | 97.5 | 2,781/5,000 | 23377.9 / 47198.5 | 15162.1 | 16093.1 | 6269.3 | 21.0 | 1.002 | True |

Published: Razaque BCVS counts 1,000-5,000 votes in 4-8 s (Fig. 10; 7.42 s at 5,000 in Table 4; Follow My Vote 8.62 s, Agora 9.81 s, Votem 9.81 s, Horizon State 11 s). Patel (IBFT, 5 nodes): write 17/31/48/42/40 TPS at 1,000-5,000 transactions, peak 52 TPS; read (balance query) peak 162 TPS.

## 15-minute voting window (Razaque Figs. 5, 8, 9)

| Mode | Minute | Votes cast | Durable in ledger | Verified by replica |
|---|---|---|---|---|
| even | 0 | 0 | 0 (None%) | 0 (None%) |
| even | 5 | 23,996 | 23,996 (99.97%) | 23,753 (98.95%) |
| even | 10 | 46,390 | 46,445 (96.81%) | 46,320 (96.55%) |
| even | 15 | 69,533 | 69,601 (96.72%) | 69,560 (96.66%) |
| even | 20 | 72,000 | 72,000 (100.0%) | 72,000 (100.0%) |
| even | latency | p50 3598.7 ms, p99 59887.9 ms | retries 14,592 | all verified 1.1 s after the last vote |
| burst | 0 | 0 | 0 (None%) | 0 (None%) |
| burst | 5 | 24,000 | 24,001 (99.73%) | 23,730 (98.6%) |
| burst | 10 | 47,038 | 47,145 (98.22%) | 47,026 (97.97%) |
| burst | 15 | 70,391 | 70,391 (97.77%) | 70,395 (97.77%) |
| burst | 20 | 72,000 | 72,000 (100.0%) | 72,000 (100.0%) |
| burst | latency | p50 7598.2 ms, p99 54436.8 ms | retries 22,850 | all verified 5.1 s after the last vote |

Published (votes cast in 15 min): BCVS 2,292; Votem 2,084; Follow My Vote 1,998; Horizon State 1,998; Agora 1,882. Confirmed transactions within 20 min: BCVS 99.99%, Horizon State 56.89%. Audited/verified votes after 10 h: BCVS 95%.

## Fixed send rates, 1,000 votes x 5 rounds (Saeed et al. 2022, Hyperledger Fabric + Caliper)

| Send rate/s | Succ | Fail | Throughput/s | Avg latency s | Max latency s |
|---|---|---|---|---|---|
| 50 | 5,000 | 0 | 49.9 | 0.047 | 0.201 |
| 100 | 5,000 | 0 | 91.0 | 1.142 | 5.967 |
| 150 | 4,671 | 329 | 100.3 | 2.641 | 6.097 |
| 200 | 3,846 | 1,154 | 100.3 | 3.172 | 6.199 |
| 250 | 3,152 | 1,848 | 96.4 | 3.501 | 6.413 |

Published: peak 97 TPS (block timeout 5 s); 61 TPS peak when varying block size; latency up to 10-13 s at short block timeouts.

## Sequential clients (Khan et al. 2020, MultiChain, permissioned)

| Clients | Votes | Votes/s | s per vote | Peak / worst 10 s votes/s |
|---|---|---|---|---|
| 1 | 9,000 | 21.2 | 0.0471 | 21.7 / 14.5 |
| 7 | 22,200 | 54.2 | 0.1288 | 60.2 / 46.0 |

Published: case 1 (one client, ~9,000 tx) peak 23.01 TPS, worst 12.71 TPS, 0.043 s per tx; case 3 (seven clients, 222,000 tx) about 0.10 s per tx.

## 10,000 votes submitted at once (ScalEVote)

Ours: 10,000/10,000 accepted (496 at the first try), all done in 163.8 s (61.1 votes/s); end-to-end latency 95900.7 +/- 42967.8 ms (max 162725.8 ms).

Published: up to 10,000 concurrent votes with 10 regional servers; average end-to-end latency under 2,300 ms (+/- 1,612 ms).

## Accuracy versus send rate (Razaque Fig. 7)

| Offered/s | Acked/s | Ack p99 ms | Read back/s | Identical, in order |
|---|---|---|---|---|
| 1,000 | 998.8 | 48.7 | 20681.2 | 100.0% |
| 2,000 | 1997.7 | 55.3 | 31892.4 | 100.0% |
| 3,000 | 2880.8 | 140.7 | 26438.1 | 100.0% |
| 4,000 | 3993.7 | 519.8 | 36143.8 | 100.0% |
| 5,000 | 4806.7 | 607.0 | 26489.9 | 100.0% |
| 6,000 | 5984.4 | 160.7 | 34990.1 | 100.0% |
| 7,000 | 4893.7 | 718.7 | 15436.8 | 100.0% |
| 8,000 | 4350.9 | 1171.1 | 16595.8 | 100.0% |

Published: accuracy falls as the send rate rises from 1,000 to 8,000 tps; BCVS highest (about 95% at 6,000 tps; Table 4: 95.02%).

## Verifying an election record (ElectionGuard verifier study, College Park shape)

Ours: 6 contests x 3 options per ballot, 3-of-5 trustees, 8 processes.

| Ballots | Verify s (mean +/- SD) | All proofs valid | Tally correct |
|---|---|---|---|
| 25 | 1.693 +/- 0.083 | True | True |
| 50 | 2.921 +/- 0.085 | True | True |
| 100 | 4.908 +/- 0.04 | True | True |
| 250 | 10.606 +/- 0.197 | True | True |
| 500 | 19.695 +/- 0.121 | True | True |
| 750 | 28.76 +/- 0.197 | True | True |
| 1,000 | 37.679 +/- 0.162 | True | True |
| 1,341 | 51.17 +/- 1.541 | True | True |

Published (1,341 ballots): Go verifier 11.13 s on a 20-core i9, 30.18 s on an 8-core M1; MITRE Julia 74.05 s / 142.70 s.

## Per-operation costs (MERGE, 7 contests x 4 selections)

| Operation | Ours | MERGE (EC ElGamal, Xeon E5-2680 v3) |
|---|---|---|
| Encrypt + ZKP per ballot | 925.5 ms | about 20 ms |
| Verify per ballot | 192.4 ms | about 15 ms |
| Homomorphic tally per encryption | 0.0064 ms | 0.22 ms |
| Tally decryption per encryption, 3 trustees | 58.61 ms | 2.2 ms |

## Tally of 64 and 1,024 voters (STARK vector-commitment study)

| Voters | Ours: core-minutes | Ours: peak process memory | Published: core-minutes | Published: peak RAM |
|---|---|---|---|---|
| 64 | 0.00397 | 147.9 MB | 1.15 | 1.38 GB |
| 1,024 | 0.00436 | 149.6 MB | 20.8 | 11.82 GB (Harrison & Haines: 175.41 GB) |

Not like for like: the published figures include generating a STARK proof that the tally is correct; ours are the homomorphic tally plus 3-of-5 threshold decryption, whose correctness anyone can re-check by recomputing the product of the published ciphertexts.

Abuidris et al. (PSC-Bchain): >60 TPS and ~27 s latency at 1,000 simulated nodes — node-count simulation, no matching run on one machine; compare against the throughput and latency rows above.

