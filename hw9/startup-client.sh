#!/usr/bin/env bash
# Startup script for the client VM (Ubuntu 24.04): downloads the provided
# http client from the bucket to /usr/local/bin/http-client.
#
# Runs as root on every boot. setup.sh passes BUCKET and CLIENT_OBJECT as
# instance metadata; the VM's service account (hw9-client) can read the
# bucket. No gcloud needed: the token comes from the metadata server.
# Output: sudo journalctl -u google-startup-scripts
set -euo pipefail

md() {
  curl -sf -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/$1"
}

BUCKET="$(md instance/attributes/BUCKET)"
OBJECT="$(md instance/attributes/CLIENT_OBJECT)"
TOKEN="$(md instance/service-accounts/default/token |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')"

curl -sf -H "Authorization: Bearer $TOKEN" -o /usr/local/bin/http-client \
  "https://storage.googleapis.com/storage/v1/b/$BUCKET/o/${OBJECT//\//%2F}?alt=media"
chmod 755 /usr/local/bin/http-client
echo "http client installed: $(ls -l /usr/local/bin/http-client)"
