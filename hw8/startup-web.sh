#!/usr/bin/env bash
# Startup script for both web server VMs (service1): installs dependencies,
# fetches the code from instance metadata and runs it as a systemd service.
#
# Runs as root on every boot. setup.sh passes the code and settings as
# instance metadata (app-code, app-requirements, PROJECT_ID, BUCKET, ...).
# Output: sudo journalctl -u google-startup-scripts
#
# Note for the failover test: the unit has Restart=always, so killing the
# process would just make systemd restart it. Use `systemctl stop service1`
# to take the server down and `systemctl start service1` to bring it back.
set -euo pipefail

md() {
  curl -sf -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/instance/attributes/$1"
}

APP_DIR=/opt/service1
PROJECT_ID="$(md PROJECT_ID)"
BUCKET="$(md BUCKET)"
TOPIC="$(md TOPIC)"
PORT="$(md PORT)"

apt-get update
apt-get install -y python3-venv

id -u service1 >/dev/null 2>&1 || useradd --system --no-create-home service1
mkdir -p "$APP_DIR"
md app-code > "$APP_DIR/main.py"
md app-requirements > "$APP_DIR/requirements.txt"
python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install -q -r "$APP_DIR/requirements.txt"

cat > /etc/systemd/system/service1.service <<EOF
[Unit]
Description=HW8 service1 web server
After=network-online.target
Wants=network-online.target

[Service]
User=service1
Environment=PROJECT_ID=$PROJECT_ID BUCKET=$BUCKET TOPIC=$TOPIC PORT=$PORT PYTHONUNBUFFERED=1
ExecStart=$APP_DIR/venv/bin/python $APP_DIR/main.py
Restart=always

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable service1
systemctl restart service1
