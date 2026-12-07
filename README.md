# pi-campus-router

> 把树莓派 4B（无需外接网卡）改造成 **5GHz 同频并发校园网路由器**：支持 **Dr.COM 自动认证与断线保活**、**IPv4 + 原生教育网 IPv6 双栈 NAT66 转发**、**TCP BBR** 与 **独立 `nftables` 隔离规则**（兼容 Tailscale / Docker / UFW）。

Turn a Raspberry Pi 4B into an unattended **single-radio 5GHz concurrent AP+STA campus router** with Dr.COM captive portal auto-login, IPv4/IPv6 NAT66 forwarding, TCP BBR, and isolated `nftables` rules.

---

## 核心特性

- **单网卡 5GHz AP+STA 并发**：利用树莓派 4B 板载无线芯片（`brcmfmac` / CYW43455）支持的 `managed + AP` 同信道并发能力，`wlan0` 连接校园网（或 `eth0` 插网线优先作为 WAN），动态创建虚拟接口 `uap0` 广播 5GHz WPA2 热点（最多支持 32 台设备），自动派生唯一本地管理 MAC 并对齐上游信道。
- **Dr.COM (eportal) 自动认证与保活**：后台守护进程每 30 秒**强制走纯 IPv4** 巡检 HTTP 204 连通性（避免部分高校免认证 IPv6 掩盖 IPv4 掉线），断线自动向校园网 Dr.COM 门户发起认证（支持新版 **Dr.COM v4 参数 XOR 加密接口 `/eportal/portal/login`** 与旧版 **v3 `/eportal/?c=Portal&a=login`** 自动回退）；同时监控 `wlan0` 信道变更，自动重启对齐 `uap0` 热点信道。
- **双栈 IPv4 + 教育网 IPv6 加速（NAT66 + RA）**：自动设置 `accept_ra=2` + `ipv6.forwarding=1`，在开启转发的同时保住上级 IPv6 默认路由；通过 ULA `/64` + `dnsmasq` 无状态 RA + `nftables` NAT66，让所有下联手机/电脑吃满原生教育网 IPv6 通道。
- **零冲突防火墙 & 独立服务隔离**：
  - 所有 NAT、Forward、TCP SYN MSS 钳制与流量计数规则全部写入独立 `nftables` 表（`inet pi_router` / `inet pi_stats`），**绝不 `flush ruleset`**，不破坏 Tailscale、Docker 或 UFW。
  - 禁用系统全局 `hostapd`/`dnsmasq`，仅对 `uap0` 启动隔离实例，并把 `uap0` 加入 NetworkManager `unmanaged-devices`。
- **内置诊断工具**：自带 IPv4/IPv6 流量占比与 AAAA 解析检查（`pi-router-v6check.sh`）以及单/多流测速脚本（`pi-router-netperf.sh`）。

---

## 网络架构

```text
[Campus Wi-Fi (5GHz / 2.4GHz) or Wired eth0]
        │  IPv4 (Dr.COM Portal Auth) + Optional Native IPv6
        ▼
   wlan0 (managed, power_save=off, accept_ra=2)   /   eth0 (auto-preferred if connected)
        │  Linux Kernel IPv4/IPv6 Forwarding + TCP BBR + fq
        │  Isolated nftables `inet pi_router` (NAT4 + NAT66 + SYN MSS Clamp)
        ▼
   uap0 (Virtual AP, auto-derived MAC, unmanaged by NetworkManager)
        │  hostapd (channel auto-synced with wlan0, 802.11ac/n, WPA2-PSK CCMP)
        │  dnsmasq (bound exclusively to uap0, DHCP + IPv6 RA + 8192 DNS cache)
        ▼
[Phones / Tablets / Laptops — Zero Portal Login, Multi-Device Sharing]
```

---

## 环境要求

- **硬件**：Raspberry Pi 4B（其他搭载支持 `managed + AP` 并发网卡的 Linux 开发板同样适用，可用 `iw list | grep -A 8 "valid interface combinations"` 检查）
- **系统**：Raspberry Pi OS (Debian 12/13, 64-bit) 或使用 NetworkManager + systemd 的 Debian/Ubuntu 系统
- **依赖包**：`hostapd`、`dnsmasq`、`nftables`、`iw`、`python3`（安装脚本会自动安装）

---

## 快速开始（3 步部署）

### 1. 克隆仓库并填写配置

```bash
git clone https://github.com/NorthenCedar/pi-campus-router.git
cd pi-campus-router
cp config.env.example config.env
chmod 600 config.env
nano config.env
```

> **如何获取本校 Dr.COM 参数？**
> 1. 用电脑连上校园网，打开浏览器触发认证页面，观察地址栏，例如：
>    `http://<PORTAL_HOST>/a79.htm?wlanuserip=10.x.x.x&wlanacip=<PORTAL_AC_IP>`
> 2. 按 `F12` 打开浏览器开发者工具 → **Network（网络）** → 点击登录，查看发出的 `/eportal/portal/login`（Dr.COM v4，若含 `encrypt=1` 则脚本会自动按 `PORTAL_SECRET_KEY` 加密）或 `/eportal/?c=Portal&a=login`（旧版 v3）请求，核对 `PORTAL_HOST`、`PORTAL_PORT`（常见为 `801`）、`PORTAL_AC_IP`、`PORTAL_AC_NAME` 以及学号是否带运营商后缀（例如 `@telecom` / `@cmcc` / `@unicom`）。
> 3. 将上述参数和宿舍 Wi-Fi 信息填入 `config.env`（如果用有线 `eth0` 接校园网，留空 `CAMPUS_SSID` 即可）。

### 2. 运行一键安装脚本

> 建议趁树莓派当前还连着外网（如手机热点或网线）时执行，方便安装 `hostapd` 和 `dnsmasq`。

```bash
sudo bash setup_pi_router.sh
```

脚本会自动完成：安装依赖 → 配置 NetworkManager 忽略 `uap0` → 写入 `sysctl`（IPv4/IPv6 转发 + `accept_ra=2` + TCP BBR）→ 注册并启用 `pi-router-ap.service` 与 `campus-drcom.service` → 切换 `wlan0` 连接校园网并拉起热点。

> 若切网瞬间 SSH 断开，等待约 10 秒后连接树莓派发出的热点（默认 IP `192.168.50.1`）或重新通过局域网 SSH 即可。

### 3. 验证运行状态

```bash
# 查看校园网认证状态、WAN IP 与信道对齐情况
cat /run/pi-router/status.json

# 查看 wlan0 与 uap0 频段/信道
iw dev

# 查看已连热点的设备
cat /run/pi-router/dnsmasq.leases
sudo iw dev uap0 station dump

# 检查下联设备 IPv4 / IPv6 流量占比与 AAAA 解析
sudo pi-router-v6check.sh

# 测速对比（IPv4 vs IPv6 单流/多流）
pi-router-netperf.sh
```

---

## 日常运维与网络切换

### 修改校园网账号/密码或热点名称/密码
```bash
sudo nano /etc/pi-router/config.env
sudo systemctl restart campus-drcom.service pi-router-ap.service
```

### 手动触发一次 Dr.COM 登录认证
```bash
sudo python3 /usr/local/bin/campus_drcom.py --once
journalctl -u campus-drcom.service -n 30 --no-pager
```

### 临时切回手机热点 / 家庭 Wi-Fi（关闭校园网路由）
```bash
sudo systemctl disable --now pi-router-ap.service campus-drcom.service
sudo nmcli con modify campus-wifi connection.autoconnect-priority 0
sudo nmcli con up "你的备用WiFi连接名"
```

### 重新切回校园网路由模式
```bash
sudo nmcli con modify campus-wifi connection.autoconnect-priority 50
sudo nmcli con up campus-wifi
sudo systemctl enable --now campus-drcom.service pi-router-ap.service
```

### 校园网欠费 / 未联网时如何 SSH 进树莓派？
即使外网不通，树莓派热点 **`uap0`** 局域网依然畅通，电脑直接连上树莓派发出的 Wi-Fi 热点，SSH 固定网关 IP 即可：
```bash
ssh <你的用户名>@192.168.50.1
```

### 彻底卸载
```bash
sudo bash uninstall.sh
```

---

## 常见问题（FAQ）

1. **为什么单网卡不能“5GHz 连校园网 + 2.4GHz 开热点”？**
   树莓派 4B 板载 `brcmfmac` 无线芯片硬件限制 `#channels <= 1`，因此 `wlan0` 与 `uap0` 必须同频同信道。若需要双频并发或更高局域网转发速率，建议给树莓派插网线到 `eth0` 或外接一块支持 Linux 驱动的 USB 3.0 无线网卡。
2. **两台设备同时连树莓派热点做局域网 P2P 互传大文件为什么只有 2~4 MB/s？**
   树莓派 4B 板载 Wi-Fi 为 1x1 SISO 且走 SDIO 总线，无线进再无线出会占用两倍空口时间，外网共享足够流畅，但内网传数 GB 大文件建议直接数据线或改走主路由器/USB 3.0 外置网卡。
3. **无代理环境下 `apt-get update` 卡住怎么办？**
   可将 `hostapd` 和 `dnsmasq` 的 `.deb` 包提前下载放到仓库根目录的 `debs/` 文件夹中，`setup_pi_router.sh` 会自动走 `dpkg -i` 离线秒装。
4. **出门在外如何远程 SSH 回宿舍树莓派？**
   可在树莓派安装 [Tailscale](https://tailscale.com/)（本项目独立 `nftables` 表不会干扰 Tailscale）；若校园网分配了公网 IPv6，通常还能直接 P2P 打洞低延迟直连。

---

## 免责声明

本项目仅用于个人设备在合法合规校园网账号下的**自动认证保活与多设备网络共享**，不包含任何破解或绕过计费/限速限制的功能。使用前请遵守所在学校的网络管理规定。

## License

[MIT](LICENSE)
