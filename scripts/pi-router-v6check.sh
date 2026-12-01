#!/usr/bin/env bash
# pi-router-v6check.sh — Inspect IPv4 vs IPv6 forwarding counters and AAAA DNS resolution on uap0
set -uo pipefail
if [ "$(id -u)" -ne 0 ]; then exec sudo -- "$0" "$@"; fi

CONF_ENV="/etc/pi-router/config.env"
AP_IP="192.168.50.1"
[ -f "$CONF_ENV" ] && source "$CONF_ENV"

out=$(nft list table inet pi_stats 2>/dev/null)
v4=$(echo "$out" | awk '/lan2wan_v4/{print $8, $10}')
v6=$(echo "$out" | awk '/lan2wan_v6/{print $8, $10}')
p4=$(echo "$v4" | awk '{print $1}'); b4=$(echo "$v4" | awk '{print $2}')
p6=$(echo "$v6" | awk '{print $1}'); b6=$(echo "$v6" | awk '{print $2}')

echo "Forwarding counters (since last AP restart):"
printf "  IPv4: %-12s pkts / %-14s bytes\n" "${p4:-0}" "${b4:-0}"
printf "  IPv6: %-12s pkts / %-14s bytes\n" "${p6:-0}" "${b6:-0}"

python3 - "$(( ${b4:-0} ))" "$(( ${b6:-0} ))" <<'PY'
import sys
b4, b6 = int(sys.argv[1]), int(sys.argv[2])
tot = b4 + b6
if tot == 0:
    print("  No forwarded traffic yet; browse a webpage from a connected device first.")
    raise SystemExit
print(f"  IPv6 share: {b6/tot*100:.1f}%  ({b6/1e6:.1f} MB / {tot/1e6:.1f} MB)")
print("  " + ("IPv6 is carrying primary traffic." if b6/tot > 0.5 else "IPv6 share is low: check if sites have AAAA records or if clients use an IPv4-only proxy."))
PY

echo
echo "Testing AAAA DNS lookup via ${AP_IP}:53:"
for d in www.bilibili.com www.baidu.com www.taobao.com mirrors.tuna.tsinghua.edu.cn; do
  n=$(python3 - "$d" "$AP_IP" <<'PY'
import socket, struct, random, sys
d, ap_ip = sys.argv[1], sys.argv[2]
tid = random.randint(0, 65535)
h = struct.pack('>HHHHHH', tid, 0x0100, 1, 0, 0, 0)
qn = b''.join(bytes([len(p)]) + p.encode() for p in d.split('.')) + b'\x00'
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(3)
try:
    s.sendto(h + qn + struct.pack('>HH', 28, 1), (ap_ip, 53))
    r, _ = s.recvfrom(4096)
    print(struct.unpack('>H', r[6:8])[0])
except Exception:
    print("FAIL")
PY
  )
  printf "  %-30s AAAA=%s\n" "$d" "$n"
done
