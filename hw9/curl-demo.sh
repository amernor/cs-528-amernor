#!/usr/bin/env bash
# Assignment steps 3, 4, 6 (and 8): curl against the GKE LoadBalancer for each
# status case, printing every command before it runs:
#   200 file found, 404 missing file, 501 for each of PUT DELETE HEAD CONNECT
#   OPTIONS TRACE PATCH, 400 for a banned country (goes to service2)
# then the matching entries the server wrote to Cloud Logging.
#
# Usage: ./curl-demo.sh [existing-file=pages/1.html]
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/config.sh"
FILE="${1:-pages/1.html}"

LB_IP="$(lb_ip)"
[[ -n "$LB_IP" ]] || { echo "ERROR: no external IP for service $DEPLOYMENT (run setup.sh)" >&2; exit 1; }
URL="http://$LB_IP:$PORT"
START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# run <title> <curl args...>: print the command, run it, show status line,
# our headers and the start of the body
run() {
  local title="$1"; shift
  echo; echo "=== $title"
  local a shown=()
  for a in "$@"; do  # show the command copy-pasteable: quote args with spaces/quotes
    [[ "$a" =~ [[:space:]\"{] ]] && shown+=("'$a'") || shown+=("$a")
  done
  echo "\$ curl -i ${shown[*]}"
  curl -s -i --max-time 10 "$@" | tr -d '\r' |
    awk 'NR==1 || tolower($1) ~ /^(x-pod|x-zone|content-length):/ {print; next}
         /^$/ && !body {body=1; print; next}
         body && shown < 2 {print substr($0, 1, 100); shown++}'
}

run "200: file exists"                         "$URL/$FILE"
run "404: file does not exist"                 "$URL/pages/does-not-exist.html"
run "404: POST for a file that does not exist" -d '{"file":"pages/does-not-exist.html"}' "$URL/"
for m in PUT DELETE CONNECT OPTIONS TRACE PATCH; do
  run "501: $m"                                -X "$m" "$URL/$FILE"
done
run "501: HEAD"                                -I "$URL/$FILE"
run "400: request from a banned country"       -H "X-country: Iran" "$URL/$FILE"

echo; echo "=== Cloud Logging: entries the server logged since $START (newest first)"
sleep 10
echo "\$ gcloud logging read 'logName=\"projects/$PROJECT_ID/logs/hw9-file-server\" AND timestamp>=\"$START\"'"
gcloud logging read --project "$PROJECT_ID" \
  "logName=\"projects/$PROJECT_ID/logs/hw9-file-server\" AND timestamp>=\"$START\"" \
  --limit 20 --format 'table(timestamp.date("%H:%M:%S"):label=TIME,severity,jsonPayload.status:label=STATUS,jsonPayload.method:label=METHOD,jsonPayload.message:label=MESSAGE,jsonPayload.file:label=FILE,jsonPayload.country:label=COUNTRY)'
