#!/usr/bin/env bash
# Assignment step 5 (and 8): runs the provided http client ON THE CLIENT VM
# against the GKE LoadBalancer, a few hundred requests, one line per request
# plus a status summary. Then shows what service2 printed on the reporter VM
# for the forbidden-country requests in the run.
#
# Usage: ./run-client.sh [num-requests=300] [seed=528]
# Output also saved to results/client-<UTC time>.txt
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/config.sh"
N="${1:-300}" SEED="${2:-528}"

gcloud auth print-access-token >/dev/null 2>&1 || gcloud auth login
LB_IP="$(lb_ip)"
[[ -n "$LB_IP" ]] || { echo "ERROR: no external IP for service $DEPLOYMENT (run setup.sh)" >&2; exit 1; }
mkdir -p "$HERE/results"
OUT="$HERE/results/client-$(date -u +%Y%m%d-%H%M%S).txt"
START="$(date -u '+%Y-%m-%d %H:%M:%S')"

{
  echo "# client run on $CLIENT_VM  ->  http://$LB_IP:$PORT   n=$N seed=$SEED   started $START UTC"
  echo "\$ http-client -d $LB_IP -p $PORT -b none -w pages -i 11999 -n $N -r $SEED -v"
} | tee "$OUT"

gcloud compute ssh "$CLIENT_VM" --project "$PROJECT_ID" --zone "$ZONE" --command \
  "test -x /usr/local/bin/http-client || { echo 'client not installed yet (startup script still running?)' >&2; exit 1; }
   PYTHONUNBUFFERED=1 /usr/local/bin/http-client -d $LB_IP -p $PORT -b none -w pages -i 11999 -n $N -r $SEED -v" |
  awk '
    /^Requesting/ { file = $2 }
    /^[0-9][0-9][0-9] / {
      n++
      print n ". " file " -> " $0
      fflush()
      count[$0]++
    }
    END {
      print "\nTotal requests: " n
      for (s in count) print "  " count[s] " x " s
    }
  ' | tee -a "$OUT"

echo; echo "# service2 on $REPORTER_VM since $START UTC (forbidden-country requests):" | tee -a "$OUT"
sleep 5
gcloud compute ssh "$REPORTER_VM" --project "$PROJECT_ID" --zone "$ZONE" --command \
  "sudo journalctl -u service2 --since '$START UTC' --no-pager -o short-iso | grep FORBIDDEN" |
  tee -a "$OUT" || true
echo "  ($(grep -c FORBIDDEN "$OUT" || true) forbidden requests reported)" | tee -a "$OUT"
echo "Saved: $OUT"
