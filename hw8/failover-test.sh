#!/usr/bin/env bash
# HW8 failover experiment against the load balancer that setup.sh built.
#
#   t=0         client starts: 1 request/s through the LB (client.py)
#   BASELINE s  both VMs healthy -> ratio of requests per zone
#               `systemctl stop service1` on the victim VM   (event: kill)
#   DOWN s      LB must notice and send everything to the other zone
#               `systemctl start service1` on the victim VM  (event: start)
#   UP s        LB must notice the server is back and use it again
#   then        client stops; analyze.py prints the timings and ratios
#
# The kill/start times are taken ON THE VM (date right after systemctl
# returns), so the ssh delay does not count. A background poller also
# records what the LB itself reports (backend-services get-health) ~every 2s.
# `systemctl stop` (not kill) because the unit has Restart=always.
#
# Output: results/<UTC time>/{client.csv,client.log,events.csv,health.csv,summary.txt}
# Usage:  ./failover-test.sh [victim-zone]     (default: first zone in config.sh)
# Env:    BASELINE (60)  DOWN (60)  UP (60)  SEED (528)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/config.sh"
start_log failover-test "$@"

VICTIM_ZONE="${1:-${ZONES[0]}}"
VICTIM="$(web_vm "$VICTIM_ZONE")"
BASELINE="${BASELINE:-60}"
DOWN="${DOWN:-60}"
UP="${UP:-60}"
SEED="${SEED:-528}"

gcloud auth print-access-token >/dev/null 2>&1 || gcloud auth login
LB_IP="$(lb_ip)"
OUT="$HERE/results/$(date -u +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
echo "event,epoch" > "$OUT/events.csv"
echo "epoch,instance,state" > "$OUT/health.csv"

now_epoch() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }   # macOS date has no %N
# ssh_vm <vm> <zone> <command>: run a command on a VM, echo it to the log
# (stderr, so $(...) only captures the command's own output)
ssh_vm() {
  printf '    [%s] $ gcloud compute ssh %s --zone %s --command "%s"\n' "$(ts)" "$1" "$2" "$3" >&2
  gcloud --project "$PROJECT_ID" --quiet compute ssh "$1" --zone "$2" --command "$3" 2>/dev/null | tr -d '\r'
}
on_vm() { ssh_vm "$VICTIM" "$VICTIM_ZONE" "$1" | tail -1; }

CLIENT_PID="" POLLER_PID="" STOPPED=0
finish() {
  [[ -n "$POLLER_PID" ]] && kill "$POLLER_PID" 2>/dev/null || true
  [[ -n "$CLIENT_PID" ]] && kill "$CLIENT_PID" 2>/dev/null && wait "$CLIENT_PID" 2>/dev/null || true
  if ((STOPPED)); then  # aborted while the victim was down: bring it back
    step "Restarting service1 on $VICTIM after abort"
    on_vm "sudo systemctl start service1" || true
  fi
  echo; echo "# finished  $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
}
trap finish EXIT

step "Victim: $VICTIM ($VICTIM_ZONE)   LB: $LB_IP:$PORT   output: $OUT"

# the kill/start go over ssh, so make sure it works before starting anything
# (a passphrase-protected key fails here unless it is loaded in ssh-agent:
#  ssh-add --apple-use-keychain ~/.ssh/google_compute_engine)
step "Checking ssh to $VICTIM"
state="$(on_vm 'systemctl is-active service1')"
if [[ "$state" != active ]]; then
  echo "ERROR: ssh to $VICTIM failed or service1 is not active (got: '${state}')." >&2
  echo "       Try: gcloud compute ssh $VICTIM --zone $VICTIM_ZONE --command 'systemctl is-active service1'" >&2
  exit 1
fi
echo "    ssh ok, service1 is $state"
step "Current backend health"
gc compute backend-services get-health "$BACKEND_SERVICE" --region "$REGION" \
  --flatten status.healthStatus \
  --format 'table(status.healthStatus.instance.basename():label=INSTANCE,status.healthStatus.healthState:label=STATE)'

# what the LB reports, every ~2s, for the whole run
(
  while :; do
    rows="$(gc compute backend-services get-health "$BACKEND_SERVICE" --region "$REGION" \
      --flatten status.healthStatus \
      --format 'csv[no-heading](status.healthStatus.instance.basename(),status.healthStatus.healthState)' \
      2>/dev/null || true)"
    now="$(now_epoch)"   # stamped when the answer arrives
    [[ -n "$rows" ]] && sed "s/^/$now,/" <<<"$rows" >> "$OUT/health.csv"
    sleep 1
  done
) &
POLLER_PID=$!

step "Client started: 1 request/s through the LB (baseline ${BASELINE}s, both VMs up)"
echo "    \$ python3 -u client.py --host $LB_IP --port $PORT --seed $SEED --csv $OUT/client.csv"
echo "client_start,$(now_epoch)" >> "$OUT/events.csv"
python3 -u "$HERE/client.py" --host "$LB_IP" --port "$PORT" --seed "$SEED" \
  --csv "$OUT/client.csv" > >(tee "$OUT/client.log") 2>&1 &
CLIENT_PID=$!
sleep "$BASELINE"

step "KILL: stopping service1 on $VICTIM ($VICTIM_ZONE)"
STOPPED=1
t_kill="$(on_vm 'sudo systemctl stop service1; date +%s.%N | cut -c1-14')"
[[ "$t_kill" =~ ^[0-9]+\.[0-9]+$ ]] || { echo "ERROR: stop over ssh failed (got '$t_kill')" >&2; exit 1; }
echo "kill,$t_kill" >> "$OUT/events.csv"
step "service1 stopped on the VM at $(date -u -r "${t_kill%.*}" '+%H:%M:%S UTC') (VM clock); watching the client for ${DOWN}s"
sleep "$DOWN"

step "RESTART: starting service1 on $VICTIM ($VICTIM_ZONE)"
t_start="$(on_vm 'sudo systemctl start service1 >/dev/null; date +%s.%N | cut -c1-14')"
[[ "$t_start" =~ ^[0-9]+\.[0-9]+$ ]] || { echo "ERROR: start over ssh failed (got '$t_start')" >&2; exit 1; }
STOPPED=0
echo "start,$t_start" >> "$OUT/events.csv"
step "systemctl start returned on the VM at $(date -u -r "${t_start%.*}" '+%H:%M:%S UTC') (VM clock); watching the client for ${UP}s"
sleep "$UP"

step "Stopping the client"
echo "client_end,$(now_epoch)" >> "$OUT/events.csv"
kill "$CLIENT_PID" 2>/dev/null; wait "$CLIENT_PID" 2>/dev/null || true
CLIENT_PID=""
sleep 1   # let the client print its per-zone summary
kill "$POLLER_PID" 2>/dev/null || true
POLLER_PID=""

# from here on only evidence + analysis; a failed lookup must not abort
set +e

# when the restarted server actually began listening (python + libraries
# take a few seconds to load on an e2-micro)
t_listen="$(on_vm "sudo journalctl -u service1 -o short-unix --since @${t_start%.*} | grep -m1 'Serving gs://' | cut -d' ' -f1")"
[[ -n "$t_listen" ]] && echo "listening,$t_listen" >> "$OUT/events.csv"

step "Evidence from the VMs"
t0="$(awk -F, '$1=="client_start"{print int($2)}' "$OUT/events.csv")"
t1="$(awk -F, '$1=="client_end"{print int($2)+1}' "$OUT/events.csv")"
{
  echo "--- systemd on $VICTIM: stop / start of service1 during the run"
  ssh_vm "$VICTIM" "$VICTIM_ZONE" \
    "sudo journalctl -u service1 -o short-iso-precise --since @$t0 --until @$t1 --no-pager | grep -E 'Stopping|Stopped|Started|Serving gs://'"
  echo "--- requests each server logged during the run (server-side ratio)"
  for zone in "${ZONES[@]}"; do
    vm="$(web_vm "$zone")"
    n="$(ssh_vm "$vm" "$zone" "sudo journalctl -u service1 --since @$t0 --until @$t1 --no-pager | grep -c '\"GET /pages/'" | tail -1)"
    echo "    $vm ($zone): ${n:-?} requests"
  done
} 2>&1 | tee "$OUT/vm-evidence.txt"

step "Analysis"
python3 "$HERE/analyze.py" "$OUT" --victim-zone "$VICTIM_ZONE" | tee "$OUT/summary.txt"
cp "$LOG_FILE" "$OUT/run.log" 2>/dev/null || true
echo
echo "Files: $OUT/{client.csv,client.log,events.csv,health.csv,vm-evidence.txt,summary.txt}"
echo "Log:   $LOG_FILE"
