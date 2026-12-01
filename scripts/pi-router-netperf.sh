#!/usr/bin/env bash
# pi-router-netperf.sh — Compare IPv4 vs IPv6 single-stream and multi-stream download speeds
set -uo pipefail
U=${U:-https://mirrors.tuna.tsinghua.edu.cn/ubuntu-releases/22.04/ubuntu-22.04.5-desktop-amd64.iso}
T=${T:-10}
N=${N:-8}

mb() { python3 -c "import sys; print(f'{float(sys.argv[1])*8/1e6:7.2f} Mbps')" "$1"; }

one() {
    local s
    s=$(curl -"$1" -o /dev/null --max-time "$T" -r 0-800000000 -s -w '%{speed_download}' "$U")
    echo "  IPv$1 1-stream      $(mb "${s:-0}")"
}

many() {
    rm -f /tmp/np.*
    local i st
    for i in $(seq 1 "$N"); do
        st=$((i * 9000000))
        curl -"$1" -o /dev/null --max-time "$T" -r "${st}-$((st + 800000000))" -s -w '%{speed_download}\n' "$U" > "/tmp/np.$i" &
    done
    wait
    local s
    s=$(cat /tmp/np.* 2>/dev/null | awk '{gsub(/[^0-9.]/,""); s+=$1} END{printf "%.0f", s+0}')
    echo "  IPv$1 ${N}-stream      $(mb "${s:-0}")"
    rm -f /tmp/np.*
}

echo "==== $(date '+%F %T')  duration=${T}s ===="
one 4
one 6
many 4
many 6
echo "  Captive check: $(curl -s -m 5 -o /dev/null -w '%{http_code}' http://connect.rom.miui.com/generate_204)"
echo "  Global IPv4:   $(curl -4 -s -m 6 -o /dev/null -w 'code=%{http_code} t=%{time_total}s' https://www.cloudflare.com/)"
echo "  Global IPv6:   $(curl -6 -s -m 6 -o /dev/null -w 'code=%{http_code} t=%{time_total}s' https://www.cloudflare.com/)"
