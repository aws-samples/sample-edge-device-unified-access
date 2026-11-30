#!/usr/bin/env bash
# ============================================================================
# setup-frp-server.sh — frp 服务端(frps)一键安装脚本
# 适用: Ubuntu 20.04+/Amazon Linux 2023 (systemd), x86_64/aarch64
# 前提: EC2 位于私有子网且可经 NAT 网关出站访问 GitHub
#
# 用法:
#   sudo bash setup-frp-server.sh                  # 安装；首次运行时生成随机 token
#   sudo bash setup-frp-server.sh --rotate-token   # 生成新 token 并重启 frps（所有设备需更新 token）
#
# token 保存在 /etc/frp/frp-token（权限 600），脚本只打印文件路径，不在终端输出 token。
# 通过加密通道（例如 JumpServer 的 SFTP）把该文件分发到设备，再运行 setup-frp-client.sh。
#
# 传输安全: frpc → NLB → frps 为 TCP 直通，加密由 frp 自带 TLS 完成，
#           frps 默认 transport.tls.force = true，拒绝任何明文控制连接。
#
# 重复执行安全: 已安装的二进制和已有配置会被复用，不会覆盖 token
# ============================================================================
set -euo pipefail

FRP_VER=0.71.0
BIND_PORT=7000
PORT_START=6001
PORT_END=6299
CONF=/etc/frp/frps.toml
TOKEN_FILE=/etc/frp/frp-token

[ "$(id -u)" -eq 0 ] || { echo "!! 请用 sudo 运行本脚本"; exit 1; }

ROTATE=0
case "${1:-}" in
  "") ;;
  --rotate-token) ROTATE=1 ;;
  *) echo "用法: sudo bash $0 [--rotate-token]"; exit 1 ;;
esac

write_config() {
  local token="$1" old_umask
  old_umask=$(umask)
  umask 077
  cat > "$CONF" <<EOF
bindAddr = "0.0.0.0"
bindPort = ${BIND_PORT}

auth.method = "token"
auth.token = "${token}"

# frp 自带 TLS：NLB 是四层透传，加密在这一层完成；拒绝明文控制连接
transport.tls.force = true

allowPorts = [
  { start = ${PORT_START}, end = ${PORT_END} }
]
maxPortsPerClient = 4

log.to = "/var/log/frps.log"
log.level = "info"
log.maxDays = 30
EOF
  printf '%s\n' "$token" > "$TOKEN_FILE"
  chmod 600 "$CONF" "$TOKEN_FILE"
  umask "$old_umask"
}

# ---- 子命令: 轮换 token ------------------------------------------------------
if [ "$ROTATE" = 1 ]; then
  [ -f "$CONF" ] || { echo "!! $CONF 不存在，先正常安装"; exit 1; }
  write_config "$(openssl rand -hex 32)"
  /opt/frp/frps verify -c "$CONF"
  systemctl restart frps; sleep 2
  systemctl is-active --quiet frps || { echo "!! frps 重启后未运行: journalctl -u frps -n 30"; exit 1; }
  echo "==> 新 token 已生效并写入 ${TOKEN_FILE}"
  echo "    未更新 token 的设备将无法登录，请在维护窗口内分批更新设备"
  exit 0
fi

# ---- 0. 环境检测 -----------------------------------------------------------
ARCH=$(uname -m)
case "$ARCH" in
  x86_64)  A=amd64 ;;
  aarch64) A=arm64 ;;
  *) echo "!! 不支持的架构: $ARCH"; exit 1 ;;
esac
echo "==> 架构: $ARCH ($A)"

if ! curl -sI --max-time 10 https://github.com >/dev/null; then
  echo "!! 无法出站访问 GitHub，请检查私有子网路由是否指向 NAT 网关"; exit 1
fi

# ---- 1. 下载安装二进制（已装同版本则跳过）-----------------------------------
if [ -x /opt/frp/frps ] && /opt/frp/frps --version 2>/dev/null | grep -q "^${FRP_VER}\$"; then
  echo "==> frps v${FRP_VER} 已安装，跳过下载"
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
  mkdir -p /opt/frp /etc/frp
  cp "frp_${FRP_VER}_linux_${A}/frps" /opt/frp/
  rm -rf frp.tar.gz "frp_${FRP_VER}_linux_${A}"
  echo "==> 已安装: $(/opt/frp/frps --version)"
fi

# ---- 2. 写配置（已存在时保留现有配置与 token）--------------------------------
mkdir -p /etc/frp
if [ -f "$CONF" ]; then
  echo "==> ${CONF} 已存在，保留现有配置与 token（轮换 token: sudo bash $0 --rotate-token）"
  if [ ! -f "$TOKEN_FILE" ]; then
    (umask 077; grep -oP 'auth.token = "\K[0-9a-f]+' "$CONF" > "$TOKEN_FILE")
  fi
else
  write_config "$(openssl rand -hex 32)"
  echo "==> 配置已写入 ${CONF}（transport.tls.force = true）"
fi

# ---- 3. systemd 服务 --------------------------------------------------------
cat > /etc/systemd/system/frps.service <<'EOF'
[Unit]
Description=frp server
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=/opt/frp/frps -c /etc/frp/frps.toml
Restart=always
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable frps >/dev/null 2>&1
systemctl restart frps

# ---- 4. 自检 ----------------------------------------------------------------
sleep 2
FAIL=0
if systemctl is-active --quiet frps; then
  echo "==> [OK] frps 服务 active (running)"
else
  echo "!! frps 服务未运行"; FAIL=1
fi
if ss -lnt "( sport = :${BIND_PORT} )" | grep -q "${BIND_PORT}"; then
  echo "==> [OK] 端口 ${BIND_PORT} 监听中"
else
  echo "!! 端口 ${BIND_PORT} 未监听"; FAIL=1
fi
if grep -q "frps started successfully" /var/log/frps.log; then
  echo "==> [OK] 日志确认启动成功"
else
  echo "!! 日志未见启动成功记录，查看: tail /var/log/frps.log"; FAIL=1
fi

[ "$FAIL" -eq 0 ] || { echo "!! 自检未全部通过，请按上方提示排查"; exit 1; }

echo ""
echo "============================================================"
echo " frps 安装完成"
echo "   版本      : v${FRP_VER}"
echo "   控制端口  : ${BIND_PORT}"
echo "   映射端口段: ${PORT_START}-${PORT_END}"
echo "   TLS 强制  : true"
echo "   token 文件: ${TOKEN_FILE}（权限 600）"
echo "   请通过加密通道把 token 文件分发到设备，设备端用 FRP_TOKEN_FILE 指定该文件"
echo "============================================================"
