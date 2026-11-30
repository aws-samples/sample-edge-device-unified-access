#!/usr/bin/env bash
# ============================================================================
# setup-frp-client.sh — frp 设备端(frpc)一键安装脚本【办公室设备 / 车载设备通用】
# 适用: Ubuntu/Debian/树莓派Ubuntu/Amazon Linux 等 systemd 发行版
# 架构: 自动检测 x86_64(amd64) / aarch64(arm64) / armv7l(arm)
#
# 交互式用法（运行中静默输入 token，不回显、不进 shell history）:
#   sudo bash setup-frp-client.sh
#
# 批量用法（车队刷机时；token 从文件读取，文件由 frps 上的 /etc/frp/frp-token 经加密通道分发）:
#   sudo FRP_TOKEN_FILE=/path/to/frp-token bash setup-frp-client.sh <NLB域名> <映射端口> <设备名>
#   例: sudo FRP_TOKEN_FILE=/root/frp-token bash setup-frp-client.sh frp-nlb-xxxx.elb.ap-northeast-1.amazonaws.com 6001 car-001
#   安装完成后 token 写入 /etc/frp/frpc.toml（权限 600），可删除分发用的 token 文件。
#
# 接入方式: NLB TCP:443 直通 frps，frp 自带 TLS 加密（frps 强制 TLS）
# 端口分配约定: 车载设备 6001-6099 / 办公室设备 6101-6199（每台设备唯一）
# ============================================================================
set -euo pipefail

FRP_VER=0.71.0

[ "$(id -u)" -eq 0 ] || { echo "!! 请用 sudo 运行本脚本"; exit 1; }

# ---- 0. 架构检测 ------------------------------------------------------------
ARCH=$(uname -m)
case "$ARCH" in
  x86_64)         A=amd64 ;;
  aarch64|arm64)  A=arm64 ;;
  armv7l|armv6l)  A=arm   ;;
  *) echo "!! 不支持的架构: $ARCH"; exit 1 ;;
esac
echo "==> 检测到架构: $ARCH -> ${A}"

# ---- 1. 收集参数（缺什么问什么）----------------------------------------------
SERVER_ADDR="${1:-}"
REMOTE_PORT="${2:-}"
DEVICE_NAME="${3:-}"
TOKEN=""
if [ -n "${FRP_TOKEN_FILE:-}" ]; then
  [ -r "$FRP_TOKEN_FILE" ] || { echo "!! 无法读取 token 文件: $FRP_TOKEN_FILE"; exit 1; }
  TOKEN=$(tr -d '[:space:]' < "$FRP_TOKEN_FILE")
fi

if [ -z "$SERVER_ADDR" ]; then
  read -rp "NLB 接入域名（如 frp-nlb-xxxx.elb.ap-northeast-1.amazonaws.com）: " SERVER_ADDR
fi
[ -n "$SERVER_ADDR" ] || { echo "!! 接入地址不能为空"; exit 1; }

SERVER_PORT="${FRP_PORT:-443}"

if [ -z "$REMOTE_PORT" ]; then
  echo "端口分配约定: 车载设备 6001-6099 / 办公室设备 6101-6199（每台唯一，勿重复）"
  read -rp "本设备的映射端口: " REMOTE_PORT
fi
case "$REMOTE_PORT" in
  ''|*[!0-9]*) echo "!! 端口必须是数字"; exit 1 ;;
esac
if [ "$REMOTE_PORT" -lt 6001 ] || [ "$REMOTE_PORT" -gt 6299 ]; then
  echo "!! 端口 $REMOTE_PORT 不在规划段 6001-6299 内（frps 的 allowPorts 会拒绝）"; exit 1
fi

if [ -z "$DEVICE_NAME" ]; then
  read -rp "设备名称（用于隧道标识，如 car-001 / office-nas）: " DEVICE_NAME
fi
[ -n "$DEVICE_NAME" ] || { echo "!! 设备名不能为空"; exit 1; }

if [ -z "$TOKEN" ]; then
  # 静默输入，不回显、不进 shell history
  read -rsp "frp token（输入时不显示，输完回车）: " TOKEN; echo ""
fi
[ -n "$TOKEN" ] || { echo "!! token 不能为空"; exit 1; }

echo ""
echo "==> 配置确认: ${DEVICE_NAME} -> ${SERVER_ADDR}:${SERVER_PORT} (映射端口 ${REMOTE_PORT})"

# ---- 2. 下载安装 frpc（已装同版本则跳过）------------------------------------
if [ -x /opt/frp/frpc ] && /opt/frp/frpc --version 2>/dev/null | grep -q "^${FRP_VER}\$"; then
  echo "==> frpc v${FRP_VER} 已安装，跳过下载"
else
  echo "==> 下载 frp v${FRP_VER} linux_${A}"
  cd /tmp
  curl -fL --retry 3 -o frp.tar.gz \
    "https://github.com/fatedier/frp/releases/download/v${FRP_VER}/frp_${FRP_VER}_linux_${A}.tar.gz"
  curl -fsSL --retry 3 -o frp_sha256.txt \
    "https://github.com/fatedier/frp/releases/download/v${FRP_VER}/frp_sha256_checksums.txt"
  grep "  frp_${FRP_VER}_linux_${A}.tar.gz\$" frp_sha256.txt | sed "s|  frp_${FRP_VER}_linux_${A}.tar.gz|  frp.tar.gz|" \
    | sha256sum -c - || { echo "!! frp 安装包 sha256 校验失败，已中止"; rm -f frp.tar.gz frp_sha256.txt; exit 1; }
  rm -f frp_sha256.txt
  tar xzf frp.tar.gz
  mkdir -p /opt/frp
  cp "frp_${FRP_VER}_linux_${A}/frpc" /opt/frp/
  rm -rf frp.tar.gz "frp_${FRP_VER}_linux_${A}"
  echo "==> 已安装: $(/opt/frp/frpc --version)"
fi

# ---- 3. 写配置 ---------------------------------------------------------------
mkdir -p /etc/frp
umask_old=$(umask); umask 077
cat > /etc/frp/frpc.toml <<EOF
serverAddr = "${SERVER_ADDR}"
serverPort = ${SERVER_PORT}
auth.method = "token"
auth.token = "${TOKEN}"

transport.protocol = "tcp"
transport.tls.enable = true        # frp 自带 TLS：NLB 是四层透传，加密在这一层完成
transport.poolCount = 2            # 预热 2 条工作连接，缩短新会话首包延迟

# 断线自愈（蜂窝网络/办公室断电重启场景必备）
loginFailExit = false
transport.heartbeatInterval = 30   # NLB TCP 空闲超时默认 350s（可在 60-6000s 调整），30s 心跳远在其内；勿关
transport.heartbeatTimeout = 90

[[proxies]]
name = "${DEVICE_NAME}-ssh"
type = "tcp"
localIP = "127.0.0.1"
localPort = 22
remotePort = ${REMOTE_PORT}
EOF
chmod 600 /etc/frp/frpc.toml
umask "$umask_old"
echo "==> 配置已写入 /etc/frp/frpc.toml"

# ---- 4. systemd 服务（开机自启 + 崩溃自拉）-----------------------------------
cat > /etc/systemd/system/frpc.service <<'EOF'
[Unit]
Description=frp client
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=/opt/frp/frpc -c /etc/frp/frpc.toml
Restart=always
RestartSec=10
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable frpc >/dev/null 2>&1
systemctl restart frpc

# ---- 5. sshd 会话保活（防止空闲的SSH会话被入口空闲超时掐断）-------------------
# NLB 对空闲超过空闲超时（默认 350 秒）的 TCP 流会静默丢弃；frp 心跳只保护控制连接，每条 SSH 会话是
# 独立的 work connection。sshd 每60秒发一次保活探测使每条会话始终有流量，挂机不断线
if [ -d /etc/ssh/sshd_config.d ]; then
  cat > /etc/ssh/sshd_config.d/frp-keepalive.conf <<'EOF'
ClientAliveInterval 60
ClientAliveCountMax 3
EOF
else
  grep -q "^ClientAliveInterval" /etc/ssh/sshd_config 2>/dev/null || \
    printf "\nClientAliveInterval 60\nClientAliveCountMax 3\n" >> /etc/ssh/sshd_config
fi
systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
echo "==> sshd 会话保活已配置 (ClientAliveInterval 60)"

# ---- 6. 自检：等待隧道建立 ----------------------------------------------------
echo "==> 等待隧道建立（最多30秒）..."
OK=0
for _ in $(seq 1 15); do
  sleep 2
  if journalctl -u frpc --since "1 min ago" 2>/dev/null | grep -q "start proxy success"; then
    OK=1; break
  fi
  if journalctl -u frpc --since "1 min ago" 2>/dev/null | grep -q "token in login doesn't match"; then
    echo "!! token 错误 —— 服务端拒绝登录。请核对 token 后重跑本脚本"; exit 1
  fi
  if journalctl -u frpc --since "1 min ago" 2>/dev/null | grep -q "port already used\|proxy .* already exists"; then
    echo "!! 映射端口 ${REMOTE_PORT} 已被其他设备占用 —— 按端口分配表换一个端口重跑"; exit 1
  fi
done

echo ""
echo "============================================================"
if [ "$OK" = "1" ]; then
  echo " ✅ 隧道建立成功: ${DEVICE_NAME}"
  echo "    JumpServer 挂载资产参数:"
  echo "      地址 = <frps私网IP>   协议 = SSH   端口 = ${REMOTE_PORT}"
  echo "      账号 = 本设备的 SSH 用户"
else
  echo " ⚠️ 30秒内未确认隧道建立，查看实时日志排查:"
  echo "    journalctl -u frpc -f"
  echo " 常见原因: 设备无法出站443 / NLB 域名写错 / NLB 目标组不健康(frps未运行或SG未放行7000←NLB SG)"
  echo "          / token 与 frps 上的 /etc/frp/frp-token 不一致"
fi
echo " 服务管理: sudo systemctl status frpc （重启用 sudo systemctl restart frpc）"
echo "============================================================"
