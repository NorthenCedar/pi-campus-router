#!/usr/bin/env bash
set -euo pipefail

CONF_ENV="/etc/pi-router/config.env"
[ -f "$CONF_ENV" ] && source "$CONF_ENV"

COUNTRY_CODE="${COUNTRY_CODE:-CN}"
AP_SSID="${AP_SSID:-Pi_Campus_5G}"
AP_PASS="${AP_PASS:-ChangeMe1234}"
AP_IP="${AP_IP:-192.168.50.1}"
AP_SUBNET="${AP_SUBNET:-192.168.50.0/24}"
AP_DHCP_START="${AP_DHCP_START:-192.168.50.10}"
AP_DHCP_END="${AP_DHCP_END:-192.168.50.200}"
AP_IPV6_PREFIX="${AP_IPV6_PREFIX:-fd50:100::}"
AP_MAX_STA="${AP_MAX_STA:-32}"
AP_IF="uap0"
RUN_DIR="/run/pi-router"
mkdir -p "$RUN_DIR"

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# 1. Kernel IPv4 + IPv6 forwarding & TCP BBR tuning
#    accept_ra=2 is required so WAN keeps receiving upstream IPv6 default routes while forwarding=1
modprobe tcp_bbr 2>/dev/null || true
sysctl -w net.ipv4.ip_forward=1 >/dev/null
sysctl -w net.ipv6.conf.wlan0.accept_ra=2 >/dev/null 2>&1 || true
sysctl -w net.ipv6.conf.eth0.accept_ra=2 >/dev/null 2>&1 || true
sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 || true
if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1 || true
fi

# 2. Set regulatory domain and wait for wlan0 to associate (up to 30s)
iw reg set "$COUNTRY_CODE" 2>/dev/null || true

CHAN=""
FREQ=""
for _ in $(seq 1 30); do
    INFO="$(iw dev wlan0 info 2>/dev/null || true)"
    if echo "$INFO" | grep -q "channel "; then
        CHAN="$(echo "$INFO" | sed -n 's/.*channel \([0-9]\+\) (\([0-9]\+\) MHz).*/\1/p' | head -n1)"
        FREQ="$(echo "$INFO" | sed -n 's/.*channel \([0-9]\+\) (\([0-9]\+\) MHz).*/\2/p' | head -n1)"
        [ -n "$CHAN" ] && break
    fi
    sleep 1
done

if [ -z "$CHAN" ]; then
    CHAN=44
    FREQ=5220
fi

# Disable Wi-Fi power save for lower latency and stable throughput
iw dev wlan0 set power_save off 2>/dev/null || true

# 3. Derive a unique locally-administered MAC from wlan0 so brcmfmac accepts uap0
derive_uap_mac() {
    local base_mac
    base_mac="$(cat /sys/class/net/wlan0/address 2>/dev/null || echo '02:00:00:00:50:01')"
    python3 - "$base_mac" <<'PY'
import sys
parts = [int(x, 16) for x in sys.argv[1].strip().split(":")]
parts[0] = (parts[0] | 0x02) & 0xFE  # locally administered, unicast
parts[5] = (parts[5] + 2) & 0xFF     # avoid colliding with wlan0 and p2p-dev-wlan0 (+1)
print(":".join(f"{b:02x}" for b in parts))
PY
}

AP_MAC="$(derive_uap_mac)"

if ip link show "$AP_IF" >/dev/null 2>&1; then
    ip link set "$AP_IF" down 2>/dev/null || true
    iw dev "$AP_IF" del 2>/dev/null || true
    sleep 0.3
fi

iw dev wlan0 interface add "$AP_IF" type __ap
ip link set "$AP_IF" address "$AP_MAC"
ip link set "$AP_IF" up
ip addr flush dev "$AP_IF" 2>/dev/null || true
ip addr add "${AP_IP}/24" dev "$AP_IF"
ip -6 addr replace "${AP_IPV6_PREFIX}1/64" dev "$AP_IF" 2>/dev/null || true

# 4. Configure isolated nftables tables (never flushes global ruleset; safe alongside Tailscale/Docker/UFW)
nft delete table inet pi_router 2>/dev/null || true
nft delete table inet pi_stats 2>/dev/null || true
nft -f - <<EOF
table inet pi_router {
    chain forward {
        type filter hook forward priority -10; policy accept;
        iifname "$AP_IF" oifname { "wlan0", "eth0" } accept
        iifname { "wlan0", "eth0" } oifname "$AP_IF" ct state established,related accept
        iifname "$AP_IF" tcp flags syn tcp option maxseg size set rt mtu
        oifname "$AP_IF" tcp flags syn tcp option maxseg size set rt mtu
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr $AP_SUBNET oifname { "wlan0", "eth0" } masquerade
        ip6 saddr ${AP_IPV6_PREFIX}/64 oifname { "wlan0", "eth0" } masquerade
    }
}

table inet pi_stats {
    chain counters {
        type filter hook forward priority filter; policy accept;
        iifname "$AP_IF" meta nfproto ipv4 counter comment "lan2wan_v4"
        iifname "$AP_IF" meta nfproto ipv6 counter comment "lan2wan_v6"
    }
}
EOF

# 5. Start isolated dnsmasq bound ONLY to uap0 (IPv4 DHCP + IPv6 RA + parallel IPv6-first DNS cache)
cat > "$RUN_DIR/dnsmasq.conf" <<EOF
interface=$AP_IF
bind-interfaces
domain-needed
bogus-priv
no-resolv
all-servers
cache-size=8192
dns-forward-max=500
min-cache-ttl=60
server=2400:3200::1
server=2400:3200:baba::1
server=2001:4860:4860::8888
server=114.114.114.114
dhcp-range=$AP_DHCP_START,$AP_DHCP_END,255.255.255.0,12h
dhcp-option=3,$AP_IP
dhcp-option=6,$AP_IP
enable-ra
dhcp-range=${AP_IPV6_PREFIX},ra-stateless,64,12h
dhcp-option=option6:dns-server,[${AP_IPV6_PREFIX}1]
ra-param=$AP_IF,20,120
dhcp-leasefile=$RUN_DIR/dnsmasq.leases
pid-file=$RUN_DIR/dnsmasq.pid
EOF

if [ -f "$RUN_DIR/dnsmasq.pid" ]; then
    kill "$(cat "$RUN_DIR/dnsmasq.pid")" 2>/dev/null || true
    rm -f "$RUN_DIR/dnsmasq.pid"
fi
dnsmasq --conf-file="$RUN_DIR/dnsmasq.conf"

# 6. Generate hostapd.conf matching wlan0's exact band & channel
if [ "${FREQ:-5000}" -ge 5000 ]; then
    HW_MODE="a"
    EXTRA_CAPS=$'ieee80211n=1\nieee80211ac=1\nvht_oper_chwidth=0\nht_capab=[SHORT-GI-20]'
else
    HW_MODE="g"
    EXTRA_CAPS=$'ieee80211n=1\nht_capab=[SHORT-GI-20]'
fi

cat > "$RUN_DIR/hostapd.conf" <<EOF
interface=$AP_IF
driver=nl80211
ssid=$AP_SSID
country_code=$COUNTRY_CODE
hw_mode=$HW_MODE
channel=$CHAN
wmm_enabled=1
$EXTRA_CAPS
auth_algs=1
ignore_broadcast_ssid=0
wpa=2
wpa_passphrase=$AP_PASS
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
max_num_sta=$AP_MAX_STA
EOF

echo "[pi-router-ap] Starting hostapd on $AP_IF (MAC=$AP_MAC, SSID=$AP_SSID, hw_mode=$HW_MODE, ch=$CHAN, freq=${FREQ}MHz)"

# Fallback without VHT if driver rejects VHT flags on the current channel
if ! hostapd -t "$RUN_DIR/hostapd.conf" >/dev/null 2>&1; then
    echo "[pi-router-ap] Retrying hostapd without VHT flags..."
    cat > "$RUN_DIR/hostapd.conf" <<EOF
interface=$AP_IF
driver=nl80211
ssid=$AP_SSID
country_code=$COUNTRY_CODE
hw_mode=$HW_MODE
channel=$CHAN
wmm_enabled=1
ieee80211n=1
auth_algs=1
ignore_broadcast_ssid=0
wpa=2
wpa_passphrase=$AP_PASS
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
max_num_sta=$AP_MAX_STA
EOF
fi

exec hostapd "$RUN_DIR/hostapd.conf"
