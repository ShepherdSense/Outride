#!/bin/sh
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
command -v python3 >/dev/null || { echo "python3 required"; exit 1; }
sudo install -d /opt/outride-marker /etc/outride-marker
sudo install -m 0755 "$DIR/marker.py" /opt/outride-marker/marker.py
[ -f /etc/outride-marker/marker.conf ] || sudo install -m 0600 "$DIR/marker.conf.example" /etc/outride-marker/marker.conf
sudo install -m 0644 "$DIR/outride-marker.service" /etc/systemd/system/
sudo systemctl daemon-reload
if systemctl is-active --quiet outride-marker; then sudo systemctl restart outride-marker; fi
echo "NOT started. Edit /etc/outride-marker/marker.conf (enabled=true, id, broadcast, position), then:"
echo "  sudo systemctl enable --now outride-marker"
