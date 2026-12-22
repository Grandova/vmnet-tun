#!/usr/bin/env bash

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

if [[ "$(id -u)" -ne 0 ]]; then
    err "请使用 root 权限执行卸载脚本 (例如: sudo bash uninstall.sh)"
    exit 1
fi

info "正在停止代理并恢复系统默认直连路由..."
SYSTEMD=0
OPENRC=0
if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]] &&
    grep -Fxq 'ExecStart=/usr/local/bin/tun daemon' /etc/systemd/system/tun.service 2>/dev/null; then
    SYSTEMD=1
    systemctl stop tun.service
fi

if command -v rc-service >/dev/null 2>&1 &&
    grep -Fxq 'command="/usr/local/bin/tun"' /etc/init.d/tun 2>/dev/null; then
    OPENRC=1
    rc-service tun stop
fi

BIN=/usr/local/bin/tun
if [[ -f /run/tun-manager/tun.pid ]]; then
    pid="$(cat /run/tun-manager/tun.pid)"
    if [[ "$pid" =~ ^[0-9]+$ && "/proc/$pid/exe" -ef "$BIN" ]]; then
        kill -TERM "$pid"
        for ((i=0; i<50; i++)); do
            [[ "/proc/$pid/exe" -ef "$BIN" ]] || break
            sleep 0.1
        done
        if [[ "/proc/$pid/exe" -ef "$BIN" ]]; then
            err "后台进程尚未退出，已保留程序和恢复日志"
            exit 1
        fi
    fi
fi

JOURNAL=/var/lib/tun-manager/net_journal.json
if [[ -e "$JOURNAL" ]] && ! grep -Eq '"applied"[[:space:]]*:[[:space:]]*false' "$JOURNAL"; then
    err "路由恢复日志仍有未清理状态，已保留程序和恢复日志"
    exit 1
fi

if [[ $SYSTEMD -eq 1 ]]; then
    systemctl disable tun.service
    rm -f /etc/systemd/system/tun.service
    systemctl daemon-reload
fi
if [[ $OPENRC -eq 1 ]]; then
    if rc-update show default | awk '$1 == "tun" { found=1 } END { exit !found }'; then
        rc-update del tun default
    fi
    rm -f /etc/init.d/tun
fi

rm -f "$BIN"
rm -rf /etc/tun-manager /var/lib/tun-manager /run/tun-manager

ok "VMNet TUN 已卸载。"
