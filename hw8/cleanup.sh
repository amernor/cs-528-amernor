#!/usr/bin/env bash
# Deletes everything setup.sh created, in dependency order, so nothing keeps
# billing. Safe to run any number of times (missing resources are skipped):
#   forwarding rule, static IP, backend service, health check, instance
#   groups, web + reporter VMs, firewall rules, Pub/Sub subscription + topic,
#   the two service accounts and their IAM grants.
# Kept: the HW2 bucket (input) and results/ on the laptop.
#
# Usage (from anywhere):  ./cleanup.sh
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/config.sh"
start_log cleanup "$@"

gcloud auth print-access-token >/dev/null 2>&1 || gcloud auth login

# gone <label> <gcloud command words...> -- <name + flags...>: delete if it exists
gone() {
  local label="$1"; shift
  local cmd=() ; while [[ "$1" != -- ]]; do cmd+=("$1"); shift; done; shift
  if exists gc "${cmd[@]}" describe "$@"; then
    step "Deleting $label"
    gc "${cmd[@]}" delete "$@"
  else
    step "$label: not present"
  fi
}

gone "forwarding rule $FORWARDING_RULE" compute forwarding-rules -- "$FORWARDING_RULE" --region "$REGION"
gone "static IP $LB_IP_NAME"            compute addresses -- "$LB_IP_NAME" --region "$REGION"
gone "backend service $BACKEND_SERVICE" compute backend-services -- "$BACKEND_SERVICE" --region "$REGION"
gone "health check $HEALTH_CHECK"       compute health-checks -- "$HEALTH_CHECK" --region "$REGION"
for zone in "${ZONES[@]}"; do
  gone "instance group $(web_ig "$zone")" compute instance-groups unmanaged -- "$(web_ig "$zone")" --zone "$zone"
  gone "VM $(web_vm "$zone")"             compute instances -- "$(web_vm "$zone")" --zone "$zone"
done
gone "VM $REPORTER_VM"                  compute instances -- "$REPORTER_VM" --zone "$REPORTER_ZONE"
gone "firewall rule $FW_CLIENTS"        compute firewall-rules -- "$FW_CLIENTS"
gone "firewall rule $FW_HEALTH"         compute firewall-rules -- "$FW_HEALTH"
gone "subscription $SUBSCRIPTION"       pubsub subscriptions -- "$SUBSCRIPTION"
gone "topic $TOPIC"                     pubsub topics -- "$TOPIC"

# grants on the bucket and project outlive the service account, so remove them first
if exists gc iam service-accounts describe "$WEB_SA"; then
  gc storage buckets remove-iam-policy-binding "gs://$BUCKET" --member "serviceAccount:$WEB_SA" \
    --role roles/storage.objectViewer >/dev/null 2>&1 &&
    step "Removed roles/storage.objectViewer on gs://$BUCKET from $WEB_SA"
  gc projects remove-iam-policy-binding "$PROJECT_ID" --member "serviceAccount:$WEB_SA" \
    --role roles/logging.logWriter --condition=None >/dev/null 2>&1 &&
    step "Removed roles/logging.logWriter on $PROJECT_ID from $WEB_SA"
fi
gone "service account $WEB_SA"    iam service-accounts -- "$WEB_SA"
gone "service account $REPORT_SA" iam service-accounts -- "$REPORT_SA"

step "Anything named hw8-* still in the project (should be empty)"
gc compute instances list --filter "name~^hw8-" --format 'value(name)'
gc compute instance-groups list --filter "name~^hw8-" --format 'value(name)'
gc compute forwarding-rules list --filter "name~^hw8-" --format 'value(name)'
gc compute addresses list --filter "name~^hw8-" --format 'value(name)'
gc compute backend-services list --filter "name~^hw8-" --format 'value(name)'
gc compute health-checks list --filter "name~^hw8-" --format 'value(name)'
gc compute firewall-rules list --filter "name~^hw8-" --format 'value(name)'
gc iam service-accounts list --filter "email~^hw8-" --format 'value(email)'
echo "Done."
