#!/usr/bin/env bash
# Settings shared by setup.sh, failover-test.sh and cleanup.sh (sourced, not run).

PROJECT_ID="superb-heaven-507521-u2"   # hardcoded on purpose (grading rule)
REGION=us-central1
ZONES=(us-central1-a us-central1-b)    # one web VM per zone, same region
REPORTER_ZONE=us-central1-a
PORT=8080

BUCKET=cs528-amernor                   # HW2 bucket with the pages (must exist)
TOPIC=hw8-forbidden-requests
SUBSCRIPTION=hw8-forbidden-requests-sub

# web VM / instance group names are derived from the zone's last letter:
#   us-central1-a -> hw8-web-a, hw8-ig-a
web_vm() { echo "hw8-web-${1##*-}"; }
web_ig() { echo "hw8-ig-${1##*-}"; }
REPORTER_VM=hw8-reporter
WEB_MACHINE=e2-micro
NETWORK_TAG=hw8-web

WEB_SA_NAME=hw8-web-server
REPORT_SA_NAME=hw8-reporter
WEB_SA="${WEB_SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
REPORT_SA="${REPORT_SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

# load balancer (regional external passthrough NLB, backend-service based)
LB_IP_NAME=hw8-lb-ip
HEALTH_CHECK=hw8-hc
BACKEND_SERVICE=hw8-bs
FORWARDING_RULE=hw8-fr
FW_CLIENTS=hw8-allow-web
FW_HEALTH=hw8-allow-health-checks
# Google health-check probe ranges for external passthrough NLBs
HC_RANGES=35.191.0.0/16,209.85.152.0/22,209.85.204.0/22

# health check timing: probe every 2s, 2 failures -> UNHEALTHY,
# 2 successes -> HEALTHY. Expected detection ~4-6s.
HC_INTERVAL=2
HC_TIMEOUT=2
HC_UNHEALTHY=2
HC_HEALTHY=2

HW8_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="$HW8_DIR/report/logs"

ts() { date -u '+%H:%M:%S UTC'; }
step() { echo; echo "==> [$(ts)] $*"; }

# gcloud wrapper. Every command that changes something (create, delete,
# add-*, remove-*, update, reset, ssh, enable) is echoed with a timestamp
# before it runs, so the log shows the exact commands; read-only
# describe/list/get-health calls are not echoed. The echo goes to stderr so
# it never ends up inside a $(...) capture.
gc() {
  local a
  for a in "$@"; do
    case "$a" in
      create|delete|update|reset|enable|ssh|add-*|remove-*|set-*)
        printf '    [%s] $ gcloud --project %s %s\n' "$(ts)" "$PROJECT_ID" "$*" >&2 ;;
      *) continue ;;
    esac
    break
  done
  gcloud --project "$PROJECT_ID" --quiet "$@"
}
exists() { "$@" >/dev/null 2>&1; }

# start_log <name>: copy everything this script prints (stdout + stderr) to
# report/logs/<name>-<UTC time>.log, with a header saying who ran what, where.
start_log() {
  mkdir -p "$LOG_DIR"
  LOG_FILE="$LOG_DIR/$1-$(date -u +%Y%m%d-%H%M%S).log"
  exec > >(tee -a "$LOG_FILE") 2>&1
  echo "# $1 log"
  echo "# started   $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  echo "# command   $0 ${*:2}"
  echo "# project   $PROJECT_ID   region $REGION   zones ${ZONES[*]}"
  echo "# account   $(gcloud config get-value account 2>/dev/null)"
  echo "# git       $(git -C "$HW8_DIR" rev-parse --short HEAD 2>/dev/null)$(git -C "$HW8_DIR" diff --quiet 2>/dev/null || echo ' (uncommitted changes)')"
  echo "# log file  $LOG_FILE"
  trap 'echo; echo "# finished  $(date -u "+%Y-%m-%d %H:%M:%S UTC")  exit $?"' EXIT
}
lb_ip() { gc compute addresses describe "$LB_IP_NAME" --region "$REGION" --format 'value(address)'; }
