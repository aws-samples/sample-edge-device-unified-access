#!/usr/bin/env bash
# ============================================================================
# test-frp-link.sh — frp 入口连通性验证工具（macOS / Linux 通用）
#
# 用法:
#   bash test-frp-link.sh <NLB域名>                                  # 无token模式: 纯链路测试
#   FRP_TOKEN_FILE=/path/to/frp-token bash test-frp-link.sh <NLB域名> # 有token模式: 完整登录验证
#   例: bash test-frp-link.sh frp-nlb-xxxx.elb.ap-northeast-1.amazonaws.com
#
# 判定原理:
#   无token模式故意用随机错误token —— 只要 frps 返回"token 校验失败"，
#   即证明 TCP:443 → NLB → frps:7000 全链路到达（无需知道真token）；
#   有token模式看到 login success 即认证+链路全部通过。
# 测试用映射端口固定 6299（预留段末位），不与真实设备冲突，退出即释放。
# ============================================================================
set -euo pipefail

ADDR="${1:-}"
[ -n "$ADDR" ] || { echo "用法: [FRP_TOKEN_FILE=<token文件>] $0 <接入域名>"; exit 1; }
TOKEN=""
if [ -n "${FRP_TOKEN_FILE:-}" ]; then
  [ -r "$FRP_TOKEN_FILE" ] || { echo "!! 无法读取 token 文件: $FRP_TOKEN_FILE"; exit 1; }
  TOKEN=$(tr -d '[:space:]' < "$FRP_TOKEN_FILE")
fi
HAS_TOKEN=0; [ -n "$TOKEN" ] && HAS_TOKEN=1
PORT="${FRP_PORT:-443}"

FRP_VER=0.71.0
OS=$(uname -s)
ARCH=$(uname -m)
case "$OS" in
  Darwin) P=darwin ;;
  Linux)  P=linux ;;
  *) echo "!! 不支持的系统: $OS"; exit 1 ;;
esac
case "$ARCH" in
  x86_64)         A=amd64 ;;
  aarch64|arm64)  A=arm64 ;;
  armv7l|armv6l)  A=arm ;;
  *) echo "!! 不支持的架构: $ARCH"; exit 1 ;;
esac

# ---- 准备 frpc（已存在则复用）-----------------------------------------------
DIR="${TMPDIR:-/tmp}/frp-linktest"
mkdir -p "$DIR"; cd "$DIR"
BIN="$DIR/frp_${FRP_VER}_${P}_${A}/frpc"
if [ ! -x "$BIN" ]; then
  echo "==> 下载 frpc v${FRP_VER} (${P}_${A})"
  curl -fL --retry 3 -o frp.tar.gz \
    "https://github.com/fatedier/frp/releases/download/v${FRP_VER}/frp_${FRP_VER}_${P}_${A}.tar.gz"
  curl -fsSL --retry 3 -o frp_sha256.txt \
    "https://github.com/fatedier/frp/releases/download/v${FRP_VER}/frp_sha256_checksums.txt"
  EXPECT=$(grep "  frp_${FRP_VER}_${P}_${A}.tar.gz\$" frp_sha256.txt | cut -d' ' -f1)
  if command -v sha256sum >/dev/null; then ACTUAL=$(sha256sum frp.tar.gz | cut -d' ' -f1)
  else ACTUAL=$(shasum -a 256 frp.tar.gz | cut -d' ' -f1); fi
  rm -f frp_sha256.txt
  [ -n "$EXPECT" ] && [ "$EXPECT" = "$ACTUAL" ] || { echo "!! frp 安装包 sha256 校验失败，已中止"; rm -f frp.tar.gz; exit 1; }
  tar xzf frp.tar.gz && rm -f frp.tar.gz
fi

# ---- 先测 L4 可达与 RTT（NLB 方案的核心指标：每键延迟 ≈ 两段 RTT 之和）-------------
echo "==> L4 预检: $ADDR:$PORT"
if command -v nc >/dev/null 2>&1; then
  if nc -z -w 5 "$ADDR" "$PORT" 2>/dev/null; then echo "    TCP 可达 ✔"; else echo "    ❌ TCP 不可达（DNS/出站443/NLB 监听器）"; fi
fi
if command -v python3 >/dev/null 2>&1; then
  python3 - "$ADDR" "$PORT" <<'PY' || true
import socket, sys, time
host, port = sys.argv[1], int(sys.argv[2]); rtts = []
for _ in range(5):
    t = time.time()
    try:
        s = socket.create_connection((host, port), timeout=5); s.close(); rtts.append((time.time()-t)*1000)
    except Exception as e:
        print(f"    连接失败: {e}"); break
if rtts:
    print(f"    TCP 握手 RTT: min {min(rtts):.0f}ms / avg {sum(rtts)/len(rtts):.0f}ms（设备段+用户段两段相加即每键回显延迟）")
PY
fi

# ---- 组装测试配置 ------------------------------------------------------------
if [ -z "$TOKEN" ]; then
  MODE="链路测试（无token）"
  TOKEN="wrong-token-link-test-$(date +%s)"
else
  MODE="完整登录验证（有token）"
fi
echo "==> 模式: $MODE"
echo "==> 目标: $ADDR:$PORT (tcp + TLS)"

CFG="$DIR/t-$$.toml"; LOG="$DIR/t-$$.log"
umask 077
cat > "$CFG" <<EOF
serverAddr = "$ADDR"
serverPort = $PORT
auth.method = "token"
auth.token = "$TOKEN"
transport.protocol = "tcp"
transport.tls.enable = true
loginFailExit = true

[[proxies]]
name = "linktest-$$"
type = "tcp"
localIP = "127.0.0.1"
localPort = 22
remotePort = 6299
EOF
chmod 600 "$CFG"

# ---- 运行 12 秒采样（macOS 无 timeout 命令，用后台+kill 模式）-----------------
"$BIN" -c "$CFG" > "$LOG" 2>&1 &
PID=$!
sleep 12
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true

# ---- 判定 --------------------------------------------------------------------
echo "------------------------------------------------------------"
if grep -q "token in login doesn't match" "$LOG"; then
  if [ "$HAS_TOKEN" = 0 ]; then
    echo "✅ 链路全通: 请求穿过 NLB 到达 frps，仅 token 被拒（符合预期）"
    echo "   TCP:$PORT → NLB → 目标组 → frps:7000 每一环都正常"
  else
    echo "❌ 链路通，但 token 错误 —— 核对 frps 上的 auth.token"
  fi
elif grep -q "start proxy success" "$LOG"; then
  echo "✅ 完整验证通过: 登录成功 + 测试端口 6299 注册成功"
  echo "   设备可正式接入；JumpServer 资产地址=frps私网IP, 端口=设备映射端口"
elif grep -q "login to server success" "$LOG"; then
  if grep -qi "port already used\|already exists" "$LOG"; then
    echo "✅ 登录成功（测试端口 6299 恰好被占用，不影响结论——认证与链路均正常）"
  else
    echo "✅ 登录成功（未见端口注册日志，链路与认证正常）"
  fi
elif grep -qi "tls\|EOF\|connection reset" "$LOG"; then
  echo "❌ TCP 通但 frp 握手失败——多为 TLS 不匹配:"
  echo "   确认 frps 为 transport.tls.force=true、客户端为 transport.tls.enable=true，且两端 tcpMux 设置一致"
elif grep -qi "i/o timeout\|deadline exceeded\|connection refused\|no such host" "$LOG"; then
  echo "❌ 链路不通，按以下顺序排查:"
  echo "   1) 域名拼写 / NLB 状态 active、监听器 TCP:$PORT 存在"
  echo "   2) 目标组健康: aws elbv2 describe-target-health（unhealthy = frps 未运行或 frps SG 未放行 7000 ← NLB SG）"
  echo "   3) NLB 安全组 $PORT ← 0.0.0.0/0 是否存在"
  echo "   4) 本机出站 $PORT 是否被防火墙拦截"
else
  echo "⚠️ 未匹配到已知结论，原始日志如下:"
fi
echo "------------------------------------------------------------"
tail -5 "$LOG"
rm -f "$CFG" "$LOG"
