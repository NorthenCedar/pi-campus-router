#!/usr/bin/env bash
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run with sudo: sudo bash $0"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ ! -f "$SCRIPT_DIR/config.env" ]; then
    echo "ERROR: config.env not found!"
    echo "Please create it first:"
    echo "  cp config.env.example config.env && chmod 600 config.env && nano config.env"
    exit 1
fi

source "$SCRIPT_DIR/config.env"

COUNTRY_CODE="${COUNTRY_CODE:-CN}"
CAMPUS_BAND="${CAMPUS_BAND:-a}"
AP_SSID="${AP_SSID:-Pi_Campus_5G}"

echo "=== [1/6] Installing dependencies (hostapd, dnsmasq, nftables, iw) ==="
export DEBIAN_FRONTEND=noninteractive
if ! command -v hostapd >/dev/null 2>&1 || ! command -v dnsmasq >/dev/null 2>&1 || ! command -v nft >/dev/null 2>&1 || ! command -v iw >/dev/null 2>&1; then
    if [ -d "$SCRIPT_DIR/debs" ] && ls "$SCRIPT_DIR/debs"/*.deb >/dev/null 2>&1; then
        dpkg -i "$SCRIPT_DIR/debs"/*.deb || apt-get install -f -y
    else
        apt-get update -o Acquire::http::Timeout=10 -o Acquire::https::Timeout=10 || true
        apt-get install -y --no-install-recommends hostapd dnsmasq nftables iw
    fi
fi

# Disable stock global hostapd/dnsmasq to avoid colliding with our isolated service
systemctl stop hostapd dnsmasq 2>/dev/null || true
systemctl disable hostapd dnsmasq 2>/dev/null || true
systemctl unmask hostapd 2>/dev/null || true

echo "=== [2/6] Configuring NetworkManager to leave uap0 unmanaged ==="
mkdir -p /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/99-unmanaged-uap0.conf <<'EOF'
[keyfile]
unmanaged-devices=interface-name:uap0
EOF
systemctl reload NetworkManager 2>/dev/null || true

echo "=== [3/6] Installing router scripts and config ==="
mkdir -p /etc/pi-router /run/pi-router
install -m 600 "$SCRIPT_DIR/config.env" /etc/pi-router/config.env
install -m 755 "$SCRIPT_DIR/campus_drcom.py" /usr/local/bin/campus_drcom.py
install -m 755 "$SCRIPT_DIR/pi-router-ap.sh" /usr/local/bin/pi-router-ap.sh
[ -f "$SCRIPT_DIR/scripts/pi-router-v6check.sh" ] && install -m 755 "$SCRIPT_DIR/scripts/pi-router-v6check.sh" /usr/local/bin/pi-router-v6check.sh
[ -f "$SCRIPT_DIR/scripts/pi-router-netperf.sh" ] && install -m 755 "$SCRIPT_DIR/scripts/pi-router-netperf.sh" /usr/local/bin/pi-router-netperf.sh

cat > /etc/sysctl.d/99-pi-router.conf <<'EOF'
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.ipv6.conf.wlan0.accept_ra = 2
net.ipv6.conf.eth0.accept_ra = 2
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
modprobe tcp_bbr 2>/dev/null || true
sysctl --system >/dev/null 2>&1 || true

echo "=== [4/6] Installing and enabling systemd services ==="
cat > /etc/systemd/system/pi-router-ap.service <<'EOF'
[Unit]
Description=Raspberry Pi Concurrent AP + IPv4/IPv6 NAT Router
After=network-online.target NetworkManager.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/pi-router-ap.sh
ExecStopPost=-/bin/sh -c 'test -f /run/pi-router/dnsmasq.pid && kill $(cat /run/pi-router/dnsmasq.pid) 2>/dev/null; ip link set uap0 down 2>/dev/null; iw dev uap0 del 2>/dev/null; true'
Restart=on-failure
RestartSec=4

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/campus-drcom.service <<'EOF'
[Unit]
Description=Campus Dr.COM Auto-Login & Keepalive Daemon
After=network-online.target NetworkManager.service pi-router-ap.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/campus_drcom.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable pi-router-ap.service campus-drcom.service

echo "=== [5/6] Configuring upstream Wi-Fi profile ==="
iw reg set "$COUNTRY_CODE" 2>/dev/null || true

if [ -n "${CAMPUS_SSID:-}" ]; then
    nmcli dev wifi rescan 2>/dev/null || true
    sleep 2

    CON_NAME="campus-wifi"
    nmcli con delete "$CON_NAME" 2>/dev/null || true
    if [ -n "${CAMPUS_PASS:-}" ]; then
        nmcli con add type wifi ifname wlan0 con-name "$CON_NAME" ssid "$CAMPUS_SSID" \
            wifi-sec.key-mgmt wpa-psk wifi-sec.psk "$CAMPUS_PASS" \
            connection.autoconnect yes connection.autoconnect-priority 50
    else
        nmcli con add type wifi ifname wlan0 con-name "$CON_NAME" ssid "$CAMPUS_SSID" \
            connection.autoconnect yes connection.autoconnect-priority 50
    fi
    if [ -n "$CAMPUS_BAND" ]; then
        nmcli con modify "$CON_NAME" 802-11-wireless.band "$CAMPUS_BAND"
    fi

    echo "Switching wlan0 to ${CAMPUS_SSID} in background (SSH may briefly disconnect)..."
    nohup bash -c '
        sleep 1
        nmcli con up "campus-wifi" || {
            nmcli con modify "campus-wifi" 802-11-wireless.band ""
            nmcli con up "campus-wifi"
        }
        sleep 2
        /usr/bin/python3 /usr/local/bin/campus_drcom.py --once || true
        systemctl restart pi-router-ap.service
        systemctl restart campus-drcom.service
    ' >/tmp/pi-router-switch.log 2>&1 &
else
    echo "CAMPUS_SSID is empty; assuming wired eth0 WAN. Starting services directly..."
    /usr/bin/python3 /usr/local/bin/campus_drcom.py --once || true
    systemctl restart pi-router-ap.service campus-drcom.service
fi

echo "=== [6/6] Setup complete! ==="
echo "Hotspot SSID: $AP_SSID (wait ~10 seconds for Wi-Fi switch & AP startup)"
echo "Check status:"
echo "  cat /run/pi-router/status.json"
echo "  iw dev"
echo "  sudo pi-router-v6check.sh"
