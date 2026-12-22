# VMNet TUN (`tun`) — Linux VPS 全局出站代理管理器

```text
 ██╗   ██╗███╗   ███╗███╗   ██╗███████╗████████╗
 ██║   ██║████╗ ████║████╗  ██║██╔════╝╚══██╔══╝
 ██║   ██║██╔████╔██║██╔██╗ ██║█████╗     ██║   
 ╚██╗ ██╔╝██║╚██╔╝██║██║╚██╗██║██╔══╝     ██║   
  ╚████╔╝ ██║ ╚═╝ ██║██║ ╚████║███████╗   ██║   
   ╚═══╝  ╚═╝     ╚═╝╚═╝  ╚═══╝╚══════╝   ╚═╝   
```

**VMNet TUN (`tun`)** 是一款面向 Linux VPS（Debian / Ubuntu / Alpine Linux，支持 `amd64` 与 `arm64` 架构）的全局出站透明代理管理器。通过 Linux `TUN` 虚拟网卡与策略路由，将 VPS 本机主动发起的出站流量透明转发至官方订阅的代理节点，同时自动保护 SSH 远程管理连接与入站公网服务不断联。

---

## 一、一键安装

本仓库直接提供预编译静态安装包（`releases/tun-linux-amd64` 与 `releases/tun-linux-arm64`），无需在服务器上编译源码。

在 Linux VPS（`root` 权限）下执行以下命令即可完成安装并在安装时锁定订阅地址：

```bash
curl -fsSL https://raw.githubusercontent.com/Grandova/vmnet-tun/main/install.sh -o install-vmnet-tun.sh && bash install-vmnet-tun.sh -TUN_SUBSCRIPTION_URL="https://your-official-domain.example.com/hk/nodes.txt"
```

### 指定独立的 IPv4 路由表

VMNet TUN 默认使用表 `501`。如果这张表已被 Incus 等服务引用，可在 `/etc/tun-manager/route-table` 写入一个独立的十进制表号。以下用 `1501` 举例。先确认 `5010` 优先级和 `1501` 表未被 IPv4 策略规则占用，且表 `1501` 没有路由条目。

```bash
ip -N -4 rule show
ip -4 route show table 1501
```

已启用代理时，先执行 `tun direct` 并确认成功。然后写入配置，从 `tun` 菜单选择节点。

```bash
install -d -m 0700 /etc/tun-manager
(umask 077; printf '%s\n' 1501 > /etc/tun-manager/route-table)
tun
```

已停止代理的旧版本可先写入该文件，再用原安装命令升级。代理启用时会读取该文件，并在恢复日志中记录实际使用的表号。停用和卸载按恢复日志清理。

### 接管 Incus 网桥的公网出站

从 `0.1.9` 起，Incus 网桥接管在菜单中默认隐藏。打开 `tun` 后仍可手动输入 `6` 并回车来启用。程序会识别 `incusbr0`、保存设置，并优先使用空闲的已配置路由表。没有配置表号或指定表已被占用时，从 `1501` 起查找空闲表。代理尚未启用时，菜单会接着让你选择节点。

网桥上现有和新建的虚拟机都会按入接口匹配，无需登记租约。启用后，虚拟机主动发往公网的 IPv4 TCP/UDP 走 TUN。宿主本机地址由内核路由实时识别，桥内网络、DHCP、本地 DNS、DNAT 和公网入站回程继续走原路径。公网 IPv6 TCP/UDP 在接管期间会被拒绝。

再次在菜单手动输入 `6`，虚拟机恢复原有出站路径。代理运行期间更改此选项会自动重建转发，现有代理连接可能需要重连。VMNet 的规则位于自己的 nftables 表中，宿主上已有的转发过滤仍然生效。

---

## 二、卸载与恢复默认网络

如需彻底卸载并恢复系统原始网络状态，执行：

```bash
curl -fsSL https://raw.githubusercontent.com/Grandova/vmnet-tun/main/uninstall.sh | bash
```
