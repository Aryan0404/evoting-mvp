#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
#  Multi-host run of the paper's experiments on four Linux machines, plus an
#  optional fifth collector machine for the scale-out step
#  (see docker-compose.multihost.yml for which services run where).
#
#  Run on vm4, from the repository root, inside tmux so it survives a dropped
#  SSH session:
#    ./run_multihost.sh check     # SSH, Docker, same commit and disk on all four
#    ./run_multihost.sh setup     # build and start every service on its machine
#    ./run_multihost.sh           # all steps below, then the summary
#    ./run_multihost.sh all       # setup, then all steps (for an unattended run)
#    ./run_multihost.sh fault     # selected steps only
#    ./run_multihost.sh status    # last log lines, and whether every service is up
#
#  Unattended: before each step every service is checked and restarted if
#  needed; a failed or hung step (STEP_TIMEOUT) is retried once; progress goes
#  to the ntfy phone app if NTFY_TOPIC is set; when done, all VMs power off
#  (AUTO_STOP=1, the default; results stay on vm4's disk).
#
#  Steps: smoke stress load latency scaleout integrity fault partition summary
#  Scale-out uses vm3 plus every extra collector machine set in multihost.env
#  (VM5_IP, VM6_IP, VM7_IP): 1, 2, ... N machines, 20,000 votes per machine.
#  REPEATS (default 5) runs of each ceiling, latency and scale-out measurement.
#  CPU use of every machine is recorded during the capacity, ceiling and
#  scale-out runs (cpu_summary.txt).
#  Results: backend/paper/results/multihost/  (summary: multihost_summary.txt)
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail
cd "$(dirname "$0")" || exit 1
[ -f multihost.env ] || { echo "Create multihost.env from multihost.env.example first."; exit 1; }
# shellcheck disable=SC1091
source multihost.env
: "${VM1_IP:?}" "${VM2_IP:?}" "${VM3_IP:?}" "${VM4_IP:?}" "${SSH_USER:?}"
VM5_IP="${VM5_IP:-}"                            # optional extra collector machines (scale-out step)
VM6_IP="${VM6_IP:-}"
VM7_IP="${VM7_IP:-}"
HOSTS="vm1 vm2 vm3 vm4"; REMOTE="vm1 vm2 vm3"
EXTRA=""                                        # extra collector machines, in order
for h in vm5 vm6 vm7; do
  eval "ip=\${$(echo "$h" | tr a-z A-Z)_IP}"
  [ -n "$ip" ] && { EXTRA="$EXTRA $h"; HOSTS="$HOSTS $h"; REMOTE="$REMOTE $h"; }
done
EXTRA="${EXTRA# }"
NCOLL=$(( 1 + $(echo $EXTRA | wc -w) ))          # collector machines: vm3 plus the extras
REPEATS="${REPEATS:-5}"
STEP_TIMEOUT="${STEP_TIMEOUT:-3600}"            # seconds before a hung measurement is stopped
NTFY_TOPIC="${NTFY_TOPIC:-}"                    # optional: push messages to the ntfy phone app
REPO_DIR="${REPO_DIR:-evoting-mvp}"            # path of the clone on vm1-vm3, relative to the SSH user's home
TAMPER_TRIALS="${TAMPER_TRIALS:-15}"            # per tampering size: 4 sizes x 15 = 60 trials
F="--env-file .env --env-file multihost.env -f docker-compose.yml -f docker-compose.cluster.yml -f docker-compose.multihost.yml"
OUT="backend/paper/results/multihost"
ALL="smoke stress load latency scaleout integrity fault partition summary"
STEPS="${*:-$ALL}"
mkdir -p "$OUT"
FAILED=""
exec </dev/null   # never read the terminal (docker compose exec hung on it inside tmux)

now() { python3 -c 'import time; print(f"{time.time():.3f}")'; }
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$OUT/run_log.txt"; }
has() { case " $STEPS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
quiet() { grep --line-buffered -v -E '^[0-9-]+ [0-9:.]+ (INFO|WARN) |ClientConnection|ConnectionPool|HandlerBase|ProducerImpl|ConsumerImpl|BinaryProtoLookup|ClientImpl'; }

ip_of() { case "$1" in vm1) echo "$VM1_IP" ;; vm2) echo "$VM2_IP" ;; vm3) echo "$VM3_IP" ;; vm4) echo "$VM4_IP" ;; vm5) echo "$VM5_IP" ;; vm6) echo "$VM6_IP" ;; vm7) echo "$VM7_IP" ;; esac; }
on() {   # on <vm> <shell command>   (runs in the repository directory of that machine)
  local h="$1"; shift
  if [ "$h" = vm4 ]; then bash -c "$*"
  else ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$SSH_USER@$(ip_of "$h")" "cd $REPO_DIR && $*"
  fi
}
dc() { local h="$1"; shift; on "$h" "docker compose $F $*"; }     # dc <vm> <compose args>
pa() { on vm1 "timeout -k 10 120 docker exec evoting_pulsar bin/pulsar-admin $*"; }   # Pulsar admin, time-limited
be() { docker exec evoting_loadgen "$@"; }                      # benchmark tools, on vm4
be_lb() { docker exec -e LOADTEST_URL=http://lb:8080 evoting_loadgen "$@"; }   # through the load balancer

run_step() {  # run_step <name> <output file> <command...>; returns the command's exit code
  local name="$1" file="$2"; shift 2
  local cmd=("$@")
  # shellcheck disable=SC2206
  case "$1" in
    be)    cmd=(docker exec evoting_loadgen "${@:2}") ;;
    be_lb) cmd=(docker exec -e LOADTEST_URL=http://lb:8080 evoting_loadgen "${@:2}") ;;
  esac
  log "→ $name"
  timeout -k 30 "$STEP_TIMEOUT" "${cmd[@]}" 2>&1 | quiet | tee "$OUT/$file"
  local rc=${PIPESTATUS[0]}
  if [ "$rc" -eq 124 ]; then log "!! $name timed out after $STEP_TIMEOUT s"
  elif [ "$rc" -ne 0 ]; then log "!! $name failed (exit $rc)"; fi
  return "$rc"
}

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

broker_ok()  { curl -sf -m 10 "http://$VM1_IP:8080/admin/v2/brokers/health"; }
backend_ok() { curl -sf -m 10 "http://$VM3_IP:8000/docs"; }
collector_ok() { curl -sf -m 10 "http://$(ip_of "$1"):8000/docs"; }
backend2_ok() { local h; for h in $EXTRA; do collector_ok "$h" || return 1; done; }   # every extra collector machine
bookies_up() { [ "$(curl -sf -m 10 "http://$VM1_IP:8080/admin/v2/bookies/all" | grep -o '"bookie[1-4]:318[1-4]"' | sort -u | wc -l)" -eq "$1" ]; }
host_of()    { case "$1" in evoting_bookie1|evoting_bookie2) echo vm1 ;; evoting_bookie3|evoting_bookie4) echo vm2 ;; *) echo vm4 ;; esac; }
port_of()    { echo "318${1#evoting_bookie}"; }

# ── check ────────────────────────────────────────────────────────────────────
check() {
  local ok=1 h head; head=$(git rev-parse HEAD)
  for h in $HOSTS; do
    if ! info=$(on "$h" "git rev-parse HEAD && docker compose version --short && nproc && free -g | awk '/Mem:/{print \$2}' && df -BG --output=avail . | tail -1"); then
      echo "$h ($(ip_of "$h")): cannot run commands (SSH key, or repository missing at ~/$REPO_DIR)"; ok=0; continue
    fi
    set -- $info
    echo "$h ($(ip_of "$h")): commit ${1:0:7}, compose $2, $3 CPUs, $4 GB RAM, $5 free disk"
    [ "$1" = "$head" ] || { echo "   !! different commit from vm4 (${head:0:7}): run 'git pull' there"; ok=0; }
  done
  [ "$ok" = 1 ] && echo "All $(echo $HOSTS | wc -w) machines are ready." || { echo "Fix the lines marked above, then run check again."; exit 1; }
}

# ── setup ────────────────────────────────────────────────────────────────────
setup() {
  check
  if [ ! -f .env ]; then
    cp .env.example .env
    sed -i -e "s/^POSTGRES_PASSWORD=.*/POSTGRES_PASSWORD=$(openssl rand -hex 16)/" \
           -e "s/^SECRET_KEY=.*/SECRET_KEY=$(openssl rand -hex 32)/" .env
    log "created .env with fresh random secrets"
  fi
  for h in $REMOTE; do scp -q .env multihost.env "$SSH_USER@$(ip_of "$h"):$REPO_DIR/" || { log "copying .env to $h failed"; exit 1; }; done

  log "stopping anything left from an earlier run"
  for h in $HOSTS; do dc "$h" down -v --remove-orphans >/dev/null 2>&1 || true; done

  log "vm1: ZooKeeper and cluster metadata"
  dc vm1 up -d --no-deps zookeeper || exit 1
  wait_for "ZooKeeper" 120 on vm1 "docker exec evoting_zookeeper bin/pulsar-zookeeper-ruok.sh" || exit 1
  dc vm1 up -d --no-deps pulsar-init || exit 1
  wait_for "cluster metadata" 120 on vm1 "[ \"\$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' evoting_pulsar_init)\" = 'exited 0' ]" || exit 1

  log "storage nodes: bookie1-2 on vm1, bookie3-4 on vm2; broker on vm1"
  dc vm1 up -d --no-deps bookie1 bookie2 || exit 1
  dc vm2 up -d --no-deps bookie3 bookie4 || exit 1
  dc vm1 up -d --no-deps pulsar || exit 1
  wait_for "broker" 300 broker_ok || exit 1
  wait_for "all 4 storage nodes" 180 bookies_up 4 || exit 1
  pa namespaces set-persistence public/default \
    --bookkeeper-ensemble 3 --bookkeeper-write-quorum 2 --bookkeeper-ack-quorum 2 --ml-mark-delete-max-rate 0
  pa namespaces set-retention public/default --size -1 --time -1

  log "vm3: databases, bulletin board, collectors, ledger writer, primary verifier"
  dc vm3 up -d --build --no-deps postgres redis bulletin || exit 1
  wait_for "databases on vm3" 120 on vm3 "[ \"\$(docker inspect -f '{{.State.Health.Status}}' evoting_postgres evoting_redis evoting_bulletin | sort -u)\" = healthy ]" || exit 1
  dc vm3 up -d --build --no-deps backend ledger-worker integrity || exit 1
  wait_for "collectors on vm3" 300 backend_ok || exit 1

  for h in $EXTRA; do
    log "$h: extra collector machine"
    dc "$h" up -d --build --no-deps backend || exit 1
    wait_for "collectors on $h" 300 collector_ok "$h" || exit 1
  done

  log "vm4: forensic replica and load generator"
  docker compose $F up -d --build --no-deps replica loadgen || exit 1
  [ -n "$EXTRA" ] && lb_config 1

  {
    echo "Machines (private IPs; services as in docker-compose.multihost.yml):"
    for h in $HOSTS; do
      echo "  $h $(ip_of "$h"): $(on "$h" "echo \$(nproc) vCPU, \$(free -g | awk '/Mem:/{print \$2}') GB RAM, \$(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs), \$(uname -r), docker \$(docker version --format '{{.Server.Version}}')")"
    done
    echo; echo "Round-trip times (ping, 20 packets):"
    PAIRS="vm3 vm1|vm1 vm2|vm4 vm1|vm4 vm3"; for h in $EXTRA; do PAIRS="$PAIRS|$h vm1|vm4 $h"; done
    IFS='|' read -ra PL <<< "$PAIRS"
    for pair in "${PL[@]}"; do
      set -- $pair
      echo "  $1 -> $2: $(on "$1" "ping -q -c 20 -i 0.2 $(ip_of "$2") | tail -1")"
    done
    echo; echo "Storage nodes:"; pa bookies list-bookies
    echo; echo "Persistence:"; pa namespaces get-persistence public/default
  } > "$OUT/setup.txt" 2>&1
  cat "$OUT/setup.txt"
  log "setup complete"
}

# ── identical clean start for an experiment ─────────────────────────────────
reset_state() {
  # plain docker commands by container name: compose would also try to start
  # dependencies that live on other machines
  on vm3 "docker restart evoting_backend" >/dev/null
  for h in $EXTRA; do on "$h" "docker restart evoting_backend" >/dev/null; done
  wait_for "collectors (drained)" 180 backend_ok || return 1
  wait_for "extra collector machines (drained)" 180 backend2_ok || return 1
  on vm3 "docker stop evoting_ledger_worker evoting_integrity" >/dev/null 2>&1
  docker stop evoting_replica >/dev/null 2>&1
  for sub in ledger-worker forensic-replica; do
    pa topics skip-all persistent://public/default/ballots -s "$sub" >/dev/null 2>&1 || true
  done
  pa topics skip-all persistent://public/default/diode-primary -s forensic-replica-diode >/dev/null 2>&1 || true
  timeout -k 30 300 docker exec evoting_loadgen python -m tools.reset_state || { log "reset failed"; return 1; }
  timeout -k 30 300 docker exec evoting_loadgen python -m tools.election_setup --reuse || { log "key ceremony failed"; return 1; }
  on vm3 "docker start evoting_ledger_worker evoting_integrity" >/dev/null
  docker start evoting_replica >/dev/null
  on vm3 "docker restart evoting_backend" >/dev/null
  for h in $EXTRA; do on "$h" "docker restart evoting_backend" >/dev/null; done
  wait_for "collectors" 180 backend_ok || return 1
  wait_for "extra collector machines" 180 backend2_ok || return 1
  sleep 8
}

lb_config() {  # lb_config <N>: the first N collector machines (vm3, then the extras) behind the load balancer on vm4
  local servers="    server $VM3_IP:8000 max_fails=0;" h i=1
  for h in $EXTRA; do
    [ "$i" -lt "$1" ] || break
    servers="$servers
    server $(ip_of "$h"):8000 max_fails=0;"; i=$((i + 1))
  done
  cat > multihost_lb.conf <<LBCONF
worker_processes auto;
events { worker_connections 8192; }
http {
  access_log off;
  upstream collectors {
$servers
    keepalive 256;
  }
  server {
    listen 8080;
    location / {
      proxy_pass http://collectors;
      proxy_http_version 1.1;
      proxy_set_header Connection "";
      proxy_read_timeout 120s;
      proxy_next_upstream off;
    }
  }
}
LBCONF
  if [ "$(docker inspect -f '{{.State.Running}}' evoting_lb 2>/dev/null)" = true ]; then
    docker exec evoting_lb nginx -s reload >/dev/null
  else
    docker compose $F up -d --no-deps lb >/dev/null
  fi
  sleep 2
}

# CPU use of every machine during a run (vmstat every 2 s), so the results can
# say which machine was the bottleneck.
cpu_start() {  # cpu_start <tag>
  local h
  for h in $HOSTS; do
    on "$h" "pkill -x vmstat; nohup vmstat -n 2 >/tmp/vmstat_${1}_$h.txt 2>&1 </dev/null &" >/dev/null 2>&1
  done
}
cpu_stop() {   # cpu_stop <tag>: collect the samples and add one line per machine to cpu_summary.txt
  local h
  mkdir -p "$OUT/cpu"
  [ -f "$OUT/cpu_summary.txt" ] && sed -i "/^$1 /d" "$OUT/cpu_summary.txt"   # a rerun replaces its old lines
  for h in $HOSTS; do
    on "$h" "pkill -x vmstat; cat /tmp/vmstat_${1}_$h.txt" > "$OUT/cpu/${1}_$h.txt" 2>/dev/null
    awk -v tag="$1" -v host="$h" '$1 ~ /^[0-9]+$/ { n++; if (n > 2) { b = $13 + $14; s += b; k++; if (b > m) m = b } }
      END { if (k) printf "%-14s %-4s mean %5.1f%%  max %5.1f%%  (user+system CPU, %d samples)\n", tag, host, s / k, m, k }' \
      "$OUT/cpu/${1}_$h.txt" >> "$OUT/cpu_summary.txt"
  done
}

second_victim() {  # a live member of the current ledger's ensemble, other than $1
  local dead="$1" lid
  lid=$(pa topics stats-internal persistent://public/default/ballots 2>/dev/null \
        | grep -o '"ledgerId" : [0-9]*' | grep -o '[0-9]*$' | tail -1)
  on vm2 "docker exec evoting_bookie3 bin/bookkeeper shell ledgermetadata -ledgerid $lid" 2>/dev/null | grep -o 'ensembles={[^}]*}' | \
    python3 -c '
import re, sys
groups = re.findall(r"\[([^\]]*)\]", sys.stdin.read())
members = [m.strip().split(":")[0] for m in groups[-1].split(",")] if groups else []
dead = sys.argv[1].replace("evoting_", "")
alive = [m for m in members if m != dead]
print("evoting_" + (alive[0] if alive else "bookie3"))' "$dead"
}

# ── unattended operation: notifications, health checks, retries ─────────────
notify() {   # a push message to the phone (ntfy app, topic NTFY_TOPIC); never fails the run
  log "$*"
  [ -n "${NTFY_TOPIC:-}" ] && curl -s -m 10 -H "Title: e-voting multi-host run" -d "$*" "https://ntfy.sh/$NTFY_TOPIC" >/dev/null 2>&1
  return 0
}

expected() {  # containers that must be running on a machine between steps
  case "$1" in
    vm1) echo "evoting_zookeeper evoting_bookie1 evoting_bookie2 evoting_pulsar" ;;
    vm2) echo "evoting_bookie3 evoting_bookie4" ;;
    vm3) echo "evoting_postgres evoting_redis evoting_bulletin evoting_backend evoting_ledger_worker evoting_integrity" ;;
    vm4) if [ -n "$EXTRA" ]; then echo "evoting_replica evoting_loadgen evoting_lb"; else echo "evoting_replica evoting_loadgen"; fi ;;
    vm5|vm6|vm7) echo "evoting_backend" ;;
  esac
}

ensure_healthy() {  # bring every service back to a clean running state before a step
  local h c bad=0 free
  on vm3 "sudo -n iptables -D DOCKER-USER -d $VM1_IP -j DROP" >/dev/null 2>&1   # a partition left in place
  docker unpause evoting_replica >/dev/null 2>&1                                  # a pause left in place
  for h in $HOSTS; do
    for c in $(expected "$h"); do
      if [ "$(on "$h" "docker inspect -f '{{.State.Running}} {{.State.Paused}}' $c" 2>/dev/null)" != "true false" ]; then
        notify "health: $c on $h was not running; restarting it"
        on "$h" "docker unpause $c; docker start $c" >/dev/null 2>&1; bad=1
      fi
    done
    free=$(on "$h" "df -BG --output=avail / | tail -1 | tr -dc 0-9" 2>/dev/null)
    if [ -n "$free" ] && [ "$free" -lt 5 ]; then notify "health: only ${free} GB disk left on $h"; fi
  done
  wait_for "broker" 300 broker_ok || { notify "health: broker not answering"; return 1; }
  wait_for "all 4 storage nodes" 180 bookies_up 4 || { notify "health: not all 4 storage nodes registered"; return 1; }
  wait_for "collectors" 180 backend_ok || { notify "health: collectors on vm3 not answering"; return 1; }
  wait_for "extra collector machines" 180 backend2_ok || { notify "health: an extra collector machine is not answering"; return 1; }
  [ "$bad" = 1 ] && sleep 10
  return 0
}

attempt() {  # attempt <label> <function> [args]: run a step; on failure recover and retry it once
  local label="$1"; shift
  if "$@"; then return 0; fi
  notify "!! $label failed; recovering and retrying once"
  docker restart evoting_loadgen >/dev/null 2>&1      # stops any benchmark still running after a time-out
  ensure_healthy
  if "$@"; then notify "$label succeeded on the retry"; return 0; fi
  notify "!! $label failed twice; moving on to the next step"
  FAILED="$FAILED $label"
  return 1
}

prepare() { ensure_healthy && reset_state; }

# ── one function per measurement (non-zero return = failed) ──────────────────
step_smoke() {
  prepare || return 1
  run_step "smoke test" smoke.txt be python -m tools.smoke_test
}

step_stress() {
  local rc=0
  ensure_healthy || return 1
  cpu_start "stress_sizes"
  run_step "ledger capacity by record size (20 s each)" ledger_stress.txt be python -m tools.bench_ledger_stress --sizes tiny k2 k5 --seconds 20 || rc=1
  cpu_stop "stress_sizes"
  cpu_start "stress_60s"
  run_step "ledger capacity, sustained 60 s" ledger_stress_sustained.txt be python -m tools.bench_ledger_stress --sizes k2 --seconds 60 --tag sustained || rc=1
  cpu_stop "stress_60s"
  return $rc
}

step_ceiling() {  # step_ceiling <run>
  local rc=0
  prepare || return 1
  cpu_start "ceiling_r$1"
  run_step "throughput ceiling, run $1" "load_closed_r$1.txt" be python -m tools.bench_load closed --votes 20000 --concurrency 100 --tag "r$1" || rc=1
  cpu_stop "ceiling_r$1"
  return $rc
}

step_latency() {  # step_latency <run>
  prepare || return 1
  run_step "latency at 100 votes/s, run $1" "load_open_r$1.txt" be python -m tools.bench_load open --rate 100 --duration 60 --tag "r$1"
}

step_scale() {  # step_scale <machines> <run>: same closed-loop ceiling through the load balancer
  local rc=0
  prepare || return 1
  lb_config "$1"
  cpu_start "scale_m${1}_r$2"
  run_step "scale-out: $1 collector machine(s), run $2" "scaleout_m${1}_r$2.txt" \
    be_lb python -m tools.bench_load closed --votes $((20000 * $1)) --concurrency $((100 * $1)) --tag "m${1}_r$2" || rc=1
  cpu_stop "scale_m${1}_r$2"
  return $rc
}

step_integrity() {
  prepare || return 1
  run_step "fill ledger (25,000 votes)" integrity_fill.txt be python -m tools.bench_integrity fill --votes 25000 --rate 150 || return 1
  run_step "live tamper detection ($TAMPER_TRIALS trials per size)" integrity_tamper.txt \
    be python -m tools.bench_integrity tamper --sizes 1 10 100 1000 --trials "$TAMPER_TRIALS" || return 1
  rm -f "$OUT/integrity_events.txt"
  log "→ liveness: pausing the replica for 30 s"
  timeout -k 30 300 docker exec evoting_loadgen python -m tools.bench_integrity monitor --seconds 110 > "$OUT/integrity_monitor.txt" 2>&1 &
  local MON=$!
  sleep 25; echo "$(now) pause_replica" >> "$OUT/integrity_events.txt"; docker pause evoting_replica >/dev/null
  sleep 30; echo "$(now) resume_replica" >> "$OUT/integrity_events.txt"; docker unpause evoting_replica >/dev/null
  wait "$MON"
  run_step "liveness verdicts" integrity_liveness.txt be python -m tools.bench_integrity analyse-liveness
}

step_fault() {
  local rc=0
  prepare || return 1
  rm -f "$OUT"/ft_*
  ev() { echo "$(now) $*" >> "$OUT/ft_events.txt"; log "   >>> $*"; }
  log "→ fault tolerance: 100 votes/s for 150 s with faults on schedule"
  timeout -k 30 600 docker exec evoting_loadgen python -m tools.bench_fault_tolerance --run --rate 100 --duration 150 \
    --out-dir /app/paper/results/multihost > "$OUT/ft_run.txt" 2>&1 &
  local RUN=$!
  sleep 3;  ev run_started
  sleep 30; ev "kill_bookie evoting_bookie2 (SIGKILL on vm1; stays down)"; on vm1 "docker kill evoting_bookie2" >/dev/null
  sleep 30; ev "kill_replica (SIGKILL on vm4)"; docker kill evoting_replica >/dev/null
  sleep 15; ev restart_replica; docker start evoting_replica >/dev/null
  sleep 20; local Q; Q="$(second_victim evoting_bookie2)"; local QH; QH="$(host_of "$Q")"
  ev "kill_quorum $Q (SIGKILL on $QH; storage now below the ensemble size)"; on "$QH" "docker kill $Q" >/dev/null
  sleep 15; ev "restore_quorum $Q"; on "$QH" "docker start $Q" >/dev/null
  local QB T0 BACK=0; QB="${Q#evoting_}:$(port_of "$Q")"; T0=$(date +%s)
  while [ $(( $(date +%s) - T0 )) -lt 120 ]; do
    if curl -sf -m 10 "http://$VM1_IP:8080/admin/v2/bookies/all" | grep -q "\"$QB\""; then BACK=1; break; fi
    [ "$(on "$QH" "docker inspect -f '{{.State.Running}}' $Q" 2>/dev/null)" = "true" ] || on "$QH" "docker start $Q" >/dev/null
    sleep 1
  done
  if [ "$BACK" = 1 ]; then ev "quorum_registered $Q"; else ev "quorum_not_registered $Q (120 s)"; fi
  wait "$RUN" || rc=1; quiet < "$OUT/ft_run.txt"
  run_step "verify every vote (bookie2 still down)" ft_summary.txt \
    be python -m tools.bench_fault_tolerance --verify --rate 100 --out-dir /app/paper/results/multihost || rc=1
  on vm1 "docker start evoting_bookie2" >/dev/null && ev "restart_bookie evoting_bookie2"
  wait_for "all 4 storage nodes" 120 bookies_up 4
  return $rc
}

step_partition() {  # vm3 (collectors, primary verifier) loses its path to vm1 for 30 s
  local rc=0 P="$OUT/partition"
  on vm3 "sudo -n true" || { log "!! vm3 needs passwordless sudo for the partition step"; return 1; }
  prepare || return 1
  rm -rf "$P"; mkdir -p "$P"
  pev() { echo "$(now) $*" >> "$P/ft_events.txt"; log "   >>> $*"; }
  unblock() { on vm3 "sudo -n iptables -D DOCKER-USER -d $VM1_IP -j DROP" >/dev/null 2>&1; }
  log "→ partition: 100 votes/s for 120 s; vm3 cut off from vm1 for 30 s"
  timeout -k 30 600 docker exec evoting_loadgen python -m tools.bench_fault_tolerance --run --rate 100 --duration 120 \
    --out-dir /app/paper/results/multihost/partition > "$P/ft_run.txt" 2>&1 &
  local RUN=$!
  trap unblock EXIT
  sleep 3;  pev run_started
  sleep 40; pev "partition_start (vm3 -> vm1 dropped)"; on vm3 "sudo -n iptables -I DOCKER-USER 1 -d $VM1_IP -j DROP"
  sleep 30; unblock; pev "partition_end"
  trap - EXIT
  wait "$RUN" || rc=1; quiet < "$P/ft_run.txt"
  run_step "verify every vote after the partition" partition/ft_summary.txt \
    be python -m tools.bench_fault_tolerance --verify --rate 100 --out-dir /app/paper/results/multihost/partition || rc=1
  return $rc
}

write_summary() {
  {
    echo "Multi-host run, $(date)"; echo "Failed steps:${FAILED:- none}"; echo
    cat "$OUT/setup.txt" 2>/dev/null; echo
    for f in ledger_stress.txt ledger_stress_sustained.txt "load_closed_r*.txt" "load_open_r*.txt" "scaleout_m*_r*.txt" \
             integrity_fill.txt integrity_tamper.txt integrity_liveness.txt ft_summary.txt partition/ft_summary.txt \
             cpu_summary.txt; do
      for g in "$OUT"/$f; do
        [ -f "$g" ] && { echo "=== ${g#"$OUT"/}"; quiet < "$g" | grep -v -E '^\s*$' | tail -60; echo; }
      done
    done
    echo "=== run_log.txt"; tail -150 "$OUT/run_log.txt"
  } > "$OUT/multihost_summary.txt"
  log "summary written to $OUT/multihost_summary.txt"
}

# ── experiments ──────────────────────────────────────────────────────────────
main() {
  local r N T_START; T_START=$(date +%s)
  notify "run started: $STEPS (REPEATS=$REPEATS)"

  if has smoke; then
    attempt "smoke" step_smoke || { notify "!! smoke test failed twice: stopping. Send $OUT/smoke.txt."; write_summary; exit 1; }
  fi
  has stress && { attempt "stress" step_stress; notify "ledger capacity done"; }
  if has load; then
    for r in $(seq "$REPEATS"); do attempt "ceiling_r$r" step_ceiling "$r"; done
    notify "throughput ceiling done ($REPEATS runs)"
  fi
  if has latency; then
    for r in $(seq "$REPEATS"); do attempt "latency_r$r" step_latency "$r"; done
    notify "latency done ($REPEATS runs)"
  fi
  if has scaleout; then
    if [ -z "$EXTRA" ]; then
      notify "!! scale-out step needs VM5_IP (and optionally VM6_IP, VM7_IP) in multihost.env; skipped"; FAILED="$FAILED scaleout(no-extra-machines)"
    else
      for N in $(seq "$NCOLL"); do
        for r in $(seq "$REPEATS"); do attempt "scale_m${N}_r$r" step_scale "$N" "$r"; done
        notify "scale-out with $N collector machine(s) done"
      done
      notify "scale-out done"
    fi
  fi
  has integrity && { attempt "integrity" step_integrity; notify "tamper detection and liveness done"; }
  has fault && { attempt "fault" step_fault; notify "fault test done"; }
  has partition && { attempt "partition" step_partition; notify "partition test done"; }
  ensure_healthy >/dev/null 2>&1

  has summary && write_summary
  notify "FINISHED in $(( ($(date +%s) - T_START) / 60 )) min; failed steps:${FAILED:- none}"

  if [ "${AUTO_STOP:-1}" = 1 ] && has summary; then
    notify "stopping all VMs in 2 minutes (results stay on vm4's disk). To download: gcloud compute instances start vm4 --zone=YOUR_ZONE"
    sleep 120
    for h in $REMOTE; do on "$h" "sudo -n poweroff" >/dev/null 2>&1; done
    sudo -n poweroff
  fi
}

status() {  # what the run is doing, and whether every service is up
  echo "── last lines of the run log"; tail -15 "$OUT/run_log.txt" 2>/dev/null || echo "(no run yet)"
  echo; echo "── services"
  local h c st
  for h in $HOSTS; do
    for c in $(expected "$h"); do
      st=$(on "$h" "docker inspect -f '{{.State.Status}}' $c" 2>/dev/null || echo "unreachable")
      printf "  %-4s %-24s %s\n" "$h" "$c" "${st:-missing}"
    done
    printf "  %-4s %-24s %s GB free\n" "$h" "disk" "$(on "$h" "df -BG --output=avail / | tail -1 | tr -dc 0-9" 2>/dev/null)"
  done
  echo; echo "── tmux session"; tmux ls 2>/dev/null || echo "  (no tmux session on this machine)"
}

case "${1:-}" in
  check)  check ;;
  setup)  setup ;;
  status) status ;;
  all)    STEPS="$ALL"
          if ( setup ); then main; else notify "!! setup failed; nothing was measured. See $OUT/run_log.txt"; exit 1; fi ;;
  *)      main ;;
esac
