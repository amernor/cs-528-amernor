#!/usr/bin/env bash
# Settings shared by setup.sh, cleanup.sh, run-client.sh and curl-demo.sh
# (sourced, not run).

PROJECT_ID="superb-heaven-507521-u2"   # hardcoded on purpose (grading rule)
REGION=us-central1
ZONE=us-central1-a
PORT=8080                              # container port and LoadBalancer port

BUCKET=cs528-amernor                   # HW2 bucket with the pages (must exist)
TOPIC=hw9-forbidden-requests
SUBSCRIPTION=hw9-forbidden-requests-sub

# container image (Artifact Registry, built by Cloud Build)
AR_REPO=hw9-repo
IMAGE_NAME=web
BUILD_BUCKET="${PROJECT_ID}-hw9-build"  # Cloud Build source + logs (setup creates it)

# GKE (Standard, zonal)
CLUSTER=hw9-cluster
NODES=2
NODE_MACHINE=e2-medium
DEPLOYMENT=hw9-web                     # also the Service name and the pod label app=hw9-web
REPLICAS=2
KSA=hw9-web-ksa                        # Kubernetes SA, linked to WEB_SA by Workload Identity
K8S_NAMESPACE=default
KUBE_CONTEXT="gke_${PROJECT_ID}_${ZONE}_${CLUSTER}"

# VMs
REPORTER_VM=hw9-reporter               # service2 (HW4, unchanged)
CLIENT_VM=hw9-client                   # runs the provided http client
CLIENT_BINARY_OBJECT=hw9/http-client-linux   # setup.sh uploads it from hw4/ if missing

# Google service accounts (one per job, least privilege)
WEB_SA_NAME=hw9-web-server             # the web server pods (via Workload Identity)
NODE_SA_NAME=hw9-gke-node              # GKE nodes (instead of the Compute default SA)
BUILD_SA_NAME=hw9-builder              # Cloud Build
REPORT_SA_NAME=hw9-reporter            # service2 VM
CLIENT_SA_NAME=hw9-client              # client VM (reads the client binary)
sa_email() { echo "$1@${PROJECT_ID}.iam.gserviceaccount.com"; }
WEB_SA="$(sa_email "$WEB_SA_NAME")"
NODE_SA="$(sa_email "$NODE_SA_NAME")"
BUILD_SA="$(sa_email "$BUILD_SA_NAME")"
REPORT_SA="$(sa_email "$REPORT_SA_NAME")"
CLIENT_SA="$(sa_email "$CLIENT_SA_NAME")"

HW9_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="$HW9_DIR/report/logs"

ts() { date -u '+%H:%M:%S UTC'; }
step() { echo; echo "==> [$(ts)] $*"; }

# gcloud wrapper. Every command that changes something (create, delete,
# add-*, remove-*, update, reset, ssh, enable, submit, cp, rm, get-credentials)
# is echoed with a timestamp before it runs, so the log shows the exact
# commands; read-only describe/list calls are not echoed. The echo goes to
# stderr so it never ends up inside a $(...) capture.
gc() {
  local a
  for a in "$@"; do
    case "$a" in
      create|delete|update|reset|enable|ssh|submit|cp|rm|get-credentials|add-*|remove-*|set-*)
        printf '    [%s] $ gcloud --project %s %s\n' "$(ts)" "$PROJECT_ID" "$*" >&2 ;;
      *) continue ;;
    esac
    break
  done
  gcloud --project "$PROJECT_ID" --quiet "$@"
}

# kubectl wrapper, same idea: commands that change the cluster are echoed.
# Always runs against this cluster's context, whatever the current one is.
k() {
  case "$1" in
    create|apply|annotate|expose|delete|set|rollout|label|scale)
      printf '    [%s] $ kubectl %s\n' "$(ts)" "$*" >&2 ;;
  esac
  kubectl --context "$KUBE_CONTEXT" "$@"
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
  echo "# project   $PROJECT_ID   zone $ZONE   cluster $CLUSTER"
  echo "# account   $(gcloud config get-value account 2>/dev/null)"
  echo "# git       $(git -C "$HW9_DIR" rev-parse --short HEAD 2>/dev/null)$(git -C "$HW9_DIR" diff --quiet 2>/dev/null || echo ' (uncommitted changes)')"
  echo "# log file  $LOG_FILE"
  trap 'rc=$?; echo; echo "# finished  $(date -u "+%Y-%m-%d %H:%M:%S UTC")  exit $rc"' EXIT
}

# external IP of the LoadBalancer Service (empty until GKE has assigned it)
lb_ip() {
  kubectl --context "$KUBE_CONTEXT" get service "$DEPLOYMENT" \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null
}
