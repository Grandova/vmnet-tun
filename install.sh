#!/usr/bin/env bash

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

REPO_RAW_BASE="${VMNET_REPO_RAW_BASE:-https://raw.githubusercontent.com/Grandova/vmnet-tun/main}"
REPO_FALLBACK_BASE="https://github.com/Grandova/vmnet-tun/raw/main"

SUB_URL="${TUN_SUBSCRIPTION_URL:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -TUN_SUBSCRIPTION_URL=*|--TUN_SUBSCRIPTION_URL=*|TUN_SUBSCRIPTION_URL=*|--url=*)
            SUB_URL="${1#*=}"
            shift
            ;;
        -TUN_SUBSCRIPTION_URL|--TUN_SUBSCRIPTION_URL|--url|-u)
            if [[ $# -lt 2 ]]; then
                err "参数 $1 缺少订阅 URL 值"
                exit 1
            fi
            SUB_URL="$2"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done

SUB_URL="${SUB_URL%\"}"
SUB_URL="${SUB_URL#\"}"
SUB_URL="${SUB_URL%\'}"
SUB_URL="${SUB_URL#\'}"

if [[ "$(id -u)" -ne 0 ]]; then
    err "请使用 root 权限运行安装脚本 (例如: sudo bash install-vmnet-tun.sh -TUN_SUBSCRIPTION_URL=\"...\")"
    exit 1
fi

if [[ -z "$SUB_URL" ]]; then
    err "必须通过 -TUN_SUBSCRIPTION_URL 指定订阅地址！"
    echo "示例:" >&2
    echo "  curl -fsSL https://raw.githubusercontent.com/Grandova/vmnet-tun/main/install.sh -o install-vmnet-tun.sh && bash install-vmnet-tun.sh -TUN_SUBSCRIPTION_URL=\"https://your-official-domain.example.com/hk/nodes.txt\"" >&2
    exit 1
fi

if [[ ! "$SUB_URL" =~ ^https?:// ]]; then
    err "订阅地址必须以 https:// 或 http:// 开头"
    exit 1
fi

ARCH_RAW="$(uname -m)"
case "$ARCH_RAW" in
    x86_64|amd64)
        PKG_ARCH="amd64"
        ;;
    aarch64|arm64)
        PKG_ARCH="arm64"
        ;;
    *)
        err "不支持的 CPU 架构: ${ARCH_RAW} (仅支持 Linux amd64 / x86_64 与 arm64 / aarch64)"
        exit 1
        ;;
esac

info "检测到系统架构: Linux ${PKG_ARCH} (${ARCH_RAW})"

if ! command -v sha256sum >/dev/null 2>&1; then
    err "缺少 sha256sum，无法校验安装包"
    exit 1
fi

install_runtime_deps() {
    local missing=()
    command -v ip >/dev/null 2>&1 || missing+=("iproute2")
    command -v nft >/dev/null 2>&1 || missing+=("nftables")
    command -v curl >/dev/null 2>&1 || missing+=("curl")

    if [[ ${#missing[@]} -eq 0 ]]; then
        return 0
    fi

    info "正在检查并安装系统网络组件: ${missing[*]}"
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iproute2 nftables ca-certificates curl
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache iproute2 nftables ca-certificates curl
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y iproute nftables ca-certificates curl
    elif command -v yum >/dev/null 2>&1; then
        yum install -y iproute nftables ca-certificates curl
    fi
}

install_runtime_deps

if [[ ! -c /dev/net/tun ]]; then
    modprobe tun 2>/dev/null || true
fi

BIN_NAME="tun-linux-${PKG_ARCH}"
BIN=/usr/local/bin/tun
STATE=/var/lib/tun-manager/state.json
mkdir -p /usr/local/bin
STAGE="$(mktemp -d /usr/local/bin/.vmnet-tun.XXXXXXXX)"
TMP_INSTALLER="$STAGE/package"
TMP_SUMS="$STAGE/SHA256SUMS"
SERVICE=""
SERVICE_FILE=""
WAS_RUNNING=0
WAS_DETACHED=0
WAS_ENABLED=0
CHANGED=0
REPLACED=0
UNIT_TMP=""

finish_install() {
    local status=$?
    trap - EXIT
    if [[ $status -ne 0 && $CHANGED -eq 1 ]]; then
        err "安装失败，正在恢复上一版本"
        set +e
        if [[ $REPLACED -eq 1 && "$SERVICE" == systemd ]]; then
            systemctl stop tun.service || err "无法停止新服务"
            if [[ $WAS_ENABLED -eq 0 ]]; then systemctl disable tun.service || err "无法恢复开机启动状态"; fi
        elif [[ $REPLACED -eq 1 && "$SERVICE" == openrc ]]; then
            rc-service tun stop || err "无法停止新服务"
            if [[ $WAS_ENABLED -eq 0 ]]; then rc-update del tun default || err "无法恢复开机启动状态"; fi
        fi
        if [[ $REPLACED -eq 1 ]]; then
            if [[ -e "$STAGE/old-bin" || -L "$STAGE/old-bin" ]]; then
                mv -fT "$STAGE/old-bin" "$BIN" || err "无法恢复原二进制，备份位于 $STAGE"
            else
                rm -f "$BIN"
            fi
            if [[ -f "$STAGE/old-state" ]]; then
                if cp -p "$STAGE/old-state" "$STATE"; then
                    rm -f "$STAGE/old-state"
                else
                    err "无法恢复原运行状态，备份位于 $STAGE"
                fi
            else
                rm -f "$STATE"
            fi
        fi
        if [[ $REPLACED -eq 1 && -n "$SERVICE_FILE" ]]; then
            if [[ -e "$STAGE/old-service" || -L "$STAGE/old-service" ]]; then
                rm -f "$SERVICE_FILE"
                if cp -a "$STAGE/old-service" "$SERVICE_FILE"; then
                    rm -f "$STAGE/old-service"
                else
                    err "无法恢复原服务文件，备份位于 $STAGE"
                fi
            else
                rm -f "$SERVICE_FILE"
            fi
        fi
        if [[ "$SERVICE" == systemd ]]; then
            systemctl daemon-reload || err "无法重新加载原服务配置"
        fi
        if [[ $WAS_RUNNING -eq 1 ]]; then
            case "$SERVICE" in
                systemd) systemctl start tun.service || err "无法启动原服务" ;;
                openrc) rc-service tun start || err "无法启动原服务" ;;
                *) nohup "$BIN" daemon >/dev/null 2>&1 & ;;
            esac
        elif [[ $WAS_DETACHED -eq 1 ]]; then
            nohup "$BIN" daemon >/dev/null 2>&1 &
        fi
        rm -f "$TMP_INSTALLER" "$STAGE/tun"
    else
        rm -f "$TMP_INSTALLER" "$STAGE/tun" "$STAGE/old-bin" "$STAGE/old-service" "$STAGE/old-state"
    fi
    rm -f "$TMP_SUMS"
    if [[ -n "$UNIT_TMP" ]]; then rm -f "$UNIT_TMP"; fi
    rmdir "$STAGE" 2>/dev/null || true
    exit "$status"
}
trap finish_install EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" 2>/dev/null && pwd || pwd)"
if [[ -f "${SCRIPT_DIR}/releases/${BIN_NAME}" ]]; then
    info "使用本地安装包: ${SCRIPT_DIR}/releases/${BIN_NAME}"
    if ! cp "${SCRIPT_DIR}/releases/SHA256SUMS" "$TMP_SUMS"; then
        err "无法读取本地校验清单 SHA256SUMS"
        exit 1
    fi
    cp -f "${SCRIPT_DIR}/releases/${BIN_NAME}" "$TMP_INSTALLER"
else
    info "正在下载 VMNet TUN (${BIN_NAME}) 安装包..."
    if ! curl -fsSL --connect-timeout 10 --max-time 90 "${REPO_RAW_BASE}/releases/SHA256SUMS" -o "$TMP_SUMS" 2>/dev/null ||
        ! curl -fsSL --connect-timeout 10 --max-time 90 "${REPO_RAW_BASE}/releases/${BIN_NAME}" -o "$TMP_INSTALLER" 2>/dev/null; then
        curl -fsSL --connect-timeout 10 --max-time 90 "${REPO_FALLBACK_BASE}/releases/SHA256SUMS" -o "$TMP_SUMS"
        curl -fsSL --connect-timeout 10 --max-time 90 "${REPO_FALLBACK_BASE}/releases/${BIN_NAME}" -o "$TMP_INSTALLER"
    fi
fi

if ! expected_sha256="$(awk -v name="$BIN_NAME" '
    NF == 2 && ($2 == name || $2 == "*" name) { hash = $1; count++ }
    END { if (count != 1) exit 1; print hash }
' "$TMP_SUMS")" || [[ ! "$expected_sha256" =~ ^[0-9A-Fa-f]{64}$ ]]; then
    err "SHA256SUMS 中缺少唯一有效的 ${BIN_NAME} 校验值"
    exit 1
fi

if ! printf '%s  %s\n' "$expected_sha256" "$TMP_INSTALLER" | sha256sum -c - >/dev/null; then
    err "安装包 SHA-256 校验失败: ${BIN_NAME}"
    exit 1
fi

chmod 0700 "$TMP_INSTALLER"

info "正在准备锁定订阅地址的 VMNet TUN 二进制程序..."
"$TMP_INSTALLER" --internal-seal-url "$SUB_URL" "$STAGE/tun"
"$STAGE/tun" --version >/dev/null

if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    SERVICE=systemd
    SERVICE_FILE=/etc/systemd/system/tun.service
    if [[ -e "$SERVICE_FILE" ]] && ! grep -Fxq 'ExecStart=/usr/local/bin/tun daemon' "$SERVICE_FILE"; then
        err "tun.service 已被其他服务使用"
        exit 1
    fi
    if systemctl is-active --quiet tun.service; then WAS_RUNNING=1; fi
    if systemctl is-enabled --quiet tun.service; then WAS_ENABLED=1; fi
elif command -v rc-service >/dev/null 2>&1; then
    SERVICE=openrc
    SERVICE_FILE=/etc/init.d/tun
    if [[ -e "$SERVICE_FILE" ]] && ! grep -Fxq 'command="/usr/local/bin/tun"' "$SERVICE_FILE"; then
        err "/etc/init.d/tun 已被其他服务使用"
        exit 1
    fi
    if rc-service tun status >/dev/null 2>&1; then WAS_RUNNING=1; fi
    if rc-update show default | awk '$1 == "tun" { found=1 } END { exit !found }'; then WAS_ENABLED=1; fi
fi

install -d -m 0700 /etc/tun-manager
install -d -m 0700 /var/lib/tun-manager
install -d -m 0700 /run/tun-manager
if [[ -e "$BIN" || -L "$BIN" ]]; then cp -a "$BIN" "$STAGE/old-bin"; fi
if [[ -n "$SERVICE_FILE" && ( -e "$SERVICE_FILE" || -L "$SERVICE_FILE" ) ]]; then
    cp -a "$SERVICE_FILE" "$STAGE/old-service"
fi
CHANGED=1

if [[ $WAS_RUNNING -eq 1 ]]; then
    case "$SERVICE" in
        systemd) systemctl stop tun.service ;;
        openrc) rc-service tun stop ;;
    esac
fi
if [[ -f /run/tun-manager/tun.pid ]]; then
    pid="$(cat /run/tun-manager/tun.pid)"
    if [[ "$pid" =~ ^[0-9]+$ && "/proc/$pid/exe" -ef "$BIN" ]]; then
        WAS_DETACHED=1
        kill -TERM "$pid"
        for ((i=0; i<50; i++)); do
            [[ "/proc/$pid/exe" -ef "$BIN" ]] || break
            sleep 0.1
        done
        if [[ "/proc/$pid/exe" -ef "$BIN" ]]; then
            err "旧后台进程尚未退出"
            exit 1
        fi
    fi
fi

if [[ -f "$STATE" ]]; then cp -p "$STATE" "$STAGE/old-state"; fi
mv -fT "$STAGE/tun" "$BIN"
REPLACED=1
ok "已安装并锁定 /usr/local/bin/tun"

if [[ "$SERVICE" == systemd ]]; then
    info "正在配置 systemd 服务 (tun.service)..."
    UNIT_TMP="$(mktemp "${SERVICE_FILE}.XXXXXXXX")"
    cat >"$UNIT_TMP" <<'EOF'
[Unit]
Description=VMNet TUN — Linux VPS Global Outbound Transparent Proxy Daemon
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Group=root
ExecStart=/usr/local/bin/tun daemon
Restart=on-failure
RestartSec=3
LimitNOFILE=65535
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$UNIT_TMP"
    mv -fT "$UNIT_TMP" "$SERVICE_FILE"
    systemctl daemon-reload
    systemctl enable tun.service >/dev/null
    systemctl restart tun.service
elif [[ "$SERVICE" == openrc ]]; then
    info "正在配置 OpenRC 服务 (/etc/init.d/tun)..."
    UNIT_TMP="$(mktemp "${SERVICE_FILE}.XXXXXXXX")"
    cat >"$UNIT_TMP" <<'EOF'
#!/sbin/openrc-run

name="VMNet TUN Daemon"
description="VMNet TUN Global Outbound Transparent Proxy Manager"
command="/usr/local/bin/tun"
command_args="daemon"
command_background="yes"
pidfile="/run/tun-manager/tun-openrc.pid"
output_log="/var/log/tun-manager.log"
error_log="/var/log/tun-manager.log"

depend() {
    need net
    after firewall
}

start_pre() {
    checkpath --directory --owner root:root --mode 0700 /etc/tun-manager /var/lib/tun-manager /run/tun-manager
}
EOF
    chmod 0755 "$UNIT_TMP"
    mv -fT "$UNIT_TMP" "$SERVICE_FILE"
    rc-update add tun default >/dev/null
    rc-service tun restart
else
    info "未检测到 systemd 或 OpenRC，正在后台启动 tun daemon..."
    nohup "$BIN" daemon >/dev/null 2>&1 &
    new_pid=$!
fi

for ((i=0; i<50; i++)); do
    if [[ -S /run/tun-manager/tun.sock && -f /run/tun-manager/tun.pid ]]; then
        pid="$(cat /run/tun-manager/tun.pid 2>/dev/null || true)"
        if [[ "$pid" =~ ^[0-9]+$ && "/proc/$pid/exe" -ef "$BIN" ]]; then break; fi
    fi
    sleep 0.1
done
if [[ $i -eq 50 ]]; then
    if [[ -n "${new_pid:-}" ]]; then kill -TERM "$new_pid" 2>/dev/null || true; fi
    err "后台服务未创建管理 Socket"
    exit 1
fi
CHANGED=0

info "正在同步并解密官方订阅节点..."
if /usr/local/bin/tun update; then
    ok "订阅节点已加密缓存至本地"
else
    info "首次同步节点暂未完成，稍后可在菜单中选择 [4] 更新节点列表"
fi

echo ""
ok "VMNet TUN 安装完成！请在终端直接输入 'tun' 打开管理菜单。"
