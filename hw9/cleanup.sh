#!/usr/bin/env bash
# Deletes everything setup.sh created, in dependency order, so nothing keeps
# billing. Safe to run any number of times (missing resources are skipped):
#   LoadBalancer Service (first, so GKE removes its forwarding rule and
#   firewall rules), GKE cluster + kubectl context, Artifact Registry repo
#   (with the images), Cloud Build bucket, reporter + client VMs, the client
#   binary setup.sh uploaded, Pub/Sub subscription + topic, the service
#   accounts and their IAM grants.
# Kept: the HW2 bucket's pages (input) and report/ on the laptop.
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

if exists gc container clusters describe "$CLUSTER" --zone "$ZONE"; then
  gc container clusters get-credentials "$CLUSTER" --zone "$ZONE" >/dev/null 2>&1
  step "Deleting Service $DEPLOYMENT (waits until GKE has removed its load balancer)"
  k delete service "$DEPLOYMENT" --namespace "$K8S_NAMESPACE" --ignore-not-found --wait --timeout 300s
fi
gone "GKE cluster $CLUSTER"              container clusters -- "$CLUSTER" --zone "$ZONE"
kubectl config get-contexts "$KUBE_CONTEXT" >/dev/null 2>&1 &&
  { kubectl config delete-context "$KUBE_CONTEXT" >/dev/null
    kubectl config delete-cluster "$KUBE_CONTEXT" >/dev/null
    kubectl config unset "users.$KUBE_CONTEXT" >/dev/null
    step "Removed kubectl context $KUBE_CONTEXT"; }
gone "Artifact Registry repo $AR_REPO"   artifacts repositories -- "$AR_REPO" --location "$REGION"
if exists gc storage buckets describe "gs://$BUILD_BUCKET"; then
  step "Deleting Cloud Build bucket gs://$BUILD_BUCKET"
  gc storage rm --recursive "gs://$BUILD_BUCKET"
else
  step "Cloud Build bucket gs://$BUILD_BUCKET: not present"
fi
gone "VM $REPORTER_VM"                   compute instances -- "$REPORTER_VM" --zone "$ZONE"
gone "VM $CLIENT_VM"                     compute instances -- "$CLIENT_VM" --zone "$ZONE"
if exists gc storage objects describe "gs://$BUCKET/$CLIENT_BINARY_OBJECT"; then
  step "Deleting gs://$BUCKET/$CLIENT_BINARY_OBJECT"
  gc storage rm "gs://$BUCKET/$CLIENT_BINARY_OBJECT"
fi
gone "subscription $SUBSCRIPTION"        pubsub subscriptions -- "$SUBSCRIPTION"
gone "topic $TOPIC"                      pubsub topics -- "$TOPIC"

# grants on the bucket and project outlive the service accounts, so remove
# them first (grants on the repo, topic, subscription and build bucket went
# with those resources)
unbind() {  # unbind <sa> <role> bucket|project
  local sa="$1" role="$2" where="$3"
  if [[ "$where" == bucket ]]; then
    gc storage buckets remove-iam-policy-binding "gs://$BUCKET" --member "serviceAccount:$sa" \
      --role "$role" >/dev/null 2>&1 && step "Removed $role on gs://$BUCKET from $sa"
  else
    gc projects remove-iam-policy-binding "$PROJECT_ID" --member "serviceAccount:$sa" \
      --role "$role" --condition=None >/dev/null 2>&1 && step "Removed $role on $PROJECT_ID from $sa"
  fi
  return 0
}
unbind "$WEB_SA"    roles/storage.objectViewer             bucket
unbind "$CLIENT_SA" roles/storage.objectViewer             bucket
unbind "$WEB_SA"    roles/logging.logWriter                project
unbind "$BUILD_SA"  roles/logging.logWriter                project
unbind "$NODE_SA"   roles/container.defaultNodeServiceAccount project
for sa in "$WEB_SA" "$NODE_SA" "$BUILD_SA" "$REPORT_SA" "$CLIENT_SA"; do
  gone "service account $sa" iam service-accounts -- "$sa"
done

step "Anything from HW9 still in the project (should be empty)"
gc container clusters list --filter "name~^hw9-" --format 'value(name)'
gc compute instances list --filter "name~^(hw9-|gke-hw9-)" --format 'value(name)'
gc compute forwarding-rules list --filter "description~$DEPLOYMENT" --format 'value(name)'
gc compute firewall-rules list --filter "name~^(hw9-|gke-hw9-)" --format 'value(name)'
gc compute firewall-rules list --filter "name~^k8s" --format 'value(name)'
gc artifacts repositories list --location "$REGION" --filter "name~$AR_REPO" --format 'value(name)'
gc iam service-accounts list --filter "email~^hw9-" --format 'value(email)'
gc pubsub topics list --filter "name~hw9-" --format 'value(name)'
echo "Done."
