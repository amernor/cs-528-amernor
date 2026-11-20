#!/usr/bin/env bash
# HW8 setup: two web server VMs in different zones of one region, behind a
# regional external passthrough Network Load Balancer, plus the HW4 service2
# (Pub/Sub forbidden-request reporter) on its own VM.
#
# Everything is checked and created if missing, so re-running is safe:
#   1. APIs; service accounts + least-privilege IAM; Pub/Sub topic/subscription
#   2. firewall rules: clients -> :PORT, Google health-check ranges -> :PORT
#   3. web VMs hw8-web-a / hw8-web-b (us-central1-a / -b), each in its own
#      unmanaged instance group; existing VMs get the latest code and reboot
#   4. reporter VM (service2)
#   5. load balancer: HTTP health check on /healthz, regional backend service
#      with both instance groups, static IP + forwarding rule on :PORT
#   6. waits until both backends are HEALTHY and curls the LB a few times
#
# Prereqs: gcloud logged in as a user who can create service accounts and
# grant IAM roles (e.g. project Owner); the HW2 bucket exists.
# Usage (from anywhere):  ./setup.sh          Tear down:  ./cleanup.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/config.sh"
start_log setup "$@"

gcloud auth print-access-token >/dev/null 2>&1 || gcloud auth login

# new service accounts take a few seconds to become visible to IAM
retry() {
  printf '    [%s] $ gcloud --project %s %s\n' "$(ts)" "$PROJECT_ID" "${*:2}"
  for _ in 1 2 3 4 5 6; do
    "$@" >/dev/null 2>&1 && return 0
    sleep 10
  done
  "$@" >/dev/null
}

step "Enabling APIs"
gc services enable compute.googleapis.com pubsub.googleapis.com \
  logging.googleapis.com iam.googleapis.com

exists gc storage buckets describe "gs://$BUCKET" ||
  { echo "ERROR: bucket gs://$BUCKET (HW2 pages) not found" >&2; exit 1; }

step "Service accounts"
exists gc iam service-accounts describe "$WEB_SA" ||
  gc iam service-accounts create "$WEB_SA_NAME" --display-name "HW8 web server (service1)"
exists gc iam service-accounts describe "$REPORT_SA" ||
  gc iam service-accounts create "$REPORT_SA_NAME" --display-name "HW8 forbidden reporter (service2)"

step "Pub/Sub topic and subscription"
exists gc pubsub topics describe "$TOPIC" || gc pubsub topics create "$TOPIC"
exists gc pubsub subscriptions describe "$SUBSCRIPTION" ||
  gc pubsub subscriptions create "$SUBSCRIPTION" --topic "$TOPIC"

step "IAM (least privilege)"
# service1: read bucket objects, publish forbidden events, write logs
retry gc storage buckets add-iam-policy-binding "gs://$BUCKET" \
  --member "serviceAccount:$WEB_SA" --role roles/storage.objectViewer
retry gc pubsub topics add-iam-policy-binding "$TOPIC" \
  --member "serviceAccount:$WEB_SA" --role roles/pubsub.publisher
retry gc projects add-iam-policy-binding "$PROJECT_ID" \
  --member "serviceAccount:$WEB_SA" --role roles/logging.logWriter --condition=None
# service2: only pull from its subscription
retry gc pubsub subscriptions add-iam-policy-binding "$SUBSCRIPTION" \
  --member "serviceAccount:$REPORT_SA" --role roles/pubsub.subscriber

step "Firewall rules"
# passthrough NLB keeps the client's source IP, so clients must be allowed
# to reach the VMs directly; the health checks come from Google's ranges
exists gc compute firewall-rules describe "$FW_CLIENTS" ||
  gc compute firewall-rules create "$FW_CLIENTS" --allow "tcp:$PORT" \
    --target-tags "$NETWORK_TAG" --source-ranges 0.0.0.0/0
exists gc compute firewall-rules describe "$FW_HEALTH" ||
  gc compute firewall-rules create "$FW_HEALTH" --allow "tcp:$PORT" \
    --target-tags "$NETWORK_TAG" --source-ranges "$HC_RANGES"

# create_vm <name> <zone> <metadata> <metadata-from-file> [extra flags...]
create_vm() {
  local name="$1" zone="$2" metadata="$3" metadata_files="$4"
  shift 4
  if exists gc compute instances describe "$name" --zone "$zone"; then
    echo "    $name exists: updating code and rebooting"
    gc compute instances add-metadata "$name" --zone "$zone" \
      --metadata "$metadata" --metadata-from-file "$metadata_files"
    gc compute instances reset "$name" --zone "$zone"
  else
    gc compute instances create "$name" --zone "$zone" \
      --image-family debian-12 --image-project debian-cloud \
      --metadata "$metadata" --metadata-from-file "$metadata_files" "$@"
  fi
}

for zone in "${ZONES[@]}"; do
  vm="$(web_vm "$zone")" ig="$(web_ig "$zone")"
  step "Web VM $vm ($zone)"
  create_vm "$vm" "$zone" \
    "PROJECT_ID=$PROJECT_ID,BUCKET=$BUCKET,TOPIC=$TOPIC,PORT=$PORT,enable-oslogin=TRUE" \
    "startup-script=$HERE/startup-web.sh,app-code=$HERE/server/main.py,app-requirements=$HERE/server/requirements.txt" \
    --machine-type "$WEB_MACHINE" --tags "$NETWORK_TAG" \
    --service-account "$WEB_SA" --scopes cloud-platform

  step "Instance group $ig ($zone)"
  exists gc compute instance-groups unmanaged describe "$ig" --zone "$zone" ||
    gc compute instance-groups unmanaged create "$ig" --zone "$zone"
  gc compute instance-groups unmanaged list-instances "$ig" --zone "$zone" \
      --format 'value(instance)' | grep -q "/$vm\$\|^$vm\$" ||
    gc compute instance-groups unmanaged add-instances "$ig" --zone "$zone" --instances "$vm"
done

step "Reporter VM $REPORTER_VM (service2)"
create_vm "$REPORTER_VM" "$REPORTER_ZONE" \
  "PROJECT_ID=$PROJECT_ID,SUBSCRIPTION=$SUBSCRIPTION" \
  "startup-script=$HERE/startup-reporter.sh,app-code=$HERE/service2/service2.py,app-requirements=$HERE/service2/requirements.txt" \
  --machine-type e2-micro --service-account "$REPORT_SA" --scopes cloud-platform

step "Health check $HEALTH_CHECK (HTTP :$PORT/healthz, every ${HC_INTERVAL}s, timeout ${HC_TIMEOUT}s, unhealthy after $HC_UNHEALTHY, healthy after $HC_HEALTHY)"
hc_flags=(--port "$PORT" --request-path /healthz --check-interval "${HC_INTERVAL}s"
  --timeout "${HC_TIMEOUT}s" --unhealthy-threshold "$HC_UNHEALTHY" --healthy-threshold "$HC_HEALTHY")
if exists gc compute health-checks describe "$HEALTH_CHECK" --region "$REGION"; then
  gc compute health-checks update http "$HEALTH_CHECK" --region "$REGION" "${hc_flags[@]}" >/dev/null
else
  gc compute health-checks create http "$HEALTH_CHECK" --region "$REGION" "${hc_flags[@]}"
fi

step "Backend service $BACKEND_SERVICE"
exists gc compute backend-services describe "$BACKEND_SERVICE" --region "$REGION" ||
  gc compute backend-services create "$BACKEND_SERVICE" --region "$REGION" \
    --load-balancing-scheme EXTERNAL --protocol TCP \
    --health-checks "$HEALTH_CHECK" --health-checks-region "$REGION" \
    --session-affinity NONE
backends="$(gc compute backend-services describe "$BACKEND_SERVICE" --region "$REGION" \
  --format 'value(backends[].group)')"
for zone in "${ZONES[@]}"; do
  ig="$(web_ig "$zone")"
  [[ "$backends" == *"/zones/$zone/instanceGroups/$ig"* ]] ||
    gc compute backend-services add-backend "$BACKEND_SERVICE" --region "$REGION" \
      --instance-group "$ig" --instance-group-zone "$zone"
done

step "Static IP and forwarding rule"
exists gc compute addresses describe "$LB_IP_NAME" --region "$REGION" ||
  gc compute addresses create "$LB_IP_NAME" --region "$REGION"
LB_IP="$(lb_ip)"
exists gc compute forwarding-rules describe "$FORWARDING_RULE" --region "$REGION" ||
  gc compute forwarding-rules create "$FORWARDING_RULE" --region "$REGION" \
    --load-balancing-scheme EXTERNAL --address "$LB_IP_NAME" \
    --ip-protocol TCP --ports "$PORT" --backend-service "$BACKEND_SERVICE"

step "Waiting for both backends to be HEALTHY (first boot installs packages, ~3-5 min)"
deadline=$((SECONDS + 900))
while :; do
  healthy="$(gc compute backend-services get-health "$BACKEND_SERVICE" --region "$REGION" \
    --flatten status.healthStatus --format 'value(status.healthStatus.healthState)' 2>/dev/null |
    grep -c '^HEALTHY$' || true)"
  echo "    [$(ts)] healthy backends: $healthy/${#ZONES[@]}"
  ((healthy == ${#ZONES[@]})) && break
  ((SECONDS < deadline)) || { echo "ERROR: backends not healthy after 15 min" >&2; exit 1; }
  sleep 15
done

# everything below only reports; a failed report command must not abort
set +e

step "Backend health (as reported by the load balancer)"
gc compute backend-services get-health "$BACKEND_SERVICE" --region "$REGION" \
  --flatten status.healthStatus \
  --format 'table(status.healthStatus.instance.basename():label=INSTANCE,status.healthStatus.ipAddress:label=INTERNAL_IP,status.healthStatus.healthState:label=STATE)'

step "Startup script result on each VM (serial console)"
for zone in "${ZONES[@]}"; do
  vm="$(web_vm "$zone")"
  echo "    $vm:"
  gc compute instances get-serial-port-output "$vm" --zone "$zone" 2>/dev/null |
    grep -E 'google_metadata_script_runner.*(Starting startup scripts|Finished running startup scripts|exit status)|Finished google-startup-scripts|service1.service' |
    grep '^20' | cut -c1-180 | tail -3 | sed 's/^/      /' || true
done

step "Configuration snapshot"
echo "--- VMs"
gc compute instances list --filter "name~^hw8-" \
  --format 'table(name,zone.basename(),machineType.basename(),networkInterfaces[0].networkIP:label=INTERNAL_IP,networkInterfaces[0].accessConfigs[0].natIP:label=EXTERNAL_IP,status)'
echo "--- Instance groups"
for zone in "${ZONES[@]}"; do
  echo "    $(web_ig "$zone") ($zone): $(gc compute instance-groups unmanaged list-instances "$(web_ig "$zone")" \
    --zone "$zone" --format 'value(instance.basename())' | paste -sd, -)"
done
echo "--- Health check $HEALTH_CHECK"
gc compute health-checks describe "$HEALTH_CHECK" --region "$REGION" \
  --format 'yaml(type,httpHealthCheck.port,httpHealthCheck.requestPath,checkIntervalSec,timeoutSec,unhealthyThreshold,healthyThreshold)'
echo "--- Backend service $BACKEND_SERVICE"
gc compute backend-services describe "$BACKEND_SERVICE" --region "$REGION" \
  --format 'yaml(loadBalancingScheme,protocol,sessionAffinity,healthChecks,backends[].group)'
echo "--- Forwarding rule $FORWARDING_RULE"
gc compute forwarding-rules describe "$FORWARDING_RULE" --region "$REGION" \
  --format 'yaml(IPAddress,IPProtocol,ports,loadBalancingScheme,backendService)'
echo "--- Firewall rules"
gc compute firewall-rules list --filter "name~^hw8-" \
  --format 'table(name,sourceRanges.list():label=SOURCES,allowed[].map().firewall_rule().list():label=ALLOW,targetTags.list():label=TARGET_TAGS)'

step "Each VM directly (bypassing the LB): /healthz and its X-Zone header"
for zone in "${ZONES[@]}"; do
  vm="$(web_vm "$zone")"
  ip="$(gc compute instances describe "$vm" --zone "$zone" --format 'value(networkInterfaces[0].accessConfigs[0].natIP)')"
  echo "    \$ curl -i http://$ip:$PORT/healthz    ($vm)"
  curl -s -i --max-time 5 "http://$ip:$PORT/healthz" | tr -d '\r' | grep -iE '^(HTTP|x-zone)' | sed 's/^/      /' || true
done

step "10 requests through the load balancer http://$LB_IP:$PORT (status + X-Zone)"
for i in $(seq 1 10); do
  printf '    [%s] GET /pages/%s.html -> ' "$(ts)" "$i"
  curl -s -o /dev/null --max-time 5 -D - "http://$LB_IP:$PORT/pages/$i.html" |
    tr -d '\r' | awk 'NR==1{s=$2} tolower($1)=="x-zone:"{z=$2} END{print s, z}'
  sleep 1
done

cat <<EOF

Done. Load balancer: http://$LB_IP:$PORT/<file>
  Client:         python3 $HERE/client.py --host $LB_IP --port $PORT
  Failover test:  $HERE/failover-test.sh
  Server logs:    gcloud compute ssh $(web_vm "${ZONES[0]}") --zone ${ZONES[0]} -- sudo journalctl -u service1 -f
  Tear down:      $HERE/cleanup.sh
  This log:       $LOG_FILE
EOF
