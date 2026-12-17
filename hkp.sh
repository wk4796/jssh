#!/usr/bin/env bash
# =====================================================================
#  hkp.sh — 国内 VPS ⇄ 香港 VPS 下载代理（交互式菜单，仿 bf.sh 风格）
#
#  香港 VPS（服务端）：tinyproxy 只监听 127.0.0.1:8888；并可选开启「全局出口」
#                      （sshd PermitTunnel + IP 转发 + NAT）
#  国内 VPS（客户端）：两种模式，用菜单 10 切换：
#      global  全局模式：SSH 三层隧道(tun5) + 策略路由，默认路由走香港，国内 IP 直连，
#               所有程序（含容器、UDP）都自动走香港，不需要任何环境变量
#      app     应用级模式：systemd 常驻 SSH 隧道 127.0.0.1:7890 -> 香港 8888，
#               Docker 守护进程 / Shell 通过 http_proxy 环境变量走隧道
#
#  用法：以 root 运行 hkp.sh，首次选择本机角色，之后用菜单操作。
# =====================================================================

CONF_DIR="/etc/hk-proxy"
CONF_FILE="$CONF_DIR/config"
LOG_FILE="/var/log/hk-proxy.log"
TUNNEL_UNIT="/etc/systemd/system/hk-proxy-tunnel.service"
DOCKER_DROPIN_DIR="/etc/systemd/system/docker.service.d"
DOCKER_DROPIN="$DOCKER_DROPIN_DIR/http-proxy.conf"
SHELL_PROFILE="/etc/profile.d/hk-proxy.sh"
KEY_FILE="/root/.ssh/id_ed25519"
VPN_UNIT="/etc/systemd/system/hk-vpn.service"
VPN_UP="$CONF_DIR/vpn-up"
VPN_DOWN="$CONF_DIR/vpn-down"
CHNROUTE="$CONF_DIR/chnroute.txt"
CHN_URL="https://raw.githubusercontent.com/misakaio/chnroutes2/master/chnroutes.txt"
VPN_LOCAL="10.255.0.2"   # 国内端 tun5 地址
VPN_REMOTE="10.255.0.1"  # 香港端 tun5 地址
VPN_TUN="tun5"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'

# ---------- 全局配置（由 /etc/hk-proxy/config 加载/保存） ----------
ROLE=""            # server=香港VPS  client=国内VPS
HK_HOST=""         # 香港 VPS 地址（客户端用）
HK_USER="root"
HK_SSH_PORT="22"
LOCAL_PORT="7890"  # 国内本机隧道监听端口
HK_PROXY_PORT="8888" # 香港 tinyproxy 端口
MODE="global"      # global=全局(VPN)  app=应用级(环境变量)

# =====================================================================
#  基础辅助
# =====================================================================
log() {
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG_FILE" 2>/dev/null || true
}
ok()   { echo -e "${GREEN}[OK]${NC} $*"; }
fail() { echo -e "${RED}[FAIL]${NC} $*"; }
info() { echo -e "${CYAN}[INFO]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }

press_enter() {
    echo
    read -r -p "${CYAN}按回车键返回菜单...${NC}" _
}

confirm() { # confirm "问题" -> 返回 0 表示 y/Y
    local ans
    read -r -p "$1" ans
    [[ "$ans" =~ ^[Yy]$ ]]
}

is_port() { [[ "${1:-}" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
is_host() { [[ "${1:-}" =~ ^[A-Za-z0-9._-]+$ ]]; }
is_user() { [[ "${1:-}" =~ ^[A-Za-z0-9._-]+$ ]]; }

svc_active() { systemctl is-active --quiet "$1" 2>/dev/null; }

port_listening() {
    ss -ltn 2>/dev/null | awk 'NR>1 {print $4}' | grep -qE "[:.]${1}$"
}

show_banner() {
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━ 国内 VPS ⇄ 香港 VPS 代理工具 ━━━━━━━━━━━━━━━━━${NC}"
}

load_config() {
    if [ -f "$CONF_FILE" ]; then
        # shellcheck disable=SC1090
        source "$CONF_FILE"
    fi
    MODE="${MODE:-global}"   # 旧配置没有 MODE 时默认全局
}

save_config() {
    mkdir -p "$CONF_DIR" && chmod 700 "$CONF_DIR"
    cat > "$CONF_FILE" <<EOF
ROLE=${ROLE}
HK_HOST=${HK_HOST}
HK_USER=${HK_USER}
HK_SSH_PORT=${HK_SSH_PORT}
LOCAL_PORT=${LOCAL_PORT}
HK_PROXY_PORT=${HK_PROXY_PORT}
MODE=${MODE}
EOF
    chmod 600 "$CONF_FILE"
}

ensure_curl() {
    if ! command -v curl >/dev/null 2>&1; then
        warn "未找到 curl，请先安装：apt install -y curl（或 dnf install -y curl）"
        return 1
    fi
    return 0
}

# =====================================================================
#  一、服务端（香港 VPS）
# =====================================================================
find_tinyproxy_conf() {
    local p
    for p in /etc/tinyproxy/tinyproxy.conf /etc/tinyproxy.conf; do
        [ -f "$p" ] && { echo "$p"; return 0; }
    done
    return 1
}

server_install() {
    local conf port

    # 1) 端口
    read -r -p "tinyproxy 监听端口 [${HK_PROXY_PORT}]: " port
    port="${port:-$HK_PROXY_PORT}"
    if ! is_port "$port"; then
        fail "端口无效：$port"
        log "server_install: invalid port $port"
        return 1
    fi
    HK_PROXY_PORT="$port"

    # 2) 安装 tinyproxy
    if ! command -v tinyproxy >/dev/null 2>&1; then
        info "未检测到 tinyproxy，开始安装..."
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tinyproxy || { fail "apt 安装 tinyproxy 失败"; return 1; }
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y -q epel-release >/dev/null 2>&1 || true
            dnf install -y -q tinyproxy || { fail "dnf 安装 tinyproxy 失败"; return 1; }
        elif command -v yum >/dev/null 2>&1; then
            yum install -y -q epel-release >/dev/null 2>&1 || true
            yum install -y -q tinyproxy || { fail "yum 安装 tinyproxy 失败"; return 1; }
        else
            fail "未识别的包管理器，请手动安装 tinyproxy"
            return 1
        fi
    fi

    # 3) 写配置：只监听回环，仅放行回环
    conf="$(find_tinyproxy_conf || true)"
    if [ -z "$conf" ]; then
        fail "找不到 tinyproxy.conf"
        return 1
    fi
    cp "$conf" "${conf}.bak.$(date +%Y%m%d%H%M%S)"
    sed -i -E 's/^[#[:space:]]*Port[[:space:]]+[0-9]+/Port '"$HK_PROXY_PORT"'/' "$conf"
    sed -i -E 's/^[#[:space:]]*Listen[[:space:]]+[0-9.]+/Listen 127.0.0.1/' "$conf"
    grep -qE '^Listen[[:space:]]+127\.0\.0\.1' "$conf" || echo 'Listen 127.0.0.1' >> "$conf"
    grep -qE '^Allow[[:space:]]+127\.0\.0\.1' "$conf" || echo 'Allow 127.0.0.1' >> "$conf"

    # 4) 启动并自检
    systemctl enable tinyproxy >/dev/null 2>&1 || true
    if ! systemctl restart tinyproxy; then
        fail "tinyproxy 启动失败，最近日志："
        journalctl -u tinyproxy -n 20 --no-pager 2>/dev/null || true
        log "server_install: tinyproxy restart failed"
        return 1
    fi
    sleep 1
    if port_listening "$HK_PROXY_PORT"; then
        save_config
        ok "tinyproxy 已运行，监听 127.0.0.1:${HK_PROXY_PORT}（仅本机可连，公网不可达）"
        log "server_install: ok on port $HK_PROXY_PORT"
    else
        fail "tinyproxy 未在 127.0.0.1:${HK_PROXY_PORT} 监听，请查看：systemctl status tinyproxy"
        log "server_install: port $HK_PROXY_PORT not listening"
        return 1
    fi
}

server_status() {
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━ 服务状态 ━━━━━━━━━━━━━━━━━━${NC}"
    if command -v tinyproxy >/dev/null 2>&1; then
        echo -e "  tinyproxy : ${GREEN}已安装${NC} ($(tinyproxy -v 2>&1 | head -n1))"
    else
        echo -e "  tinyproxy : ${RED}未安装${NC}"
    fi
    if svc_active tinyproxy; then
        echo -e "  服务状态  : ${GREEN}● 运行中${NC}"
    else
        echo -e "  服务状态  : ${RED}○ 未运行${NC}"
    fi
    if port_listening "$HK_PROXY_PORT"; then
        echo -e "  监听端口  : ${GREEN}127.0.0.1:${HK_PROXY_PORT} 监听中${NC}"
    else
        echo -e "  监听端口  : ${RED}127.0.0.1:${HK_PROXY_PORT} 未监听${NC}"
    fi
    if server_vpn_ready; then
        echo -e "  全局出口  : ${GREEN}● 已就绪${NC} (sshd tun 转发 + NAT，供国内 VPS 全局模式使用)"
    else
        echo -e "  全局出口  : ${YELLOW}○ 未安装${NC} (选 6 安装；国内 VPS 开启全局模式时也会自动配置)"
    fi
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}

server_test() {
    if ! ensure_curl; then return 1; fi
    if ! svc_active tinyproxy; then
        fail "tinyproxy 未运行，请先执行「安装 / 重装代理」"
        return 1
    fi
    local code
    info "经本机代理访问 Docker Hub ..."
    code="$(curl -s -o /dev/null -m 12 -x "http://127.0.0.1:${HK_PROXY_PORT}" -w '%{http_code}' https://registry-1.docker.io/v2/ || true)"
    if [ "$code" = "401" ] || [ "$code" = "200" ]; then
        ok "Docker Hub 可达（HTTP ${code}）"
    else
        fail "Docker Hub 不可达（HTTP ${code:-无响应}），检查本机能否直连外网"
    fi
    info "经本机代理访问 GitHub ..."
    code="$(curl -s -o /dev/null -m 12 -x "http://127.0.0.1:${HK_PROXY_PORT}" -w '%{http_code}' https://api.github.com/ || true)"
    if [ "$code" = "200" ]; then
        ok "GitHub 可达（HTTP ${code}）"
    else
        warn "GitHub 返回 HTTP ${code:-无响应}（可能被限流，不一定代表代理不可用）"
    fi
}

server_change_port() {
    local newport
    read -r -p "新的监听端口 [${HK_PROXY_PORT}]: " newport
    newport="${newport:-$HK_PROXY_PORT}"
    if ! is_port "$newport"; then
        fail "端口无效：$newport"
        return 1
    fi
    HK_PROXY_PORT="$newport"
    server_install_noport
}

# 仅按当前 HK_PROXY_PORT 重写配置并重启（不重新询问端口）
server_install_noport() {
    local conf
    conf="$(find_tinyproxy_conf || true)"
    [ -n "$conf" ] || { fail "找不到 tinyproxy.conf"; return 1; }
    cp "$conf" "${conf}.bak.$(date +%Y%m%d%H%M%S)"
    sed -i -E 's/^[#[:space:]]*Port[[:space:]]+[0-9]+/Port '"$HK_PROXY_PORT"'/' "$conf"
    sed -i -E 's/^[#[:space:]]*Listen[[:space:]]+[0-9.]+/Listen 127.0.0.1/' "$conf"
    grep -qE '^Listen[[:space:]]+127\.0\.0\.1' "$conf" || echo 'Listen 127.0.0.1' >> "$conf"
    grep -qE '^Allow[[:space:]]+127\.0\.0\.1' "$conf" || echo 'Allow 127.0.0.1' >> "$conf"
    systemctl restart tinyproxy && sleep 1 && port_listening "$HK_PROXY_PORT"
    if [ $? -eq 0 ]; then
        save_config
        ok "已改为监听 127.0.0.1:${HK_PROXY_PORT}"
        warn "如果国内 VPS 已配置过隧道，请到国内 VPS 的「一键部署 / 重配隧道」里把「香港代理端口」改成 ${HK_PROXY_PORT}"
    else
        fail "重启后未监听 ${HK_PROXY_PORT}，请查看 systemctl status tinyproxy"
        return 1
    fi
}

server_logs() {
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -u tinyproxy -n 50 --no-pager 2>/dev/null || true
    fi
    if [ -f /var/log/tinyproxy/tinyproxy.log ]; then
        echo -e "${BLUE}----- /var/log/tinyproxy/tinyproxy.log (末尾 50 行) -----${NC}"
        tail -n 50 /var/log/tinyproxy/tinyproxy.log
    fi
}

# ---------- 香港 VPS：全局出口（供国内 VPS 全局模式使用） ----------
# 这段脚本在香港 VPS 上以 root 执行（幂等）。国内端开启全局模式时会通过 ssh 把它送过去执行；
# 在香港 VPS 本机也可以通过菜单「安装 / 修复全局出口」直接执行。
hk_vpn_setup_script() {
    cat <<'HKSCRIPT'
#!/bin/bash
# hkp 全局出口准备脚本（在香港 VPS 上执行）
TUN=tun5
err=0
log() { echo "[HK] $*"; }

if ! grep -qw tun /etc/modules-load.d/*.conf 2>/dev/null; then
    echo tun > /etc/modules-load.d/hkp.conf 2>/dev/null || true
fi
modprobe tun 2>/dev/null || true
if [ ! -c /dev/net/tun ]; then
    echo "ERR: /dev/net/tun 不存在（可能是 OpenVZ/LXC 等容器型 VPS，不支持 tun），无法使用全局模式"
    exit 2
fi
sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
grep -qE '^net\.ipv4\.ip_forward *= *1' /etc/sysctl.d/99-hkp.conf 2>/dev/null || echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-hkp.conf

if ! sshd -T 2>/dev/null | grep -qiE '^permittunnel (yes|point-to-point)'; then
    if [ -d /etc/ssh/sshd_config.d ] && grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d' /etc/ssh/sshd_config; then
        echo 'PermitTunnel point-to-point' > /etc/ssh/sshd_config.d/99-hkp.conf
    else
        sed -i -E 's/^#?[[:space:]]*PermitTunnel.*/PermitTunnel point-to-point/' /etc/ssh/sshd_config
        grep -qE '^PermitTunnel' /etc/ssh/sshd_config || echo 'PermitTunnel point-to-point' >> /etc/ssh/sshd_config
    fi
    if sshd -t 2>/dev/null; then
        systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
        log "sshd 已允许 tun 转发（PermitTunnel point-to-point）"
    else
        echo "ERR: sshd 配置校验失败，未启用 PermitTunnel"
        err=1
    fi
else
    log "sshd 已允许 tun 转发"
fi

cat > /usr/local/sbin/hkp-vpn-peer <<'PEER'
#!/bin/bash
# 由 hkp.sh 生成：国内端 SSH 连上来后配置香港侧 tun5，并保持会话
TUN=tun5
i=0
until ip link show "$TUN" >/dev/null 2>&1; do
    sleep 1; i=$((i+1)); [ "$i" -gt 20 ] && exit 1
done
ip addr add 10.255.0.1/30 dev "$TUN" 2>/dev/null || true
ip link set "$TUN" up mtu 1400
while true; do sleep 3600; done
PEER
chmod +x /usr/local/sbin/hkp-vpn-peer

command -v iptables >/dev/null 2>&1 || {
    apt-get install -y -qq iptables </dev/null >/dev/null 2>&1 || dnf install -y -q iptables </dev/null >/dev/null 2>&1 || yum install -y -q iptables </dev/null >/dev/null 2>&1
}
cat > /usr/local/sbin/hkp-nat.sh <<'NAT'
#!/bin/bash
# 由 hkp.sh 生成：为 10.255.0.0/30 做出口 NAT 并放行转发
IFACE=$(ip -4 route show default | awk '{print $5; exit}')
[ -n "$IFACE" ] || exit 1
iptables -t nat -C POSTROUTING -s 10.255.0.0/30 -o "$IFACE" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -s 10.255.0.0/30 -o "$IFACE" -j MASQUERADE
iptables -C FORWARD -i tun5 -o "$IFACE" -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i tun5 -o "$IFACE" -j ACCEPT
iptables -C FORWARD -i "$IFACE" -o tun5 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
    iptables -I FORWARD 1 -i "$IFACE" -o tun5 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
NAT
chmod +x /usr/local/sbin/hkp-nat.sh
if /usr/local/sbin/hkp-nat.sh; then
    log "NAT / 转发规则已就绪（出口网卡 $(ip -4 route show default | awk '{print $5; exit}')）"
else
    echo "ERR: NAT 规则写入失败"
    err=1
fi

cat > /etc/systemd/system/hk-vpn-nat.service <<'UNIT'
[Unit]
Description=hkp NAT for VPN tunnel (10.255.0.0/30)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/hkp-nat.sh

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable hk-vpn-nat.service >/dev/null 2>&1 || true

if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    ufw route allow in on tun5 >/dev/null 2>&1 && log "ufw 已放行 tun5"
fi
if systemctl is-active --quiet firewalld 2>/dev/null; then
    firewall-cmd --permanent --add-masquerade >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 && log "firewalld 已开启 masquerade"
fi

[ "$err" = 0 ] && echo "HK_READY"
exit "$err"
HKSCRIPT
}

server_vpn_ready() {
    sshd -T 2>/dev/null | grep -qiE '^permittunnel (yes|point-to-point)' \
    && command -v iptables >/dev/null 2>&1 \
    && iptables -t nat -S POSTROUTING 2>/dev/null | grep -q '10.255.0.0/30' \
    && [ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null)" = "1" ]
}

server_install_vpn() {
    echo -e "${BLUE}━━━━━━━━━━ 全局出口（SSH VPN + NAT）━━━━━━━━━━━${NC}"
    info "将开启 IP 转发、写入 NAT 规则、允许 sshd 的 tun 转发（都可在 99 卸载）"
    local out
    if out="$(hk_vpn_setup_script | bash 2>&1)" && grep -q HK_READY <<<"$out"; then
        echo "$out"
        ok "全局出口已就绪：国内 VPS 选「全局模式」即可使用"
        log "server_install_vpn: ok"
    else
        echo "$out"
        fail "全局出口准备失败，见上面的 ERR 行"
        log "server_install_vpn: failed"
        return 1
    fi
}

server_remove_vpn() {
    # $1=quiet 时不询问（供 99 卸载调用）
    if [ "${1:-}" != "quiet" ]; then
        confirm "卸载全局出口？（停止 NAT、撤销 sshd 的 tun 转发许可；不影响 tinyproxy）(y/N): " || { info "已取消"; return 0; }
    fi
    systemctl disable --now hk-vpn-nat.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/hk-vpn-nat.service
    systemctl daemon-reload
    local IFACE
    IFACE="$(ip -4 route show default | awk '{print $5; exit}')"
    if command -v iptables >/dev/null 2>&1; then
        iptables -t nat -D POSTROUTING -s 10.255.0.0/30 -o "$IFACE" -j MASQUERADE 2>/dev/null || true
        iptables -D FORWARD -i tun5 -o "$IFACE" -j ACCEPT 2>/dev/null || true
        iptables -D FORWARD -i "$IFACE" -o tun5 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
    fi
    rm -f /etc/ssh/sshd_config.d/99-hkp.conf
    if grep -qE '^PermitTunnel point-to-point' /etc/ssh/sshd_config 2>/dev/null; then
        sed -i -E '/^PermitTunnel point-to-point/d' /etc/ssh/sshd_config
        sshd -t 2>/dev/null && { systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true; }
    fi
    rm -f /usr/local/sbin/hkp-vpn-peer /usr/local/sbin/hkp-nat.sh /etc/sysctl.d/99-hkp.conf /etc/modules-load.d/hkp.conf
    ok "已卸载全局出口"
    log "server_remove_vpn: done"
}
server_uninstall() {
    confirm "确定卸载？将停止 tinyproxy 并恢复安装前的配置 (y/N): " || { info "已取消"; return 0; }
    systemctl disable --now tinyproxy >/dev/null 2>&1 || true
    server_vpn_ready && server_remove_vpn quiet
    local bak
    bak="$(ls -t /etc/tinyproxy/tinyproxy.conf.bak.* 2>/dev/null | head -n1 || true)"
    if [ -n "$bak" ]; then
        cp "$bak" /etc/tinyproxy/tinyproxy.conf
        ok "已恢复配置：$bak"
    fi
    rm -f "$CONF_FILE"
    ok "已卸载代理配置（tinyproxy 软件包保留，可自行 apt remove tinyproxy）"
    log "server_uninstall: done"
}

server_start() {
    if ! command -v tinyproxy >/dev/null 2>&1; then
        fail "tinyproxy 尚未安装，请先执行「1. 安装 / 重装代理」"
        return 1
    fi
    if svc_active tinyproxy && port_listening "$HK_PROXY_PORT"; then
        ok "代理本来就在运行（127.0.0.1:${HK_PROXY_PORT}）"
        return 0
    fi
    systemctl start tinyproxy && sleep 1
    if svc_active tinyproxy && port_listening "$HK_PROXY_PORT"; then
        ok "tinyproxy 已启动，监听 127.0.0.1:${HK_PROXY_PORT}"
        log "server_start: ok"
    else
        fail "启动失败，请查看：systemctl status tinyproxy / journalctl -u tinyproxy -n 20"
        log "server_start: failed"
        return 1
    fi
}

server_stop() {
    if ! svc_active tinyproxy; then
        info "tinyproxy 本来就没在运行"
        return 0
    fi
    if systemctl stop tinyproxy; then
        ok "tinyproxy 已停止（仅暂停：配置、开机自启都保留，随时可选「2. 启动代理」恢复）"
        log "server_stop: ok"
    else
        fail "停止失败，请查看：systemctl status tinyproxy"
        log "server_stop: failed"
        return 1
    fi
}

show_server_menu() {
    show_banner
    server_status
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━ 功能选项 ━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "  1. ${YELLOW}安装 / 重装代理${NC} (tinyproxy，仅监听 127.0.0.1:${HK_PROXY_PORT}，应用级模式用)"
    echo -e "  2. ${YELLOW}启动代理${NC} (暂停后恢复)"
    echo -e "  3. ${YELLOW}停止代理${NC} (仅暂停，配置保留)"
    echo -e "  4. ${YELLOW}测试代理${NC} (经本机代理访问 Docker Hub / GitHub)"
    echo -e "  5. ${YELLOW}修改监听端口${NC} (当前: ${HK_PROXY_PORT})"
    echo -e "  6. ${YELLOW}安装 / 修复全局出口${NC} (sshd tun 转发 + NAT，全局模式用)"
    echo -e "  7. ${YELLOW}卸载全局出口${NC}"
    echo -e "  8. ${YELLOW}查看日志${NC} (最近 50 行)"
    echo -e "  9. ${YELLOW}切换本机角色${NC} (当前: 香港 VPS / 服务端)"
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "  0. ${RED}退出脚本${NC}"
    echo -e "  99. ${RED}卸载代理配置${NC} (含全局出口)"
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}


process_server_choice() {
    case "$1" in
        1) server_install ;;
        2) server_start ;;
        3) server_stop ;;
        4) server_test ;;
        5) server_change_port ;;
        6) server_install_vpn ;;
        7) server_remove_vpn ;;
        8) server_logs ;;
        9) switch_role ;;
        0) echo -e "${GREEN}感谢使用！${NC}"; exit 0 ;;
        99) server_uninstall ;;
        *) fail "无效选项：$1" ;;
    esac
}


# =====================================================================
#  二、客户端（国内 VPS）
# =====================================================================
ensure_key() {
    if [ ! -f "$KEY_FILE" ]; then
        mkdir -p /root/.ssh && chmod 700 /root/.ssh
        ssh-keygen -t ed25519 -N "" -f "$KEY_FILE" -C "hk-proxy" >/dev/null
        info "已生成密钥：$KEY_FILE"
    fi
}

ssh_to_hk() { # 用免密方式在国内 VPS 上执行一条命令
    ssh -p "$HK_SSH_PORT" -i "$KEY_FILE" -o BatchMode=yes -o ConnectTimeout=8 \
        -o StrictHostKeyChecking=accept-new "$HK_USER@$HK_HOST" "$@"
}

write_tunnel_unit() {
    local ssh_bin
    ssh_bin="$(command -v ssh)"
    cat > "$TUNNEL_UNIT" <<EOF
[Unit]
Description=SSH tunnel to HK VPS proxy (127.0.0.1:${LOCAL_PORT} -> HK:${HK_PROXY_PORT})
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=${ssh_bin} -N -p ${HK_SSH_PORT} -i ${KEY_FILE} -o BatchMode=yes -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -L 127.0.0.1:${LOCAL_PORT}:127.0.0.1:${HK_PROXY_PORT} ${HK_USER}@${HK_HOST}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable hk-proxy-tunnel >/dev/null 2>&1 || true
    systemctl restart hk-proxy-tunnel
}

docker_proxy_enabled() { [ -f "$DOCKER_DROPIN" ]; }
shell_proxy_enabled() { [ -f "$SHELL_PROFILE" ]; }

client_deploy() {
    local ans

    echo -e "${BLUE}━━━━━━━━━━━━━━ 部署 / 重配 SSH 隧道 ━━━━━━━━━━━━━━${NC}"
    # ---- 收集参数 ----
    read -r -p "香港 VPS 地址 (IP 或域名) [${HK_HOST}]: " ans
    HK_HOST="${ans:-$HK_HOST}"
    is_host "$HK_HOST" || { fail "地址格式不对：$HK_HOST"; return 1; }

    read -r -p "SSH 用户 [${HK_USER}]: " ans
    HK_USER="${ans:-$HK_USER}"
    is_user "$HK_USER" || { fail "用户名格式不对：$HK_USER"; return 1; }

    read -r -p "SSH 端口 [${HK_SSH_PORT}]: " ans
    HK_SSH_PORT="${ans:-$HK_SSH_PORT}"
    is_port "$HK_SSH_PORT" || { fail "端口无效：$HK_SSH_PORT"; return 1; }

    read -r -p "香港 tinyproxy 端口 [${HK_PROXY_PORT}]: " ans
    HK_PROXY_PORT="${ans:-$HK_PROXY_PORT}"
    is_port "$HK_PROXY_PORT" || { fail "端口无效：$HK_PROXY_PORT"; return 1; }

    read -r -p "本机隧道监听端口 [${LOCAL_PORT}]: " ans
    LOCAL_PORT="${ans:-$LOCAL_PORT}"
    is_port "$LOCAL_PORT" || { fail "端口无效：$LOCAL_PORT"; return 1; }
    save_config

    # ---- 密钥与免密 ----
    command -v ssh >/dev/null 2>&1 || { fail "缺少 ssh 客户端，请先安装 openssh-client / openssh-clients"; return 1; }
    ensure_key

    if ! ssh_to_hk true 2>/dev/null; then
        echo
        warn "还不能免密登录 ${HK_USER}@${HK_HOST}:${HK_SSH_PORT}"
        if command -v ssh-copy-id >/dev/null 2>&1; then
            if confirm "是否现在推送公钥到香港 VPS？（需要输入一次香港 VPS 密码）(Y/n): "; then
                ssh-copy-id -i "${KEY_FILE}.pub" -p "$HK_SSH_PORT" "${HK_USER}@${HK_HOST}" || true
            fi
        else
            echo "  请手动把下面这行公钥追加到香港 VPS 的 ~/.ssh/authorized_keys（权限 600）："
            echo -e "  ${CYAN}$(cat "${KEY_FILE}.pub")${NC}"
        fi
        if ! ssh_to_hk true 2>/dev/null; then
            echo
            echo "  如果不想用密码推送，也可在【国内 VPS】手动执行："
            echo -e "  ${CYAN}ssh-copy-id -i ${KEY_FILE}.pub -p ${HK_SSH_PORT} ${HK_USER}@${HK_HOST}${NC}"
            read -r -p "完成后按回车重试（Ctrl+C 退出）..." _
            if ! ssh_to_hk true 2>/dev/null; then
                fail "仍无法免密登录，已退出部署（配置已保存，可稍后重试）"
                return 1
            fi
        fi
    fi
    ok "免密登录正常"

    # ---- 写 systemd 隧道服务 ----
    if write_tunnel_unit; then
        sleep 2
        if svc_active hk-proxy-tunnel; then
            ok "隧道服务已启动：hk-proxy-tunnel（开机自启，断线 5 秒自动重连）"
            log "client_deploy: tunnel active ${HK_USER}@${HK_HOST} local ${LOCAL_PORT} -> ${HK_PROXY_PORT}"
        else
            fail "隧道服务未启动，日志："
            journalctl -u hk-proxy-tunnel -n 20 --no-pager 2>/dev/null || true
            return 1
        fi
    else
        fail "写入 ${TUNNEL_UNIT} 失败"
        return 1
    fi

    # ---- 经隧道验证 ----
    if ensure_curl; then
        local code
        code="$(curl -s -o /dev/null -m 12 -x "http://127.0.0.1:${LOCAL_PORT}" -w '%{http_code}' https://registry-1.docker.io/v2/ || true)"
        if [ "$code" = "401" ] || [ "$code" = "200" ]; then
            ok "经隧道访问 Docker Hub 成功（HTTP ${code}）"
        else
            warn "隧道在跑，但经代理访问 Docker Hub 失败（HTTP ${code:-无响应}）——请确认香港 VPS 上已执行「安装 / 重装代理」"
        fi
    fi

    # ---- 询问是否同时给 Docker 配代理 ----
    if docker_proxy_enabled; then
        ok "Docker 代理此前已启用（仍是 127.0.0.1:${LOCAL_PORT}，无需改动）"
    else
        if confirm "是否同时为 Docker 守护进程启用代理？(Y/n): "; then
            enable_docker_proxy
        fi
    fi
    echo
    info "下一步：选 6 做连通性测试，或直接 docker pull 试一下"
}

write_docker_dropin_file() {
    mkdir -p "$DOCKER_DROPIN_DIR"
    cat > "$DOCKER_DROPIN" <<EOF
[Service]
Environment="HTTP_PROXY=http://127.0.0.1:${LOCAL_PORT}"
Environment="HTTPS_PROXY=http://127.0.0.1:${LOCAL_PORT}"
Environment="NO_PROXY=localhost,127.0.0.1,::1"
EOF
}

write_shell_profile_file() {
    cat > "$SHELL_PROFILE" <<EOF
export http_proxy=http://127.0.0.1:${LOCAL_PORT}
export https_proxy=http://127.0.0.1:${LOCAL_PORT}
export no_proxy=localhost,127.0.0.1,::1
EOF
    chmod 644 "$SHELL_PROFILE"
}

docker_env_has_proxy() {
    systemctl show docker -p Environment 2>/dev/null | grep -qi "HTTP_PROXY=http://127.0.0.1:${LOCAL_PORT}"
}

enable_docker_proxy() {
    write_docker_dropin_file
    systemctl daemon-reload
    if command -v docker >/dev/null 2>&1 && systemctl list-unit-files docker.service >/dev/null 2>&1; then
        if confirm "已写入 Docker 代理配置。重启 docker 会短暂中断运行中的容器，现在重启？(Y/n): "; then
            if systemctl restart docker; then
                ok "docker 已重启，代理配置生效（docker info | grep -i proxy 可验证）"
                log "enable_docker_proxy: restarted docker"
            else
                fail "docker 重启失败，请查看：systemctl status docker"
                return 1
            fi
        else
            warn "配置已写入，但尚未重启 docker；不重启不生效（可选 5 → 重启 Docker）"
        fi
    else
        warn "未检测到 docker 服务，配置已写入，安装 docker 后重启即可生效"
    fi
}

disable_docker_proxy() {
    if [ ! -f "$DOCKER_DROPIN" ]; then
        info "Docker 代理本来就未启用"
        return 0
    fi
    rm -f "$DOCKER_DROPIN"
    systemctl daemon-reload
    if command -v docker >/dev/null 2>&1; then
        if confirm "重启 docker 会短暂中断运行中的容器，现在重启使配置生效？(Y/n): "; then
            systemctl restart docker && ok "docker 已重启，代理已关闭" || fail "docker 重启失败"
        else
            warn "配置已移除，但需重启 docker 才生效（可选 5 → 重启 Docker）"
        fi
    fi
    log "disable_docker_proxy: done"
}

show_tunnel_status() {
    local tun docker_state shell_state master vpn_state mode_text
    if svc_active hk-proxy-tunnel; then tun="${GREEN}● 运行中${NC}"; else tun="${RED}○ 未运行${NC}"; fi
    if docker_proxy_enabled; then docker_state="${GREEN}● 已启用${NC}"; else docker_state="${RED}○ 未启用${NC}"; fi
    if shell_proxy_enabled; then shell_state="${GREEN}● 已启用${NC}"; else shell_state="${RED}○ 未启用${NC}"; fi
    if [ "$MODE" = "global" ]; then
        mode_text="${CYAN}全局${NC} (VPN：所有程序自动走香港)"
    else
        mode_text="${CYAN}应用级${NC} (只给 Docker/Shell 设环境变量代理)"
    fi
    if vpn_is_up; then vpn_state="${GREEN}● 已连接 (默认路由 → ${VPN_TUN})${NC}"; else vpn_state="${RED}○ 未连接${NC}"; fi
    if [ "$MODE" = "global" ]; then
        if vpn_is_up; then master="${GREEN}● 已开启${NC}"; else master="${RED}○ 已关闭${NC}"; fi
    elif ! svc_active hk-proxy-tunnel; then
        master="${RED}○ 已关闭${NC}"
    elif docker_proxy_enabled || shell_proxy_enabled; then
        master="${GREEN}● 已开启${NC}"
    else
        master="${YELLOW}◐ 仅隧道运行${NC}"
    fi

    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━ 状态总览 ━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "  总开关   : ${master}"
    echo -e "  代理模式 : ${mode_text}"
    echo -e "  全局隧道 : ${vpn_state}"
    echo -e "  香港 VPS : ${CYAN}${HK_USER}@${HK_HOST:-未配置}${NC}:${HK_SSH_PORT:-22}   tinyproxy 端口: ${HK_PROXY_PORT}"
    echo -e "  应用级隧道: ${tun}  (本机 127.0.0.1:${LOCAL_PORT}  →  香港 127.0.0.1:${HK_PROXY_PORT})"
    echo -e "  Docker   : ${docker_state}        Shell 代理: ${shell_state}"
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}


tunnel_control_menu() {
    while true; do
        show_tunnel_status
        echo -e "  1. ${YELLOW}重启隧道${NC}"
        echo -e "  2. ${YELLOW}停止隧道${NC}"
        echo -e "  3. ${YELLOW}启动隧道${NC}"
        echo -e "  0. ${RED}返回${NC}"
        read -r -p "请输入选项: " c || return 0
        case "$c" in
            1) systemctl restart hk-proxy-tunnel && ok "已重启" || fail "重启失败，查看日志：journalctl -u hk-proxy-tunnel -n 20" ;;
            2) systemctl stop hk-proxy-tunnel && ok "已停止" || fail "停止失败" ;;
            3) systemctl start hk-proxy-tunnel && ok "已启动" || fail "启动失败，请先执行「一键部署 / 重配隧道」" ;;
            0) return 0 ;;
            *) fail "无效选项：$c" ;;
        esac
        echo
        read -r -p "${CYAN}按回车键继续...${NC}" _
    done
}

docker_menu() {
    while true; do
        echo -e "${BLUE}━━━━━━━━━━━━━━━━ Docker 代理开关 ━━━━━━━━━━━━━━━${NC}"
        if docker_proxy_enabled; then
            echo -e "  当前状态: ${GREEN}● 已启用${NC}  (http://127.0.0.1:${LOCAL_PORT})"
        else
            echo -e "  当前状态: ${RED}○ 未启用${NC}"
        fi
        echo -e "  1. ${YELLOW}启用代理${NC}"
        echo -e "  2. ${YELLOW}关闭代理${NC}"
        echo -e "  3. ${YELLOW}重启 Docker${NC}"
        echo -e "  0. ${RED}返回${NC}"
        read -r -p "请输入选项: " c || return 0
        case "$c" in
            1) enable_docker_proxy ;;
            2) disable_docker_proxy ;;
            3) confirm "重启 docker 会短暂中断运行中的容器，继续？(y/N): " && { systemctl restart docker && ok "已重启" || fail "重启失败"; } ;;
            0) return 0 ;;
            *) fail "无效选项：$c" ;;
        esac
        echo
        read -r -p "${CYAN}按回车键继续...${NC}" _
    done
}

client_test() {
    if [ "$MODE" = "global" ]; then global_test; return $?; fi
    local code

    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━ 连通性测试（应用级）━━━━━━━━━━━━━━━━${NC}"
    # 1) 本地监听
    if port_listening "$LOCAL_PORT"; then
        ok "1/3 本机端口 127.0.0.1:${LOCAL_PORT} 正在监听"
    else
        fail "1/3 本机端口 127.0.0.1:${LOCAL_PORT} 未监听 —— 隧道未运行：选 1「一键开启代理」或选 3「部署 / 重配隧道」"
        return 1
    fi

    # 2) 经隧道访问 Docker Hub
    if ! ensure_curl; then return 1; fi
    code="$(curl -s -o /dev/null -m 12 -x "http://127.0.0.1:${LOCAL_PORT}" -w '%{http_code}' https://registry-1.docker.io/v2/ || true)"
    if [ "$code" = "401" ] || [ "$code" = "200" ]; then
        ok "2/3 经隧道访问 Docker Hub 成功（HTTP ${code}）"
    else
        fail "2/3 经隧道访问 Docker Hub 失败（HTTP ${code:-无响应}）"
        echo "     排查：香港 VPS 上 tinyproxy 是否运行 / 端口是否为 ${HK_PROXY_PORT}"
        return 1
    fi

    # 3) Docker 守护进程里的代理环境变量
    if ! command -v docker >/dev/null 2>&1; then
        warn "3/3 未安装 docker，跳过 Docker 代理检查"
    elif docker_proxy_enabled; then
        if systemctl show docker -p Environment 2>/dev/null | grep -qi "HTTP_PROXY=http://127.0.0.1:${LOCAL_PORT}"; then
            ok "3/3 Docker 守护进程已带代理环境变量（docker info | grep -i proxy 可复查）"
        else
            warn "3/3 配置文件存在，但 Docker 进程里还没看到代理变量 —— 选 5 重启 Docker 后生效"
        fi
    else
        warn "3/3 Docker 代理未启用（可到选项 5 开启；或切换到全局模式）"
    fi
}

# ---------- 一键开启 / 一键关闭（日常用这个） ----------
app_on() {
    echo -e "${BLUE}━━━━━━━━━━━━━━━━ 一键开启代理 ━━━━━━━━━━━━━━━━${NC}"

    # 0) 必须先部署过隧道
    if [ -z "$HK_HOST" ] || [ ! -f "$TUNNEL_UNIT" ]; then
        fail "尚未部署隧道，请先执行「3. 部署 / 重配隧道」"
        return 1
    fi

    # 1) 启动隧道
    if svc_active hk-proxy-tunnel; then
        ok "[1/3] 隧道服务已在运行"
    else
        if systemctl start hk-proxy-tunnel; then
            ok "[1/3] 已启动隧道服务 hk-proxy-tunnel"
        else
            fail "[1/3] 隧道启动失败，日志："
            journalctl -u hk-proxy-tunnel -n 20 --no-pager 2>/dev/null || true
            return 1
        fi
        sleep 2
    fi
    if ! svc_active hk-proxy-tunnel; then
        fail "[1/3] 隧道进程没有起来，日志："
        journalctl -u hk-proxy-tunnel -n 20 --no-pager 2>/dev/null || true
        return 1
    fi

    # 2) Docker 代理
    if command -v docker >/dev/null 2>&1; then
        local need_restart=0
        if [ ! -f "$DOCKER_DROPIN" ]; then
            write_docker_dropin_file
            systemctl daemon-reload
            ok "[2/3] 已写入 Docker 代理配置"
            need_restart=1
        fi
        if ! docker_env_has_proxy; then
            need_restart=1
        fi
        if [ "$need_restart" = "1" ]; then
            if confirm "Docker 需要重启一次才能走代理（会短暂中断运行中的容器），现在重启？(Y/n): "; then
                if systemctl restart docker; then
                    ok "[2/3] Docker 已重启，代理生效"
                else
                    fail "[2/3] Docker 重启失败，请查看：systemctl status docker"
                fi
            else
                warn "[2/3] 已跳过重启：Docker 代理暂未生效（可稍后到「5. Docker 代理开关」里重启）"
            fi
        else
            ok "[2/3] Docker 代理已就绪"
        fi
    else
        warn "[2/3] 未检测到 docker，跳过 Docker 代理（其他下载仍可走 Shell 代理）"
    fi

    # 3) Shell 代理
    if [ -f "$SHELL_PROFILE" ]; then
        ok "[3/3] Shell 代理已就绪"
    else
        write_shell_profile_file
        ok "[3/3] 已启用 Shell 代理（新登录的终端自动生效；当前终端执行 source ${SHELL_PROFILE} 立即生效）"
    fi

    # 4) 连通性验证
    if ensure_curl; then
        local code
        code="$(curl -s -o /dev/null -m 12 -x "http://127.0.0.1:${LOCAL_PORT}" -w '%{http_code}' https://registry-1.docker.io/v2/ || true)"
        if [ "$code" = "401" ] || [ "$code" = "200" ]; then
            ok "经隧道访问 Docker Hub 成功（HTTP ${code}）"
        else
            fail "经隧道访问 Docker Hub 失败（HTTP ${code:-无响应}）——检查香港 VPS 的 tinyproxy 是否在运行（香港端选 2 启动）"
            log "master_on: test failed code=$code"
            return 1
        fi
    fi
    log "master_on: done"
}

app_off() {
    echo -e "${BLUE}━━━━━━━━━━━━━━━━ 一键关闭代理 ━━━━━━━━━━━━━━━━${NC}"

    # 1) 停隧道
    if svc_active hk-proxy-tunnel; then
        if systemctl stop hk-proxy-tunnel; then
            ok "[1/3] 已停止隧道服务（配置保留，随时可再开启）"
        else
            fail "[1/3] 停止隧道失败，请查看：systemctl status hk-proxy-tunnel"
            return 1
        fi
    else
        info "[1/3] 隧道本来就没在运行"
    fi

    # 2) Docker 恢复直连
    if [ -f "$DOCKER_DROPIN" ]; then
        rm -f "$DOCKER_DROPIN"
        systemctl daemon-reload
        if command -v docker >/dev/null 2>&1; then
            if confirm "[2/3] 已移除 Docker 代理配置，需要重启 Docker 恢复直连（会短暂中断运行中的容器），现在重启？(Y/n): "; then
                if systemctl restart docker; then
                    ok "[2/3] Docker 已重启，恢复直连"
                else
                    fail "[2/3] Docker 重启失败，请查看：systemctl status docker"
                fi
            else
                warn "[2/3] 配置已移除但未重启 Docker：旧进程仍会尝试走代理，请稍后手动执行 systemctl restart docker"
            fi
        else
            ok "[2/3] 已移除 Docker 代理配置"
        fi
    else
        info "[2/3] Docker 代理本来就没启用（Docker 保持直连）"
    fi

    # 3) Shell 代理
    if [ -f "$SHELL_PROFILE" ]; then
        rm -f "$SHELL_PROFILE"
        ok "[3/3] 已关闭 Shell 代理"
    else
        info "[3/3] Shell 代理本来就没开启"
    fi

    # 4) 复查端口
    sleep 1
    if port_listening "$LOCAL_PORT"; then
        warn "本机端口 ${LOCAL_PORT} 仍在监听（可能是手动开的进程或隧道刚停，稍等几秒再看）"
    else
        ok "本机端口 ${LOCAL_PORT} 已释放，新的下载请求将直接走本地网络"
    fi
    echo
    info "提示：已经打开的旧终端如果之前 export 过代理变量，请执行 unset http_proxy https_proxy 或重新登录"
    info "这是一次「暂停」不是卸载：下次选「1. 一键开启代理」即可恢复；要彻底清理请选 99"
    log "master_off: done"
}

# ---------- 全局模式（VPN）：所有流量自动走香港，无需任何环境变量 ----------
vpn_is_up() { ip -4 route show 0.0.0.0/1 2>/dev/null | grep -q "$VPN_TUN"; }

ensure_ssh_ready() {
    [ -n "$HK_HOST" ] || { fail "尚未配置香港 VPS，请先执行「3. 部署 / 重配隧道」填好香港地址"; return 1; }
    command -v ssh >/dev/null 2>&1 || { fail "缺少 ssh 客户端，请先安装 openssh-client"; return 1; }
    ensure_key
    if ssh_to_hk true 2>/dev/null; then return 0; fi
    warn "还不能免密登录 ${HK_USER}@${HK_HOST}:${HK_SSH_PORT}"
    if command -v ssh-copy-id >/dev/null 2>&1; then
        if confirm "是否现在推送公钥到香港 VPS？（需要输入一次香港 VPS 密码）(Y/n): "; then
            ssh-copy-id -i "${KEY_FILE}.pub" -p "$HK_SSH_PORT" "${HK_USER}@${HK_HOST}" || true
        fi
    else
        echo -e "  请把下面这行公钥追加到香港 VPS 的 ~/.ssh/authorized_keys（权限 600）："
        echo -e "  ${CYAN}$(cat "${KEY_FILE}.pub")${NC}"
        read -r -p "完成后按回车重试（Ctrl+C 退出）..." _
    fi
    ssh_to_hk true 2>/dev/null
}

update_chnroute() {
    local tmp
    info "正在通过香港 VPS 下载国内 IP 段表（chnroutes，约 3800 条）..."
    tmp="$(mktemp)"
    if ssh_to_hk "curl -fsSL -m 60 '$CHN_URL'" > "$tmp" 2>/dev/null \
       && [ "$(grep -cE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' "$tmp")" -gt 1000 ]; then
        grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' "$tmp" > "$CHNROUTE"
        rm -f "$tmp"
        ok "国内路由表已更新：$(wc -l < "$CHNROUTE") 条（这些 IP 直连，其余走香港）"
        log "update_chnroute: ok"
        return 0
    fi
    rm -f "$tmp"
    fail "国内路由表下载失败（香港 VPS 能否访问 GitHub？）"
    log "update_chnroute: failed"
    return 1
}

ensure_chnroute() {
    if [ -s "$CHNROUTE" ] && [ -z "$(find "$CHNROUTE" -mtime +7 2>/dev/null)" ]; then
        ok "国内路由表可用（7 天内更新，共 $(wc -l < "$CHNROUTE") 条）"
        return 0
    fi
    update_chnroute || warn "没有国内路由表也能用，但国内站点也会绕道香港、速度变慢"
}

write_vpn_files() {
    mkdir -p "$CONF_DIR"

    cat > "$VPN_UP" <<'EOF'
#!/bin/bash
# 由 hkp.sh 生成：SSH 隧道建立后，把本机默认路由切到 __VPN_TUN__（国内 IP 段保持直连）
source /etc/hk-proxy/config 2>/dev/null
TUN=__VPN_TUN__; LOCAL=__VPN_LOCAL__; REMOTE=__VPN_REMOTE__
CHN=__CHNROUTE__
hlog() { echo "$(date '+%Y-%m-%d %H:%M:%S') vpn-up: $*" >> /var/log/hk-proxy.log; }

i=0
until ip link show "$TUN" >/dev/null 2>&1; do
    sleep 0.5; i=$((i+1)); [ "$i" -gt 40 ] && { hlog "没有出现 $TUN"; exit 1; }
done
GW=$(ip -4 route show default | awk '{print $3; exit}')
DEV=$(ip -4 route show default | awk '{print $5; exit}')
[ -n "$GW" ] && [ -n "$DEV" ] || { hlog "找不到默认网关"; exit 1; }

ip addr add "$LOCAL/30" dev "$TUN" 2>/dev/null || true
ip link set "$TUN" up mtu 1400
# 去香港 VPS 的 SSH 连接本身必须继续走物理网卡
HK_IP=$(getent hosts "${HK_HOST:-}" | awk '{print $1; exit}')
[ -n "$HK_IP" ] && ip route replace "$HK_IP/32" via "$GW" dev "$DEV"
for i in 1 2 3 4 5 6; do ping -c1 -W1 "$REMOTE" >/dev/null 2>&1 && break; sleep 1; done

# 远程 SSH 进本机用的端口：回包继续直连，避免开启后把自己锁在外面
SSHD_PORT=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}')
ip rule del pref 80 2>/dev/null; ip route flush table 100 2>/dev/null
if [ -n "$SSHD_PORT" ]; then
    ip route add default via "$GW" dev "$DEV" table 100 2>/dev/null
    ip rule add pref 80 sport "$SSHD_PORT" lookup 100 2>/dev/null || hlog "内核不支持 sport 规则(需 4.17+)"
fi

# 国内 IP 段 + 本机直连网段 + 私有地址 -> 直连（表 101）
ip rule del pref 90 2>/dev/null; ip route flush table 101 2>/dev/null
: > /run/hkp-chnroute.ip
ip -4 route show scope link proto kernel | awk '{print $1" "$3}' | while read -r net dev; do
    [ "$net" = "default" ] || echo "add $net dev $dev table 101" >> /run/hkp-chnroute.ip
done
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16; do
    echo "add $net via $GW dev $DEV table 101" >> /run/hkp-chnroute.ip
done
if [ -s "$CHN" ]; then
    while read -r cidr; do [ -n "$cidr" ] && echo "add $cidr via $GW dev $DEV table 101" >> /run/hkp-chnroute.ip; done < "$CHN"
fi
ip -force -batch /run/hkp-chnroute.ip >/dev/null 2>&1
ip rule add pref 90 lookup 101

# 其余流量全部走隧道（两条 /1 覆盖原默认路由）
ip route replace 0.0.0.0/1 via "$REMOTE" dev "$TUN"
ip route replace 128.0.0.0/1 via "$REMOTE" dev "$TUN"

# DNS：走境外，避免被污染
[ -e /run/hkp-resolv.bak ] || cp -P /etc/resolv.conf /run/hkp-resolv.bak 2>/dev/null
rm -f /etc/resolv.conf
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
hlog "全局路由已生效（默认路由 -> $TUN，国内 IP 直连）"
EOF

    cat > "$VPN_DOWN" <<'EOF'
#!/bin/bash
# 由 hkp.sh 生成：撤销全局路由、恢复 DNS
source /etc/hk-proxy/config 2>/dev/null
TUN=__VPN_TUN__; REMOTE=__VPN_REMOTE__
hlog() { echo "$(date '+%Y-%m-%d %H:%M:%S') vpn-down: $*" >> /var/log/hk-proxy.log; }
HK_IP=$(getent hosts "${HK_HOST:-}" 2>/dev/null | awk '{print $1; exit}')
ip route del 0.0.0.0/1 via "$REMOTE" dev "$TUN" 2>/dev/null
ip route del 128.0.0.0/1 via "$REMOTE" dev "$TUN" 2>/dev/null
ip rule del pref 90 2>/dev/null; ip route flush table 101 2>/dev/null
ip rule del pref 80 2>/dev/null; ip route flush table 100 2>/dev/null
[ -n "$HK_IP" ] && ip route del "$HK_IP/32" 2>/dev/null
if [ -e /run/hkp-resolv.bak ]; then
    rm -f /etc/resolv.conf
    cp -P /run/hkp-resolv.bak /etc/resolv.conf
    rm -f /run/hkp-resolv.bak
fi
hlog "全局路由已撤销，恢复直连"
EOF

    sed -i -e "s|__VPN_TUN__|$VPN_TUN|g" -e "s|__VPN_LOCAL__|$VPN_LOCAL|g" -e "s|__VPN_REMOTE__|$VPN_REMOTE|g" \
           -e "s|__CHNROUTE__|$CHNROUTE|g" "$VPN_UP" "$VPN_DOWN"
    chmod 755 "$VPN_UP" "$VPN_DOWN"

    cat > "$VPN_UNIT" <<EOF
[Unit]
Description=Global VPN over SSH to HK VPS (${HK_USER}@${HK_HOST})
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$(command -v ssh) -o Tunnel=point-to-point -w 5:5 -p ${HK_SSH_PORT} -i ${KEY_FILE} -o BatchMode=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=accept-new -o PermitLocalCommand=yes -o LocalCommand=${VPN_UP} ${HK_USER}@${HK_HOST} /usr/local/sbin/hkp-vpn-peer
ExecStopPost=${VPN_DOWN}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
}

global_on() {
    echo -e "${BLUE}━━━━━━━━━━━━ 一键开启（全局模式）━━━━━━━━━━━━${NC}"
    ensure_ssh_ready || return 1

    info "[1/4] 准备香港 VPS 全局出口（sshd tun 转发 + NAT，幂等）..."
    local out
    if out="$(hk_vpn_setup_script | ssh_to_hk bash -s 2>&1)" && grep -q HK_READY <<<"$out"; then
        ok "[1/4] 香港端就绪"
    else
        echo "$out"
        fail "[1/4] 香港端准备失败，见上面的 ERR 行"
        return 1
    fi

    if [ ! -c /dev/net/tun ]; then modprobe tun 2>/dev/null; fi
    if [ ! -c /dev/net/tun ]; then
        fail "[2/4] 本机没有 /dev/net/tun（容器型 VPS 不支持全局模式），可切到「应用级」模式"
        return 1
    fi
    ok "[2/4] 本机 tun 设备可用"

    info "[3/4] 准备国内 IP 段路由表"
    ensure_chnroute

    info "[4/4] 写入配置并启动隧道 hk-vpn ..."
    write_vpn_files
    systemctl restart hk-vpn
    local i
    for i in $(seq 1 30); do
        vpn_is_up && break
        sleep 1
    done
    if ! vpn_is_up; then
        fail "[4/4] 隧道 30 秒内没有建立，日志："
        journalctl -u hk-vpn -n 20 --no-pager 2>/dev/null || true
        systemctl stop hk-vpn >/dev/null 2>&1
        return 1
    fi
    ok "[4/4] 默认路由已切换到 ${VPN_TUN}（国内 IP 段直连）"

    # 出口 IP 核对
    if ensure_curl; then
        local ipout hkip
        ipout="$(env -u http_proxy -u https_proxy curl -s -m 10 https://ipinfo.io/ip || true)"
        hkip="$(ssh_to_hk "curl -s -m 8 https://ipinfo.io/ip" 2>/dev/null || true)"
        if [ -n "$ipout" ] && [ -n "$hkip" ] && [ "$ipout" = "$hkip" ]; then
            ok "出口 IP ${ipout} = 香港公网 IP，所有流量已从香港出去"
        elif [ -n "$ipout" ]; then
            warn "出口 IP ${ipout}（香港公网 IP：${hkip:-未知}）"
        else
            warn "出口 IP 查询失败（ipinfo.io 不可达），可用选项 6 复测"
        fi
    fi

    # 全局模式下不再需要应用级的环境变量代理
    local keep_tunnel=0
    if [ -f "$DOCKER_DROPIN" ]; then
        rm -f "$DOCKER_DROPIN"
        systemctl daemon-reload
        if command -v docker >/dev/null 2>&1; then
            if confirm "Docker 还带着旧的环境变量代理，重启 Docker 让它改走全局路由？(Y/n): "; then
                systemctl restart docker && ok "Docker 已重启，容器内流量现在自动走香港" || fail "Docker 重启失败，请查看：systemctl status docker"
            else
                warn "Docker 仍使用旧的 7890 代理，直到下次重启"
                keep_tunnel=1
            fi
        fi
    fi
    rm -f "$SHELL_PROFILE"
    if [ "$keep_tunnel" = "0" ]; then
        svc_active hk-proxy-tunnel && systemctl stop hk-proxy-tunnel
    fi
    info "当前这个终端如果之前 export 过代理变量，可执行 unset http_proxy https_proxy（全局模式不依赖它们）"
    log "global_on: done"
}

global_off() {
    echo -e "${BLUE}━━━━━━━━━━━━ 一键关闭（全局模式）━━━━━━━━━━━━${NC}"
    systemctl stop hk-vpn >/dev/null 2>&1
    sleep 1
    if vpn_is_up; then
        [ -x "$VPN_DOWN" ] && "$VPN_DOWN"
    fi
    if vpn_is_up; then
        fail "默认路由仍指向 ${VPN_TUN}，请手动执行：$VPN_DOWN"
        return 1
    fi
    ok "隧道已断开，默认路由已恢复直连，DNS 已恢复"
    log "global_off: done"
}

global_test() {
    echo -e "${BLUE}━━━━━━━━━━ 连通性测试（全局模式）━━━━━━━━━━━━${NC}"
    if vpn_is_up; then ok "1/3 默认路由已走 ${VPN_TUN}"; else fail "1/3 默认路由没有走 VPN：隧道未连接，请选 1 开启或选 8 看日志"; return 1; fi
    if ping -c1 -W2 "$VPN_REMOTE" >/dev/null 2>&1; then ok "2/3 隧道对端 ${VPN_REMOTE} 可达"; else fail "2/3 ping 不通对端 ${VPN_REMOTE}，请选 1 重新开启"; return 1; fi
    ensure_curl || return 1
    local ipout hkip
    ipout="$(env -u http_proxy -u https_proxy curl -s -m 10 https://ipinfo.io/ip || true)"
    hkip="$(ssh_to_hk "curl -s -m 8 https://ipinfo.io/ip" 2>/dev/null || true)"
    if [ -n "$ipout" ] && [ -n "$hkip" ] && [ "$ipout" = "$hkip" ]; then
        ok "3/3 出口 IP ${ipout} = 香港公网 IP，全局生效"
    elif [ -n "$ipout" ]; then
        warn "3/3 出口 IP ${ipout}（香港公网 IP：${hkip:-未知}），两者不一致请检查策略路由"
    else
        fail "3/3 无法访问 ipinfo.io"
    fi
    if [ -s "$CHNROUTE" ]; then info "国内 IP 段 $(wc -l < "$CHNROUTE") 条走直连"; else warn "没有国内路由表，国内站点也会绕道香港"; fi
}

# ---------- 一键开启 / 一键关闭（总入口：按 MODE 分派） ----------
master_on() {
    if [ "$MODE" = "global" ]; then global_on; else app_on; fi
}

master_off() {
    if svc_active hk-vpn || vpn_is_up; then global_off; fi
    if svc_active hk-proxy-tunnel || [ -f "$DOCKER_DROPIN" ] || [ -f "$SHELL_PROFILE" ]; then app_off; fi
    if ! svc_active hk-vpn && ! vpn_is_up && ! svc_active hk-proxy-tunnel \
       && [ ! -f "$DOCKER_DROPIN" ] && [ ! -f "$SHELL_PROFILE" ]; then
        info "代理本来就没有开启"
    fi
}

switch_mode() {
    local new
    if [ "$MODE" = "global" ]; then new="app"; else new="global"; fi
    if [ "$MODE" = "global" ]; then
        warn "全局：所有程序（含容器、UDP）自动走香港，国内 IP 直连，不需要环境变量"
        info "应用级：只给 Docker 和 Shell 设 http_proxy，其它程序不经过代理"
    else
        warn "应用级：只给 Docker 和 Shell 设 http_proxy，其它程序不经过代理"
        info "全局：所有程序（含容器、UDP）自动走香港，国内 IP 直连，不需要环境变量"
    fi
    confirm "切换到「${new}」模式？已开启的代理会先关闭 (y/N): " || return 0
    master_off
    MODE="$new"
    save_config
    ok "已切换为「${MODE}」模式，按 1 开启"
}

shell_proxy_toggle() {
    if [ -f "$SHELL_PROFILE" ]; then
        echo -e "当前 ${CYAN}${SHELL_PROFILE}${NC} 内容："
        cat "$SHELL_PROFILE"
        echo
        if confirm "要移除它（关闭所有登录 shell 的代理）吗？(y/N): "; then
            rm -f "$SHELL_PROFILE"
            ok "已移除（已打开的终端需重新登录或 unset http_proxy https_proxy 才恢复直连）"
        fi
    else
        write_shell_profile_file
        ok "已写入 ${SHELL_PROFILE}"
        info "新登录的 shell（含新 SSH 会话）自动生效；当前终端立即生效请执行：source ${SHELL_PROFILE}"
    fi
}

client_pull_test() {
    if ! command -v docker >/dev/null 2>&1; then
        fail "未安装 docker"
        return 1
    fi
    local img
    read -r -p "要拉取的镜像 [hello-world]: " img
    img="${img:-hello-world}"
    info "拉取 ${img} ...（若本机已有缓存可先 docker rmi 再测）"
    if docker pull "$img"; then
        ok "docker pull ${img} 成功"
        log "client_pull_test: pull $img ok"
    else
        fail "docker pull ${img} 失败（看上面的报错；先确认选项 6 连通性测试前两步是否全绿）"
        log "client_pull_test: pull $img failed"
    fi
}

client_logs() {
    echo -e "${BLUE}----- hk-vpn（全局隧道）-----${NC}"
    journalctl -u hk-vpn -n 50 --no-pager 2>/dev/null || true
    echo -e "${BLUE}----- hk-proxy-tunnel（应用级隧道）-----${NC}"
    journalctl -u hk-proxy-tunnel -n 50 --no-pager 2>/dev/null || true
    if [ -f "$LOG_FILE" ]; then
        echo -e "${BLUE}----- ${LOG_FILE} (末尾 20 行) -----${NC}"
        tail -n 20 "$LOG_FILE"
    fi
}

client_uninstall() {
    confirm "确定卸载？将停止并删除隧道服务、关闭 Docker 代理和 Shell 代理 (y/N): " || { info "已取消"; return 0; }
    systemctl disable --now hk-vpn >/dev/null 2>&1 || true
    [ -x "$VPN_DOWN" ] && "$VPN_DOWN"
    rm -f "$VPN_UNIT" "$VPN_UP" "$VPN_DOWN"
    systemctl disable --now hk-proxy-tunnel >/dev/null 2>&1 || true
    rm -f "$TUNNEL_UNIT"
    systemctl daemon-reload

    if [ -f "$DOCKER_DROPIN" ]; then
        rm -f "$DOCKER_DROPIN"
        systemctl daemon-reload
        if command -v docker >/dev/null 2>&1; then
            systemctl restart docker >/dev/null 2>&1 || warn "docker 重启失败，请手动检查"
        fi
    fi
    rm -f "$SHELL_PROFILE"
    rm -f "$CONF_FILE"
    ok "已卸载（密钥 ${KEY_FILE} 保留；香港 VPS 上的 tinyproxy 需另行处理）"
    log "client_uninstall: done"
}

show_client_menu() {
    show_banner
    show_tunnel_status
    local cur
    if [ "$MODE" = "global" ]; then cur="全局"; else cur="应用级"; fi
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━ 功能选项 ━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "  1. ${GREEN}一键开启代理${NC} (当前模式: ${cur})"
    echo -e "  2. ${RED}一键关闭代理${NC} (停隧道 + 恢复直连，配置保留)"
    echo -e "  3. ${YELLOW}部署 / 重配隧道${NC} (填香港 VPS 信息；应用级模式用，香港 VPS: ${HK_HOST:-未配置})"
    echo -e "  4. ${YELLOW}应用级隧道控制${NC} (启动 / 停止 / 重启 7890 隧道)"
    echo -e "  5. ${YELLOW}Docker 代理开关${NC} (应用级用，当前: $(docker_proxy_enabled && echo '已启用' || echo '未启用'))"
    echo -e "  6. ${YELLOW}连通性测试${NC}"
    echo -e "  7. ${YELLOW}Shell 代理开关${NC} (应用级用，当前: $(shell_proxy_enabled && echo '已启用' || echo '未启用'))"
    echo -e "  8. ${YELLOW}查看隧道日志${NC}"
    echo -e "  9. ${YELLOW}测试拉取镜像${NC} (docker pull)"
    echo -e "  10. ${YELLOW}切换代理模式${NC} (全局 ⇄ 应用级，当前: ${cur})"
    echo -e "  11. ${YELLOW}更新国内路由表${NC} (全局模式：国内 IP 直连用)"
    echo -e "  12. ${YELLOW}切换本机角色${NC} (当前: 国内 VPS / 客户端)"
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "  0. ${RED}退出脚本${NC}"
    echo -e "  99. ${RED}卸载代理配置${NC}"
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}


process_client_choice() {
    case "$1" in
        1) master_on ;;
        2) master_off ;;
        3) client_deploy ;;
        4) tunnel_control_menu ;;
        5) docker_menu ;;
        6) client_test ;;
        7) shell_proxy_toggle ;;
        8) client_logs ;;
        9) client_pull_test ;;
        10) switch_mode ;;
        11) update_chnroute ;;
        12) switch_role ;;
        0) echo -e "${GREEN}感谢使用！${NC}"; exit 0 ;;
        99) client_uninstall ;;
        *) fail "无效选项：$1" ;;
    esac
}


# =====================================================================
#  三、角色选择与主循环
# =====================================================================
switch_role() {
    if confirm "确定切换本机角色？（只改菜单，不会自动安装/卸载已有配置）(y/N): "; then
        if [ "$ROLE" = "server" ]; then ROLE="client"; else ROLE="server"; fi
        save_config
        ok "已切换为：$([ "$ROLE" = "server" ] && echo '香港 VPS（服务端）' || echo '国内 VPS（客户端）')"
    fi
}

choose_role() {
    echo -e "${BLUE}━━━━━━━━━━━━ 首次使用：请选择本机角色 ━━━━━━━━━━━━${NC}"
    echo -e "  1. ${YELLOW}香港 VPS（服务端）${NC}  安装 tinyproxy，只监听 127.0.0.1:${HK_PROXY_PORT}"
    echo -e "  2. ${YELLOW}国内 VPS（客户端）${NC}  建 SSH 隧道到香港 VPS，并让下载走香港"
    echo -e "  0. ${RED}退出${NC}"
    local r
    read -r -p "请输入选项: " r || exit 0
    case "$r" in
        1) ROLE="server"; save_config; ok "已设置为：香港 VPS（服务端）" ;;
        2) ROLE="client"; save_config; ok "已设置为：国内 VPS（客户端）" ;;
        0) exit 0 ;;
        *) fail "无效选项" ; return 1 ;;
    esac
}

main() {
    if [ "$(id -u)" -ne 0 ]; then
        echo -e "${RED}[ERROR] 请用 root 运行：sudo bash $0${NC}"
        exit 1
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        echo -e "${RED}[ERROR] 需要 systemd（未找到 systemctl）${NC}"
        exit 1
    fi

    load_config
    if [ -z "$ROLE" ]; then
        until choose_role; do :; done
    fi

    log "menu start role=$ROLE"
    local choice
    while true; do
        echo
        if [ "$ROLE" = "server" ]; then
            show_server_menu
            read -r -p "请输入选项: " choice || { echo; break; }
            process_server_choice "$choice"
        else
            show_client_menu
            read -r -p "请输入选项: " choice || { echo; break; }
            process_client_choice "$choice"
        fi
        echo
        read -r -p "${CYAN}按回车键返回主菜单...${NC}" _
    done
}

main "$@"
