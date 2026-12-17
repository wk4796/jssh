#!/usr/bin/env bash
# =====================================================================
#  hkp.sh — 国内 VPS ⇄ 香港 VPS 下载代理（交互式菜单，仿 bf.sh 风格）
#
#  香港 VPS（服务端）：tinyproxy 只监听 127.0.0.1:8888
#  国内 VPS（客户端）：systemd 常驻 SSH 隧道 127.0.0.1:7890 -> 香港 127.0.0.1:8888
#                      Docker 守护进程 / Shell 经该隧道下载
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

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'

# ---------- 全局配置（由 /etc/hk-proxy/config 加载/保存） ----------
ROLE=""            # server=香港VPS  client=国内VPS
HK_HOST=""         # 香港 VPS 地址（客户端用）
HK_USER="root"
HK_SSH_PORT="22"
LOCAL_PORT="7890"  # 国内本机隧道监听端口
HK_PROXY_PORT="8888" # 香港 tinyproxy 端口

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

server_uninstall() {
    confirm "确定卸载？将停止 tinyproxy 并恢复安装前的配置 (y/N): " || { info "已取消"; return 0; }
    systemctl disable --now tinyproxy >/dev/null 2>&1 || true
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

show_server_menu() {
    show_banner
    server_status
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━ 功能选项 ━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "  1. ${YELLOW}安装 / 重装代理${NC} (tinyproxy，仅监听 127.0.0.1:${HK_PROXY_PORT})"
    echo -e "  2. ${YELLOW}测试代理${NC} (经本机代理访问 Docker Hub / GitHub)"
    echo -e "  3. ${YELLOW}修改监听端口${NC} (当前: ${HK_PROXY_PORT})"
    echo -e "  4. ${YELLOW}查看日志${NC} (最近 50 行)"
    echo -e "  8. ${YELLOW}切换本机角色${NC} (当前: 香港 VPS / 服务端)"
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "  0. ${RED}退出脚本${NC}"
    echo -e "  99. ${RED}卸载代理配置${NC}"
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}

process_server_choice() {
    case "$1" in
        1) server_install ;;
        2) server_test ;;
        3) server_change_port ;;
        4) server_logs ;;
        8) switch_role ;;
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
    info "下一步：选择 4 做连通性测试，或直接 docker pull 试一下"
}

enable_docker_proxy() {
    mkdir -p "$DOCKER_DROPIN_DIR"
    cat > "$DOCKER_DROPIN" <<EOF
[Service]
Environment="HTTP_PROXY=http://127.0.0.1:${LOCAL_PORT}"
Environment="HTTPS_PROXY=http://127.0.0.1:${LOCAL_PORT}"
Environment="NO_PROXY=localhost,127.0.0.1,::1"
EOF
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
            warn "配置已写入，但尚未重启 docker；不重启不生效（可选 3 → 重启 Docker）"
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
            warn "配置已移除，但需重启 docker 才生效（可选 3 → 重启 Docker）"
        fi
    fi
    log "disable_docker_proxy: done"
}

show_tunnel_status() {
    local tun="○ 未运行" docker_state shell_state
    if svc_active hk-proxy-tunnel; then
        tun="${GREEN}● 运行中${NC}"
    else
        tun="${RED}○ 未运行${NC}"
    fi
    if docker_proxy_enabled; then docker_state="${GREEN}● 已启用${NC}"; else docker_state="${RED}○ 未启用${NC}"; fi
    if shell_proxy_enabled; then shell_state="${GREEN}● 已启用${NC}"; else shell_state="${RED}○ 未启用${NC}"; fi

    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━ 状态总览 ━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "  香港 VPS : ${CYAN}${HK_USER}@${HK_HOST:-未配置}${NC}:${HK_SSH_PORT:-22}   tinyproxy 端口: ${HK_PROXY_PORT}"
    echo -e "  隧道     : ${tun}   (本机 127.0.0.1:${LOCAL_PORT}  →  香港 127.0.0.1:${HK_PROXY_PORT})"
    echo -e "  Docker   : ${docker_state}        Shell 代理: ${shell_state}"
    echo -e "  本地监听 : $(port_listening "$LOCAL_PORT" && echo -e "${GREEN}${LOCAL_PORT} 已监听${NC}" || echo -e "${RED}${LOCAL_PORT} 未监听${NC}")"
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
    local code

    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━ 连通性测试 ━━━━━━━━━━━━━━━━━━${NC}"
    # 1) 本地监听
    if port_listening "$LOCAL_PORT"; then
        ok "1/3 本机端口 127.0.0.1:${LOCAL_PORT} 正在监听"
    else
        fail "1/3 本机端口 127.0.0.1:${LOCAL_PORT} 未监听 —— 隧道未运行，请选 2 启动或选 1 部署"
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
            warn "3/3 配置文件存在，但 Docker 进程里还没看到代理变量 —— 选 3 重启 Docker 后生效"
        fi
    else
        warn "3/3 Docker 代理未启用（可到选项 3 开启）"
    fi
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
        cat > "$SHELL_PROFILE" <<EOF
export http_proxy=http://127.0.0.1:${LOCAL_PORT}
export https_proxy=http://127.0.0.1:${LOCAL_PORT}
export no_proxy=localhost,127.0.0.1,::1
EOF
        chmod 644 "$SHELL_PROFILE"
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
        fail "docker pull ${img} 失败（看上面的报错；先确认选项 4 连通性测试前两步是否全绿）"
        log "client_pull_test: pull $img failed"
    fi
}

client_logs() {
    journalctl -u hk-proxy-tunnel -n 50 --no-pager 2>/dev/null || true
    if [ -f "$LOG_FILE" ]; then
        echo -e "${BLUE}----- ${LOG_FILE} (末尾 20 行) -----${NC}"
        tail -n 20 "$LOG_FILE"
    fi
}

client_uninstall() {
    confirm "确定卸载？将停止并删除隧道服务、关闭 Docker 代理和 Shell 代理 (y/N): " || { info "已取消"; return 0; }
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
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━ 功能选项 ━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "  1. ${YELLOW}一键部署 / 重配隧道${NC} (香港 VPS: ${HK_HOST:-未配置})"
    echo -e "  2. ${YELLOW}隧道控制${NC} (启动 / 停止 / 重启)"
    echo -e "  3. ${YELLOW}Docker 代理开关${NC} (当前: $(docker_proxy_enabled && echo '已启用' || echo '未启用'))"
    echo -e "  4. ${YELLOW}连通性测试${NC} (端口 → 代理 → Docker)"
    echo -e "  5. ${YELLOW}Shell 代理开关${NC} (http/https_proxy，当前: $(shell_proxy_enabled && echo '已启用' || echo '未启用'))"
    echo -e "  6. ${YELLOW}查看隧道日志${NC}"
    echo -e "  7. ${YELLOW}测试拉取镜像${NC} (docker pull)"
    echo -e "  8. ${YELLOW}切换本机角色${NC} (当前: 国内 VPS / 客户端)"
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "  0. ${RED}退出脚本${NC}"
    echo -e "  99. ${RED}卸载代理配置${NC}"
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}

process_client_choice() {
    case "$1" in
        1) client_deploy ;;
        2) tunnel_control_menu ;;
        3) docker_menu ;;
        4) client_test ;;
        5) shell_proxy_toggle ;;
        6) client_logs ;;
        7) client_pull_test ;;
        8) switch_role ;;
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
