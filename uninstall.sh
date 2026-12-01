#!/usr/bin/env bash
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run with sudo: sudo bash $0"
    exit 1
fi

echo "Stopping and removing pi-campus-router services and configs..."
systemctl disable --now pi-router-ap.service campus-drcom.service 2>/dev/null || true
rm -f /etc/systemd/system/pi-router-ap.service /etc/systemd/system/campus-drcom.service
rm -f /usr/local/bin/pi-router-ap.sh /usr/local/bin/campus_drcom.py \
      /usr/local/bin/pi-router-v6check.sh /usr/local/bin/pi-router-netperf.sh
rm -f /etc/NetworkManager/conf.d/99-unmanaged-uap0.conf /etc/sysctl.d/99-pi-router.conf
rm -rf /etc/pi-router /run/pi-router
nft delete table inet pi_router 2>/dev/null || true
nft delete table inet pi_stats 2>/dev/null || true
ip link set uap0 down 2>/dev/null || true
iw dev uap0 del 2>/dev/null || true
systemctl daemon-reload
systemctl reload NetworkManager 2>/dev/null || true
nmcli con delete campus-wifi 2>/dev/null || true

echo "Uninstall complete."
