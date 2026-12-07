#!/usr/bin/env python3
"""
Generic Dr.COM (eportal v4 XOR-encrypted + v3 legacy fallback) Auto-Login,
Keepalive & AP Channel-Sync Daemon for Raspberry Pi 4B Single-Radio Concurrent Router.
"""
import base64
import http.client
import ipaddress
import json
import os
import random
import re
import socket
import subprocess
import sys
import time
import urllib.parse
import urllib.request

CONF_ENV = "/etc/pi-router/config.env"
STATUS_PATH = "/run/pi-router/status.json"


def load_env(path):
    cfg = {}
    if not os.path.exists(path):
        return cfg
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            cfg[k.strip()] = v.strip().strip('"').strip("'")
    return cfg


def get_iface_ipv4(iface):
    try:
        out = subprocess.check_output(
            ["ip", "-4", "-o", "addr", "show", "dev", iface],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        m = re.search(r"inet\s+(\d+\.\d+\.\d+\.\d+)/", out)
        return m.group(1) if m else ""
    except Exception:
        return ""


def get_wan_iface_and_ip():
    """Prefer wired eth0 if it has a valid IPv4 address; otherwise fall back to wlan0."""
    for iface in ("eth0", "wlan0"):
        ip = get_iface_ipv4(iface)
        if ip and not ip.startswith("169.254."):
            return iface, ip
    return "", ""


def get_iface_channel(iface):
    try:
        out = subprocess.check_output(
            ["iw", "dev", iface, "info"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        m = re.search(r"channel\s+(\d+)\s+\((\d+)\s+MHz\)", out)
        if m:
            return int(m.group(1)), int(m.group(2))
    except Exception:
        pass
    return 0, 0


def is_eligible_campus_ip(ip_str, prefix):
    if not ip_str:
        return False
    if prefix:
        return ip_str.startswith(prefix)
    try:
        ip_obj = ipaddress.IPv4Address(ip_str)
        return ip_obj.is_private and not ip_obj.is_link_local and not ip_obj.is_loopback
    except ValueError:
        return False


def check_internet(portal_host=""):
    """Strictly check IPv4 (AF_INET) connectivity without following 302 redirects,
    so unauthenticated campus IPv6 cannot mask a dropped IPv4 Dr.COM session."""
    for host, path in (
        ("connect.rom.miui.com", "/generate_204"),
        ("connectivitycheck.gstatic.com", "/generate_204"),
    ):
        try:
            infos = socket.getaddrinfo(host, 80, socket.AF_INET, socket.SOCK_STREAM)
            if not infos:
                continue
            ipv4 = infos[0][4][0]
            conn = http.client.HTTPConnection(ipv4, 80, timeout=3)
            try:
                conn.request("GET", path, headers={"Host": host, "User-Agent": "Mozilla/5.0", "Connection": "close"})
                resp = conn.getresponse()
                loc = resp.getheader("Location") or ""
                body = resp.read(256).decode("utf-8", errors="ignore")
                if resp.status == 204:
                    return True, "IPv4 HTTP 204"
                if resp.status in (301, 302, 303, 307, 308):
                    return False, f"IPv4 portal redirect ({loc[:80]})"
                if (portal_host and portal_host in body) or "Dr.COM" in body or "eportal" in body:
                    return False, "IPv4 portal hijack"
                if resp.status == 200 and len(body) == 0:
                    return True, "IPv4 HTTP 200"
                return False, f"IPv4 HTTP {resp.status}"
            finally:
                conn.close()
        except Exception:
            continue
    return False, "IPv4 probe failed"


def xor_key(secret):
    ret = 0
    for b in secret.encode("utf-8"):
        ret ^= b
    return ret


def xor_hex_encode(val, key):
    if val is None or val == "":
        return ""
    return "".join(f"{b ^ key:02x}" for b in str(val).encode("utf-8"))


def fetch_portal_indices(opener, host, port, client_ip, ac_ip):
    """Best-effort fetch of Dr.COM v4 program_index & page_index via loadConfig."""
    try:
        ip_b64 = base64.b64encode(client_ip.encode("utf-8")).decode("ascii")
        ac_b64 = base64.b64encode(ac_ip.encode("utf-8")).decode("ascii") if ac_ip else ""
        qs = urllib.parse.urlencode({
            "callback": "dr1001",
            "program_index": "",
            "wlan_vlan_id": "0",
            "wlan_user_ip": ip_b64,
            "wlan_user_ipv6": "",
            "wlan_user_ssid": "",
            "wlan_user_areaid": "",
            "wlan_ac_ip": ac_b64,
            "wlan_ap_mac": "000000000000",
            "gw_id": "000000000000",
            "jsVersion": "4.X",
        })
        req = urllib.request.Request(
            f"http://{host}:{port}/eportal/portal/page/loadConfig?{qs}",
            headers={"User-Agent": "Mozilla/5.0", "Referer": f"http://{host}/"},
        )
        with opener.open(req, timeout=4) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
        m = re.search(r"dr1001\((.*)\)", raw, re.S)
        if m:
            d = json.loads(m.group(1)).get("data") or {}
            return str(d.get("program_index", "")), str(d.get("page_index", ""))
    except Exception:
        pass
    return "", ""


def parse_drcom_jsonp(raw, client_ip, tag):
    m = re.search(r"dr1003\((.*)\)", raw, re.S)
    if not m:
        return False, f"{tag} unexpected resp: {raw[:120]}"
    d = json.loads(m.group(1))
    res = str(d.get("result", ""))
    rc = str(d.get("ret_code", ""))
    msg = d.get("msg", "")
    if res == "1" or res.lower() == "ok":
        return True, f"{tag} login ok ({client_ip})"
    if rc == "2":
        return True, f"{tag} already online ({client_ip})"
    return False, f"{tag} rejected result={res} ret_code={rc} msg={msg}"


def drcom_login(cfg, client_ip):
    host = cfg.get("PORTAL_HOST", "").strip()
    port = cfg.get("PORTAL_PORT", "801").strip()
    user = cfg.get("PORTAL_USER", "").strip()
    pwd = cfg.get("PORTAL_PASS", "")
    ac_ip = cfg.get("PORTAL_AC_IP", "").strip()
    ac_name = cfg.get("PORTAL_AC_NAME", "").strip()
    login_method = cfg.get("PORTAL_LOGIN_METHOD", "1").strip()
    js_version = cfg.get("PORTAL_JS_VERSION", "3.3.2").strip()
    protocol = cfg.get("PORTAL_PROTOCOL", "auto").strip().lower()
    secret_key = cfg.get("PORTAL_SECRET_KEY", "drcom").strip() or "drcom"

    if not host or not user or not client_ip:
        return False, "portal disabled or missing config"

    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    headers = {
        "User-Agent": "Mozilla/5.0",
        "Referer": f"http://{host}/",
    }

    last_err = ""

    # 1) Dr.COM v4 XOR-encrypted (/eportal/portal/login with encrypt=1)
    if protocol in ("auto", "v4"):
        prog_idx, page_idx = fetch_portal_indices(opener, host, port, client_ip, ac_ip)
        key = xor_key(secret_key)
        v4_raw = {
            "callback": "dr1003",
            "login_method": login_method,
            "user_account": user,
            "user_password": pwd,
            "wlan_user_ip": client_ip,
            "wlan_user_ipv6": "",
            "wlan_user_mac": "000000000000",
            "wlan_vlan_id": "0",
            "wlan_ac_ip": ac_ip,
            "wlan_ac_name": ac_name,
            "jsVersion": "4.X",
            "terminal_type": "1",
            "lang": "zh-cn",
            "program_index": prog_idx,
            "page_index": page_idx,
        }
        v4_enc = {k: xor_hex_encode(v, key) for k, v in v4_raw.items()}
        v4_enc["encrypt"] = "1"
        v4_enc["v"] = str(random.randint(500, 10500))
        v4_enc["lang"] = "zh"

        v4_url = f"http://{host}:{port}/eportal/portal/login?{urllib.parse.urlencode(v4_enc)}"
        try:
            req = urllib.request.Request(v4_url, headers=headers)
            with opener.open(req, timeout=5) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
            ok, msg = parse_drcom_jsonp(raw, client_ip, "v4-enc")
            if ok or protocol == "v4" or ("解密" not in msg and "unexpected" not in msg):
                return ok, msg
            last_err = msg
        except Exception as e:
            last_err = f"v4-enc err: {e}"
            if protocol == "v4":
                return False, last_err

    # 2) Legacy Dr.COM v3 (/eportal/?c=Portal&a=login)
    qs = urllib.parse.urlencode({
        "c": "Portal",
        "a": "login",
        "callback": "dr1003",
        "login_method": login_method,
        "user_account": user,
        "user_password": pwd,
        "wlan_user_ip": client_ip,
        "wlan_user_ipv6": "",
        "wlan_user_mac": "000000000000",
        "wlan_ac_ip": ac_ip,
        "wlan_ac_name": ac_name,
        "jsVersion": js_version,
    })
    url = f"http://{host}:{port}/eportal/?{qs}"
    try:
        req = urllib.request.Request(url, headers=headers)
        with opener.open(req, timeout=5) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
        return parse_drcom_jsonp(raw, client_ip, "v3")
    except Exception as e:
        return False, f"{last_err}; v3 err: {e}" if last_err else f"portal err: {e}"


def write_status(data):
    os.makedirs(os.path.dirname(STATUS_PATH), exist_ok=True)
    tmp = STATUS_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
    os.replace(tmp, STATUS_PATH)


def main():
    once = "--once" in sys.argv
    while True:
        cfg = load_env(CONF_ENV)
        portal_host = cfg.get("PORTAL_HOST", "").strip()
        portal_user = cfg.get("PORTAL_USER", "").strip()
        wan_prefix = cfg.get("WAN_IP_PREFIX", "").strip()

        wan_if, wan_ip = get_wan_iface_and_ip()
        w_ch, w_freq = get_iface_channel("wlan0")
        a_ch, _ = get_iface_channel("uap0")

        online = False
        detail = "no wan ip"
        portal_msg = ""

        if wan_ip:
            online, detail = check_internet(portal_host)
            if portal_user and is_eligible_campus_ip(wan_ip, wan_prefix):
                if not online or once:
                    ok, portal_msg = drcom_login(cfg, wan_ip)
                    tag = "once" if once else "auto"
                    print(f"[DrCOM:{tag}] iface={wan_if} ip={wan_ip} ok={ok} {portal_msg}", flush=True)
                    if ok and not online:
                        time.sleep(0.8)
                        online, detail = check_internet(portal_host)

        # Keep uap0 synced to wlan0 channel in single-radio AP+STA mode (#channels <= 1)
        if wan_if == "wlan0" and w_ch > 0 and a_ch > 0 and w_ch != a_ch:
            print(
                f"[ChannelSync] wlan0 ch={w_ch} != uap0 ch={a_ch}, restarting pi-router-ap.service",
                flush=True,
            )
            subprocess.run(["systemctl", "restart", "pi-router-ap.service"], check=False)

        write_status({
            "ts": time.strftime("%Y-%m-%d %H:%M:%S"),
            "wan_if": wan_if,
            "wan_ip": wan_ip,
            "wlan0_chan": w_ch,
            "wlan0_freq": w_freq,
            "uap0_chan": a_ch,
            "online": online,
            "detail": detail,
            "portal_msg": portal_msg,
        })

        if once:
            break
        interval = max(10, int(cfg.get("CHECK_INTERVAL", "30")))
        time.sleep(interval)


if __name__ == "__main__":
    main()
