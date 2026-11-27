#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
#  Controlled baseline for the paper (Section 6.3): the same collectors, the
#  same ballots and the same Algorithm 1 checks, appending to three ledgers on
#  the same machine:
#
#    pulsar    Pulsar + 4 BookKeeper nodes, E=3/Qw=2/Qa=2   (no consensus per vote)
#    etcd      3-member etcd cluster                         (Raft per vote)
#    cometbft  4-validator CometBFT network                  (BFT per vote)
#
#    ./run_baseline.sh smoke            # 10-minute check that all three ledgers work
#    ./run_baseline.sh                  # all three ledgers (~60–80 min)
#    ./run_baseline.sh etcd cometbft    # selected ledgers
#
#  For every ledger, three measurements, each repeated REPEATS times from an
#  empty ledger:
#    storage  the ledger alone, no ballot checks, as fast as it acknowledges
#    ceiling  closed loop, VOTES full ballots at concurrency 100
#    latency  open loop, RATE votes/s for DURATION s
#  During all of them the verification services (ledger worker, primary
#  verifier, replica) are stopped and the other ledgers are switched off, so
#  each ledger gets the same machine.
#
#  Results: backend/paper/results/baseline/  (baseline_summary.md at the end)
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail
cd "$(dirname "$0")" || exit 1

C="docker compose -f docker-compose.yml -f docker-compose.cluster.yml -f docker-compose.baseline.yml"
CP="$C --profile etcd --profile bft"
OUT="backend/paper/results/baseline"
IN_OUT="/app/paper/results/baseline"
REPEATS="${REPEATS:-3}"
VOTES="${VOTES:-20000}"
RATE="${RATE:-100}"
DURATION="${DURATION:-60}"
STORAGE_SECONDS="${STORAGE_SECONDS:-20}"
PARTS="${PARTS:-storage ceiling latency}"   # e.g. PARTS=latency reruns only the latency runs
WARMUP="${WARMUP:-0}"                        # seconds at the same rate before each latency run, not measured
LEDGERS="${*:-pulsar etcd cometbft}"
if [ "${1:-}" = "smoke" ]; then          # tiny runs, separate folder, never mixed with real results
  REPEATS=1; VOTES=500; DURATION=10; STORAGE_SECONDS=5; RATE=50
  OUT="backend/paper/results/baseline_smoke"; IN_OUT="/app/paper/results/baseline_smoke"
  shift; LEDGERS="${*:-pulsar etcd cometbft}"   # e.g. ./run_baseline.sh smoke cometbft
fi
PROJECT="$(basename "$PWD" | tr '[:upper:]' '[:lower:]')"
PULSAR_SVCS="zookeeper bookie1 bookie2 bookie3 bookie4 pulsar"
ETCD_SVCS="etcd1 etcd2 etcd3"
BFT_SVCS="cometbft0 cometbft1 cometbft2 cometbft3"
FAILED=""

mkdir -p "$OUT"
log()   { echo "[$(date +%H:%M:%S)] $*" | tee -a "$OUT/run_log.txt"; }
be()    { $C exec -T -e RESULTS_DIR="$IN_OUT" backend "$@"; }
quiet() { grep --line-buffered -v -E '^[0-9-]+ [0-9:.]+ (INFO|WARN) |ClientConnection|ConnectionPool|HandlerBase|ProducerImpl|ConsumerImpl|BinaryProtoLookup|ClientImpl'; }

wait_for() {  # wait_for <description> <timeout_s> <command...>
  local what="$1" limit="$2"; shift 2
  printf "   waiting for %s" "$what"
  local i=0
  while [ "$i" -lt "$limit" ]; do
    if "$@" >/dev/null 2>&1; then echo " — ready"; return 0; fi
    printf "."; sleep 1; i=$((i + 1))
  done
  echo " — TIMED OUT"; return 1
}

run_step() {  # run_step <name> <output file> <command...>
  local name="$1" file="$2"; shift 2
  log "→ $name"
  "$@" 2>&1 | quiet | tee "$OUT/$file"
  local rc=${PIPESTATUS[0]}
  if [ "$rc" -ne 0 ]; then log "!! $name failed (exit $rc)"; FAILED="$FAILED|$name"; fi
  return 0
}

MIN_FREE_GB="${MIN_FREE_GB:-8}"
docker_free_gb() {  # free space on Docker Desktop's own disk (not the Mac's), in GB
  docker run --rm --entrypoint df apachepulsar/pulsar:3.1.0 -Pk / 2>/dev/null \
    | awk 'NR==2 {printf "%d", $4/1048576}'
}
MIN_HOST_FREE_GB="${MIN_HOST_FREE_GB:-5}"
host_free_gb() {  # free space on the computer itself: Docker Desktop's disk is a file there and turns read-only when the host fills
  df -Pk "$HOME" 2>/dev/null | awk 'NR==2 {printf "%d", $4/1048576}'
}
disk_guard() {  # stop cleanly before a disk fills (a full disk turns Docker read-only)
  local free host; free=$(docker_free_gb); host=$(host_free_gb)
  if [ -n "$free" ] && [ "$free" -lt "$MIN_FREE_GB" ]; then
    log "!! only ${free} GB free on Docker's disk (need ${MIN_FREE_GB}). Stopping before it fills up."
    log "   Free space (see README, 'Consensus baseline'), then rerun ./run_baseline.sh"
    exit 1
  fi
  if [ -n "$host" ] && [ "$host" -lt "$MIN_HOST_FREE_GB" ]; then
    log "!! only ${host} GB free on this computer (need ${MIN_HOST_FREE_GB}). Stopping before Docker turns read-only."
    log "   Free space on the computer, then rerun ./run_baseline.sh"
    exit 1
  fi
  echo "   free: Docker disk ${free:-?} GB, computer ${host:-?} GB" >> "$OUT/run_log.txt"
  return 0
}

# ── preflight ────────────────────────────────────────────────────────────────
if ! docker info >/dev/null 2>&1; then
  echo "Docker is not running. Start Docker Desktop, wait for 'Engine running', then rerun."; exit 1
fi
if [ ! -f .env ]; then
  echo "No .env yet: run ./run_paper_experiments.sh smoke once first (it creates .env and builds the stack)."; exit 1
fi
DOCKER_CPUS=$(docker info --format '{{.NCPU}}' 2>/dev/null)
DOCKER_MEM_GB=$(docker info --format '{{.MemTotal}}' 2>/dev/null | awk '{printf "%d", $1/1073741824}')
if [ "${DOCKER_MEM_GB:-0}" -lt 11 ] || [ "${DOCKER_CPUS:-0}" -lt 8 ]; then
  echo "!! Docker has ${DOCKER_CPUS:-?} CPUs and ${DOCKER_MEM_GB:-?} GB; the paper used 8 CPUs and 12 GB (Docker Desktop → Settings → Resources)."
fi
log "Pulling the baseline images (etcd, CometBFT) ..."
if ! $CP pull etcd1 cometbft-init; then
  log "!! could not pull the etcd or CometBFT image. Check the internet connection, or set"
  log "   ETCD_IMAGE / COMETBFT_IMAGE to an available tag (see docker-compose.baseline.yml)."
  exit 1
fi
FREE0=$(docker_free_gb); HOST0=$(host_free_gb)
log "Free space: Docker disk ${FREE0:-?} GB, computer ${HOST0:-?} GB"
if [ -n "$HOST0" ] && [ "$HOST0" -lt 12 ]; then
  log "!! The full run needs at least 12 GB free on this computer; there are ${HOST0} GB. Free space, then rerun."
  exit 1
fi
if [ -n "$FREE0" ] && [ "$FREE0" -lt 15 ]; then
  log "!! The full run needs at least 15 GB free on Docker's disk; there are ${FREE0} GB."
  log "   Free space or raise Docker Desktop → Settings → Resources → Disk usage limit, then rerun."
  exit 1
fi

# ── ledger control ───────────────────────────────────────────────────────────
failure_logs() {  # failure_logs <name> <services...>: keep the evidence, then stop
  local name="$1"; shift
  { echo "== $(date)"; $CP ps -a; $CP logs --tail 60 "$@"; } > "$OUT/${name}_failure.txt" 2>&1
  log "!! $name did not come up; container logs saved in $OUT/${name}_failure.txt"
  exit 1
}
backend_ready() { curl -sf http://localhost:8000/docs; }

pulsar_fresh() {  # a new, empty Pulsar cluster: deleting a topic does not give the storage nodes their disk back in time
  $C rm -sfv $PULSAR_SVCS pulsar-init >/dev/null 2>&1
  $C up -d $PULSAR_SVCS >/dev/null 2>&1 || failure_logs pulsar $PULSAR_SVCS pulsar-init
  pulsar_on
}
pulsar_on() {
  $C start $PULSAR_SVCS >/dev/null 2>&1
  wait_for "Pulsar broker + 4 storage nodes" 300 $C exec -T pulsar curl -sf http://localhost:8080/admin/v2/brokers/health || exit 1
  $C exec -T pulsar bin/pulsar-admin namespaces set-persistence public/default \
    --bookkeeper-ensemble 3 --bookkeeper-write-quorum 2 --bookkeeper-ack-quorum 2 --ml-mark-delete-max-rate 0 >/dev/null
  $C exec -T pulsar bin/pulsar-admin namespaces set-retention public/default --size -1 --time -1 >/dev/null
}
pulsar_off() { $C stop $PULSAR_SVCS >/dev/null 2>&1; }

etcd_fresh() {  # a new, empty 3-member cluster
  $CP rm -sfv $ETCD_SVCS >/dev/null 2>&1
  $CP up -d --no-deps $ETCD_SVCS >/dev/null 2>&1 || failure_logs etcd $ETCD_SVCS
  wait_for "etcd (3 members, leader elected)" 120 sh -c "$C exec -T backend curl -sf http://etcd1:2379/health | grep -q '\"health\":\"true\"'" || failure_logs etcd $ETCD_SVCS
}
etcd_off() { $CP stop $ETCD_SVCS >/dev/null 2>&1; }

bft_fresh() {  # a new 4-validator network from a new genesis
  $CP rm -sfv $BFT_SVCS cometbft-init >/dev/null 2>&1
  docker volume rm -f "${PROJECT}_cometbft_data" >/dev/null 2>&1
  $CP up -d --no-deps cometbft-init >/dev/null 2>&1
  wait_for "CometBFT genesis" 120 sh -c "[ \"\$(docker inspect -f '{{.State.Status}}' \$($CP ps -aq cometbft-init))\" = exited ]" || failure_logs cometbft cometbft-init
  $CP logs cometbft-init > "$OUT/cometbft_config.txt" 2>&1
  $CP up -d --no-deps $BFT_SVCS >/dev/null 2>&1 || failure_logs cometbft cometbft-init $BFT_SVCS
  local n
  for n in 0 1 2 3; do
    wait_for "validator $n producing blocks" 180 bft_height_ok "$n" || failure_logs cometbft cometbft-init $BFT_SVCS
  done
}
bft_height_ok() {  # validator $1 has committed at least 3 blocks (checked inside the backend container)
  $C exec -T backend python -c "import json,sys,urllib.request; h=int(json.load(urllib.request.urlopen('http://cometbft$1:26657/status',timeout=3))['result']['sync_info']['latest_block_height']); sys.exit(0 if h>=3 else 1)"
}
bft_off() { $CP stop $BFT_SVCS >/dev/null 2>&1; }

use_ledger() {  # switch the machine to one ledger and point the collectors at it
  local L="$1"
  log "== Ledger: $L"
  case "$L" in
    pulsar)   etcd_off; bft_off; pulsar_on ;;
    etcd)     bft_off; pulsar_off ;;
    cometbft) etcd_off; pulsar_off ;;
  esac
  LEDGER_BACKEND="$L" $C up -d --no-deps --force-recreate backend >/dev/null 2>&1
  wait_for "collectors (LEDGER_BACKEND=$L)" 180 backend_ready || exit 1
  $C stop ledger-worker integrity replica >/dev/null 2>&1    # ingestion only, for every ledger
}

fresh_ledger() {  # an empty ledger before every run
  disk_guard
  case "$1" in
    etcd)     etcd_fresh ;;
    cometbft) bft_fresh ;;
    pulsar)   pulsar_fresh ;;
  esac
}

fresh_votes() {  # new tickets and election key; collectors restarted with fresh connections
  be python -m tools.reset_state >/dev/null || { log "reset failed"; exit 1; }
  be python -m tools.election_setup --reuse >/dev/null || { log "key ceremony failed"; exit 1; }
  $C stop ledger-worker integrity replica >/dev/null 2>&1
  $C restart backend >/dev/null
  wait_for "collectors" 180 backend_ready || exit 1
  sleep 5
}

# ── record the set-up ────────────────────────────────────────────────────────
: > "$OUT/run_log.txt"
log "Ledgers: $LEDGERS; repeats $REPEATS; ceiling $VOTES votes; latency ${RATE}/s for ${DURATION}s; storage ${STORAGE_SECONDS}s"
$C up -d --build >/dev/null 2>&1 || { log "stack failed to start"; exit 1; }
wait_for "collectors" 300 backend_ready || exit 1
be python -m tools.election_setup --reuse >/dev/null 2>&1 || be python -m tools.election_setup >/dev/null
{
  echo "date_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "git_commit: $(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
  if [ "$(uname)" = "Darwin" ]; then echo "host: $(sysctl -n machdep.cpu.brand_string), $(( $(sysctl -n hw.memsize) / 1073741824 )) GB"; else echo "host: $(uname -m)"; fi
  echo "docker: $(docker info --format '{{.NCPU}}') CPUs, $(docker info --format '{{.MemTotal}}' | awk '{printf "%.1f GB", $1/1073741824}')"
  echo "pulsar: apachepulsar/pulsar:3.1.0, 4 bookies, E=3 Qw=2 Qa=2"
  echo "etcd: ${ETCD_IMAGE:-gcr.io/etcd-development/etcd:v3.5.17}, 3 members"
  echo "cometbft: ${COMETBFT_IMAGE:-cometbft/cometbft:v0.38.17}, 4 validators, timeout_commit ${COMETBFT_TIMEOUT_COMMIT:-200ms}, persistent_kvstore"
  echo "repeats: $REPEATS; votes: $VOTES; rate: $RATE; duration: $DURATION; storage_seconds: $STORAGE_SECONDS"
  echo "parts: $PARTS; latency_warmup_s: $WARMUP"
} > "$OUT/setup.txt"

# ── experiments ──────────────────────────────────────────────────────────────
for L in $LEDGERS; do
  use_ledger "$L"
  [[ " $PARTS " == *" storage "* ]] && for r in $(seq 1 "$REPEATS"); do
    fresh_ledger "$L"; fresh_votes
    run_step "$L storage, run $r" "storage_${L}_r$r.txt" be python -m tools.bench_baseline_storage --backend "$L" --size k2 --seconds "$STORAGE_SECONDS" --tag "r$r"
  done
  [[ " $PARTS " == *" ceiling "* ]] && for r in $(seq 1 "$REPEATS"); do
    fresh_ledger "$L"; fresh_votes
    run_step "$L ceiling, run $r" "ceiling_${L}_r$r.txt" be python -m tools.bench_load closed --votes "$VOTES" --concurrency 100 --tag "${L}_r$r"
  done
  [[ " $PARTS " == *" latency "* ]] && for r in $(seq 1 "$REPEATS"); do
    fresh_ledger "$L"; fresh_votes
    if [ "$WARMUP" -gt 0 ]; then
      log "  warm-up: ${RATE}/s for ${WARMUP}s (not measured)"
      be python -m tools.bench_load open --rate "$RATE" --duration "$WARMUP" --tag "warmup_${L}_r$r" > "$OUT/warmup_${L}_r$r.txt" 2>&1
    fi
    run_step "$L latency at ${RATE}/s, run $r" "latency_${L}_r$r.txt" be python -m tools.bench_load open --rate "$RATE" --duration "$DURATION" --tag "${L}_r$r"
  done
done

# ── back to the normal configuration ─────────────────────────────────────────
log "Restoring the normal stack (Pulsar ledger, verification services on)"
etcd_off; bft_off
$C start $PULSAR_SVCS >/dev/null 2>&1
LEDGER_BACKEND=pulsar $C up -d --no-deps --force-recreate backend >/dev/null 2>&1
$C start ledger-worker integrity replica >/dev/null 2>&1

be python -m tools.summarise_baseline --dir "$IN_OUT" | tee "$OUT/baseline_summary.md"
if [ -n "$FAILED" ]; then
  log "Finished with failures:$(echo "$FAILED" | tr '|' '\n  ')"
  log "Send the whole $OUT folder."
  exit 1
fi
log "Done. Send the whole $OUT folder (baseline_summary.md has the tables)."
