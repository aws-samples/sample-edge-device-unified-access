#!/usr/bin/env bash
#===============================================================================
# setup-amp-edge.sh — AMP 边缘采集接入自动化（运行环境：AWS CloudShell）
#
# 架构：边缘设备 node_exporter + Prometheus(agent) --remote_write+SigV4-->
#       IAM Roles Anywhere(X.509换临时凭证) --> IAM Role(仅aps:RemoteWrite) --> AMP
#
# 用法：
#   bash setup-amp-edge.sh init -w <workspace-id> [-r <region>] [-p <前缀>]
#       一次性云端引导（每账号跑一次）：收紧版IAM策略 + Role + 自建CA
#       + Trust Anchor + Profile + 信任策略SourceArn回填，幂等可重跑
#
#   bash setup-amp-edge.sh device <设备名> [有效期天数,默认365]
#       每设备跑一次：签发设备证书，产出 device-<设备名>.tar.gz
#       （含证书/私钥/设备端一键安装脚本），传到设备后执行安装脚本即完成接入
#
# 需要的权限：iam:CreatePolicy/CreateRole/AttachRolePolicy/UpdateAssumeRolePolicy/
#            GetRole/GetPolicy, rolesanywhere:CreateTrustAnchor/CreateProfile/List*,
#            aps:DescribeWorkspace, sts:GetCallerIdentity
#===============================================================================
set -euo pipefail

PREFIX="amp-edge"                 # 资源命名前缀（-p 覆盖）
WORKDIR="${HOME}/.amp-edge"       # CA与状态目录（CloudShell家目录持久化）
ENVFILE="${WORKDIR}/amp-edge.env"
HELPER_VERSION="1.8.5"            # aws_signing_helper 版本（升级时同步更新下方 SHA256）
SHA_X86="beec9ed1c492d93db809890f16713e3556353294b823c2184ad4e891f1b2b54d"
SHA_ARM="3d131aa888cd56da446f9c6bb460b1f0569f6c7edc74eae6193a2fe3928883ba"

log()  { echo -e "\033[1;32m[✓]\033[0m $*"; }
info() { echo -e "\033[1;34m[i]\033[0m $*"; }
die()  { echo -e "\033[1;31m[✗]\033[0m $*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"; }

#===============================================================================
# init 子命令
#===============================================================================
cmd_init() {
  local WS_ID="" REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
  while getopts "w:r:p:" opt; do
    case $opt in
      w) WS_ID="$OPTARG" ;;
      r) REGION="$OPTARG" ;;
      p) PREFIX="$OPTARG" ;;
      *) die "用法: init -w <workspace-id> [-r <region>] [-p <前缀>]" ;;
    esac
  done
  [ -n "$WS_ID" ]  || die "必须用 -w 指定 AMP workspace ID（如 ws-xxxx-xxxx）"
  [ -n "$REGION" ] || REGION=$(aws configure get region 2>/dev/null || true)
  [ -n "$REGION" ] || die "无法确定 region，请用 -r 指定"
  need aws; need openssl

  #--- 0. 身份确认（防止跑错账号）---
  local ACCT ARN_ME
  ACCT=$(aws sts get-caller-identity --query Account --output text)
  ARN_ME=$(aws sts get-caller-identity --query Arn --output text)
  info "当前身份: ${ARN_ME}"
  read -rp "确认在账号 ${ACCT} / 区域 ${REGION} 执行引导? [y/N] " ok
  [ "${ok,,}" = "y" ] || die "已取消"

  #--- 1. 校验 workspace ---
  local WS_STATUS WS_ARN
  WS_STATUS=$(aws amp describe-workspace --workspace-id "$WS_ID" --region "$REGION" \
              --query 'workspace.status.statusCode' --output text) \
    || die "workspace ${WS_ID} 在 ${REGION} 不存在或无 aps:DescribeWorkspace 权限"
  [ "$WS_STATUS" = "ACTIVE" ] || die "workspace 状态为 ${WS_STATUS}，非 ACTIVE"
  WS_ARN=$(aws amp describe-workspace --workspace-id "$WS_ID" --region "$REGION" \
           --query 'workspace.arn' --output text)
  local RW_URL="https://aps-workspaces.${REGION}.amazonaws.com/workspaces/${WS_ID}/api/v1/remote_write"
  log "workspace ACTIVE: ${WS_ARN}"

  #--- 2. 收紧版 IAM 策略（仅该 workspace 的 RemoteWrite）---
  local POLICY_NAME="${PREFIX}-remotewrite" POLICY_ARN="arn:aws:iam::${ACCT}:policy/${PREFIX}-remotewrite"
  if aws iam get-policy --policy-arn "$POLICY_ARN" >/dev/null 2>&1; then
    log "策略已存在，复用: ${POLICY_ARN}"
  else
    cat > "${WORKDIR:?}.policy.json" <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"aps:RemoteWrite","Resource":"${WS_ARN}"}]}
EOF
    aws iam create-policy --policy-name "$POLICY_NAME" \
      --policy-document "file://${WORKDIR}.policy.json" >/dev/null
    rm -f "${WORKDIR}.policy.json"
    log "已创建收紧版策略（仅限该 workspace）: ${POLICY_ARN}"
  fi

  #--- 3. IAM Role（信任 rolesanywhere，SourceArn 条件在第6步回填）---
  local ROLE_NAME="${PREFIX}-writer" ROLE_ARN
  if ROLE_ARN=$(aws iam get-role --role-name "$ROLE_NAME" --query 'Role.Arn' --output text 2>/dev/null); then
    log "Role 已存在，复用: ${ROLE_ARN}"
  else
    cat > "${WORKDIR}.trust.json" <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
  "Principal":{"Service":"rolesanywhere.amazonaws.com"},
  "Action":["sts:AssumeRole","sts:TagSession","sts:SetSourceIdentity"]}]}
EOF
    ROLE_ARN=$(aws iam create-role --role-name "$ROLE_NAME" \
      --assume-role-policy-document "file://${WORKDIR}.trust.json" \
      --max-session-duration 3600 --query 'Role.Arn' --output text)
    rm -f "${WORKDIR}.trust.json"
    log "已创建 Role: ${ROLE_ARN}"
  fi
  aws iam attach-role-policy --role-name "$ROLE_NAME" --policy-arn "$POLICY_ARN"
  log "策略已附加到 Role"

  #--- 4. 自建 CA（10年，权限锁死）---
  mkdir -p "$WORKDIR"; chmod 700 "$WORKDIR"
  if [ -f "$WORKDIR/ca.crt" ]; then
    log "CA 已存在，复用: $WORKDIR/ca.crt"
  else
    openssl genrsa -out "$WORKDIR/ca.key" 4096 2>/dev/null
    chmod 600 "$WORKDIR/ca.key"
    openssl req -x509 -new -key "$WORKDIR/ca.key" -sha256 -days 3650 \
      -subj "/CN=${PREFIX}-ca/O=EdgeMonitoring" \
      -addext "basicConstraints=critical,CA:TRUE" \
      -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -out "$WORKDIR/ca.crt"
    echo 1000 > "$WORKDIR/ca.srl"
    log "已生成自建 CA（10年）: $WORKDIR/ca.crt"
    info "⚠️  请立即离线备份 $WORKDIR/ca.key —— CloudShell 家目录约120天不活动会被清理"
  fi

  #--- 5. Trust Anchor（导入CA证书，含到期通知）---
  local TA_NAME="${PREFIX}-anchor" TA_ARN
  TA_ARN=$(aws rolesanywhere list-trust-anchors --region "$REGION" \
    --query "trustAnchors[?name=='${TA_NAME}'].trustAnchorArn|[0]" --output text)
  if [ "$TA_ARN" != "None" ] && [ -n "$TA_ARN" ]; then
    log "Trust Anchor 已存在，复用: ${TA_ARN}"
  else
    python3 - "$WORKDIR/ca.crt" "$TA_NAME" > "${WORKDIR}.ta.json" <<'PYEOF'
import json, sys
pem = open(sys.argv[1]).read()
print(json.dumps({"name": sys.argv[2], "enabled": True,
  "source": {"sourceType": "CERTIFICATE_BUNDLE",
             "sourceData": {"x509CertificateData": pem}},
  "notificationSettings": [
    {"event": "CA_CERTIFICATE_EXPIRY", "enabled": True, "threshold": 90},
    {"event": "END_ENTITY_CERTIFICATE_EXPIRY", "enabled": True, "threshold": 30}]}))
PYEOF
    TA_ARN=$(aws rolesanywhere create-trust-anchor --region "$REGION" \
      --cli-input-json "file://${WORKDIR}.ta.json" \
      --query 'trustAnchor.trustAnchorArn' --output text)
    rm -f "${WORKDIR}.ta.json"
    log "已创建 Trust Anchor: ${TA_ARN}"
  fi

  #--- 6. 回填信任策略 SourceArn 条件（防 confused deputy）---
  cat > "${WORKDIR}.trust2.json" <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
  "Principal":{"Service":"rolesanywhere.amazonaws.com"},
  "Action":["sts:AssumeRole","sts:TagSession","sts:SetSourceIdentity"],
  "Condition":{"ArnEquals":{"aws:SourceArn":"${TA_ARN}"}}}]}
EOF
  aws iam update-assume-role-policy --role-name "$ROLE_NAME" \
    --policy-document "file://${WORKDIR}.trust2.json"
  rm -f "${WORKDIR}.trust2.json"
  log "信任策略已回填 SourceArn 条件（仅本 Trust Anchor 可换凭证）"

  #--- 7. Profile ---
  local PF_NAME="${PREFIX}-profile" PF_ARN
  PF_ARN=$(aws rolesanywhere list-profiles --region "$REGION" \
    --query "profiles[?name=='${PF_NAME}'].profileArn|[0]" --output text)
  if [ "$PF_ARN" != "None" ] && [ -n "$PF_ARN" ]; then
    log "Profile 已存在，复用: ${PF_ARN}"
  else
    PF_ARN=$(aws rolesanywhere create-profile --region "$REGION" \
      --name "$PF_NAME" --enabled --role-arns "$ROLE_ARN" \
      --duration-seconds 3600 \
      --query 'profile.profileArn' --output text)
    log "已创建 Profile（会话1小时）: ${PF_ARN}"
  fi

  #--- 8. 落盘状态 ---
  cat > "$ENVFILE" <<EOF
# amp-edge 引导产物 $(date -u +%FT%TZ)
REGION=${REGION}
ACCOUNT_ID=${ACCT}
WS_ID=${WS_ID}
WS_ARN=${WS_ARN}
RW_URL=${RW_URL}
ROLE_ARN=${ROLE_ARN}
TRUST_ANCHOR_ARN=${TA_ARN}
PROFILE_ARN=${PF_ARN}
PREFIX=${PREFIX}
EOF
  chmod 600 "$ENVFILE"
  echo; log "===== 引导完成 ====="
  cat "$ENVFILE"
  echo; info "下一步：为每台设备执行  bash $0 device <设备名>"
}

#===============================================================================
# device 子命令
#===============================================================================
cmd_device() {
  local DEV="${1:-}"; local DAYS="${2:-365}"
  [ -n "$DEV" ] || die "用法: device <设备名> [有效期天数]"
  [[ "$DEV" =~ ^[a-zA-Z0-9._-]+$ ]] || die "设备名仅允许字母数字._-"
  [ -f "$ENVFILE" ] || die "未找到 $ENVFILE，请先运行 init"
  # shellcheck disable=SC1090
  source "$ENVFILE"
  need openssl

  local PKG="${WORKDIR}/devices/${DEV}"
  mkdir -p "$PKG"

  #--- 1. 设备密钥 + CSR + 签发（CN=设备名, clientAuth, CA:FALSE）---
  openssl genrsa -out "$PKG/device.key" 2048 2>/dev/null
  chmod 600 "$PKG/device.key"
  openssl req -new -key "$PKG/device.key" -subj "/CN=${DEV}/O=EdgeMonitoring" -out "$PKG/device.csr"
  cat > "$PKG/ext.cnf" <<'EOF'
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = clientAuth
EOF
  openssl x509 -req -in "$PKG/device.csr" -CA "$WORKDIR/ca.crt" -CAkey "$WORKDIR/ca.key" \
    -CAserial "$WORKDIR/ca.srl" -days "$DAYS" -sha256 -extfile "$PKG/ext.cnf" \
    -out "$PKG/device.crt" 2>/dev/null
  rm -f "$PKG/device.csr" "$PKG/ext.cnf"
  log "已签发设备证书 CN=${DEV}，有效期 ${DAYS} 天"
  openssl x509 -in "$PKG/device.crt" -noout -subject -enddate | sed 's/^/    /'

  #--- 2. 生成设备端安装脚本 ---
  cat > "$PKG/install-edge-collector.sh" <<INSTALLER_EOF
#!/usr/bin/env bash
# 设备端一键接入 AMP（在边缘设备上以 root 执行）
# 设备: ${DEV} | 生成于 $(date -u +%FT%TZ)
set -euo pipefail
DEV="${DEV}"
REGION="${REGION}"
RW_URL="${RW_URL}"
ROLE_ARN="${ROLE_ARN}"
TA_ARN="${TRUST_ANCHOR_ARN}"
PF_ARN="${PROFILE_ARN}"
HELPER_VERSION="${HELPER_VERSION}"
SHA_X86="${SHA_X86}"
SHA_ARM="${SHA_ARM}"
INSTALLER_EOF

  cat >> "$PKG/install-edge-collector.sh" <<'INSTALLER_EOF'
PROM_USER="${PROM_USER:-prometheus}"        # 采集进程运行用户，可用环境变量覆盖
PROM_SERVICE="${PROM_SERVICE:-prometheus}"  # systemd 服务名，可覆盖
CONF_DIR=/etc/amp-edge
BIN=/opt/aws/aws_signing_helper

[ "$(id -u)" = 0 ] || { echo "请以 root 执行"; exit 1; }
cd "$(dirname "$0")"

# 组件版本（经端到端验证的版本，升级前请重新验证）
NE_VERSION="1.11.1"        # node_exporter 最新稳定版
PROM_VERSION="3.13.2"      # Prometheus 当前 LTS（注意 3.x agent 模式用 --agent 标志）
PROM_FRESH=0

# 0) 架构探测（helper 与组件共用）
case "$(uname -m)" in
  x86_64)  ARCH_PATH="X86_64";  SHA="$SHA_X86"; GOARCH="amd64" ;;
  aarch64) ARCH_PATH="Aarch64"; SHA="$SHA_ARM"; GOARCH="arm64" ;;
  *) echo "不支持的架构 $(uname -m)"; exit 1 ;;
esac
command -v curl >/dev/null || { apt-get update -qq && apt-get install -y -qq curl || yum install -y -q curl; }

# 0a) node_exporter：缺则安装（已有则跳过，绑定127.0.0.1不暴露局域网）
if ! systemctl list-unit-files 2>/dev/null | grep -q '^node_exporter\.service' && ! command -v node_exporter >/dev/null; then
  echo "[i] 未检测到 node_exporter，安装 v${NE_VERSION}..."
  NE_TAR="node_exporter-${NE_VERSION}.linux-${GOARCH}.tar.gz"
  curl -fsSL -o "/tmp/${NE_TAR}" \
    "https://github.com/prometheus/node_exporter/releases/download/v${NE_VERSION}/${NE_TAR}"
  curl -fsSL "https://github.com/prometheus/node_exporter/releases/download/v${NE_VERSION}/sha256sums.txt" \
    | grep "  ${NE_TAR}\$" | sed "s|  ${NE_TAR}|  /tmp/${NE_TAR}|" | sha256sum -c - \
    || { echo "node_exporter sha256 校验失败"; exit 1; }
  tar -xzf "/tmp/${NE_TAR}" -C /tmp
  install -m 755 "/tmp/node_exporter-${NE_VERSION}.linux-${GOARCH}/node_exporter" /usr/local/bin/
  id node_exporter >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin node_exporter
  cat > /etc/systemd/system/node_exporter.service <<'NEUNIT'
[Unit]
Description=Prometheus Node Exporter
After=network-online.target
[Service]
User=node_exporter
# 仅本机可抓取；systemd collector 建议按需加 --collector.systemd.unit-include 白名单
ExecStart=/usr/local/bin/node_exporter --web.listen-address=127.0.0.1:9100 --collector.systemd
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
NEUNIT
  systemctl daemon-reload && systemctl enable --now node_exporter
  rm -rf "/tmp/${NE_TAR}" "/tmp/node_exporter-${NE_VERSION}.linux-${GOARCH}"
  echo "[✓] node_exporter v${NE_VERSION} 已安装并启动"
else
  echo "[✓] node_exporter 已存在，跳过安装"
fi

# 0b) Prometheus：缺则安装 agent 模式（已有则完全不动，仅在最后打印合并片段）
if ! systemctl list-unit-files 2>/dev/null | grep -q "^${PROM_SERVICE}\.service" && ! command -v prometheus >/dev/null; then
  echo "[i] 未检测到 Prometheus，安装 v${PROM_VERSION}（agent 模式）..."
  P_TAR="prometheus-${PROM_VERSION}.linux-${GOARCH}.tar.gz"
  curl -fsSL -o "/tmp/${P_TAR}" \
    "https://github.com/prometheus/prometheus/releases/download/v${PROM_VERSION}/${P_TAR}"
  curl -fsSL "https://github.com/prometheus/prometheus/releases/download/v${PROM_VERSION}/sha256sums.txt" \
    | grep "  ${P_TAR}\$" | sed "s|  ${P_TAR}|  /tmp/${P_TAR}|" | sha256sum -c - \
    || { echo "prometheus sha256 校验失败"; exit 1; }
  tar -xzf "/tmp/${P_TAR}" -C /tmp
  install -m 755 "/tmp/prometheus-${PROM_VERSION}.linux-${GOARCH}/prometheus" /usr/local/bin/
  install -m 755 "/tmp/prometheus-${PROM_VERSION}.linux-${GOARCH}/promtool"   /usr/local/bin/
  id "$PROM_USER" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "$PROM_USER"
  mkdir -p /etc/prometheus /var/lib/prometheus-agent
  chown "$PROM_USER":"$PROM_USER" /var/lib/prometheus-agent
  # 全新安装 -> 直接生成完整配置（含 sigv4），消灭人工合并环节
  cat > /etc/prometheus/prometheus.yml <<PROMCFG
global:
  scrape_interval: 30s
scrape_configs:
  - job_name: node
    static_configs:
      - targets: ["127.0.0.1:9100"]
    relabel_configs:
      - target_label: instance
        replacement: ${DEV}       # 设备唯一标识（external_labels 无法覆盖抓取生成的 instance，必须用 relabel）
remote_write:
  - url: ${RW_URL}
    sigv4:
      region: ${REGION}
      profile: amp-edge       # 第一道凭证保障，勿删
PROMCFG
  chown "$PROM_USER":"$PROM_USER" /etc/prometheus/prometheus.yml
  cat > "/etc/systemd/system/${PROM_SERVICE}.service" <<PROMUNIT
[Unit]
Description=Prometheus Agent (AMP remote_write)
# sigv4 凭证（Roles Anywhere）在配置加载阶段获取，断网/时钟未同步时取不到会 exit 1，所以等网络与时钟就绪再起
After=network-online.target time-sync.target
Wants=network-online.target
# 取消 "10s 内失败 5 次即永久 failed" 的默认上限，长时间断网恢复后仍能自愈
StartLimitIntervalSec=0
[Service]
User=${PROM_USER}
ExecStart=/usr/local/bin/prometheus --agent \\
  --config.file=/etc/prometheus/prometheus.yml \\
  --storage.agent.path=/var/lib/prometheus-agent \\
  --web.listen-address=127.0.0.1:9090
Restart=always
RestartSec=30
[Install]
WantedBy=multi-user.target
PROMUNIT
  systemctl daemon-reload
  rm -rf "/tmp/${P_TAR}" "/tmp/prometheus-${PROM_VERSION}.linux-${GOARCH}"
  PROM_FRESH=1
  echo "[✓] Prometheus v${PROM_VERSION} 已安装（agent 模式，配置已自动生成）"
else
  echo "[✓] Prometheus 已存在，跳过安装（不会改动你现有的配置）"
fi

# 1) 按架构安装 aws_signing_helper 并校验
mkdir -p /opt/aws
if [ ! -x "$BIN" ]; then
  curl -fsSL -o "$BIN" \
    "https://rolesanywhere.amazonaws.com/releases/${HELPER_VERSION}/${ARCH_PATH}/Linux/Amzn2023/aws_signing_helper"
  echo "${SHA}  ${BIN}" | sha256sum -c - || { echo "sha256 校验失败"; rm -f "$BIN"; exit 1; }
  chmod 755 "$BIN"
fi
"$BIN" version >/dev/null 2>&1 || "$BIN" --version >/dev/null 2>&1 \
  || { echo "helper 无法运行（Amzn2023 构建与本机不兼容），需从 GitHub 源码编译"; exit 1; }
echo "[✓] aws_signing_helper 就绪"

# 2) 安装证书与私钥（私钥600，目录750，属主为采集用户）
id "$PROM_USER" >/dev/null 2>&1 || { echo "用户 $PROM_USER 不存在，用 PROM_USER=xxx 重试"; exit 1; }
mkdir -p "$CONF_DIR"
install -m 640 -o "$PROM_USER" -g "$PROM_USER" device.crt "$CONF_DIR/device.crt"
install -m 600 -o "$PROM_USER" -g "$PROM_USER" device.key "$CONF_DIR/device.key"
chown "$PROM_USER":"$PROM_USER" "$CONF_DIR"; chmod 750 "$CONF_DIR"

# 3) 写 AWS profile（credential_process 指向 helper）
cat > "$CONF_DIR/aws-config" <<CFG
[profile amp-edge]
credential_process = $BIN credential-process --certificate $CONF_DIR/device.crt --private-key $CONF_DIR/device.key --trust-anchor-arn $TA_ARN --profile-arn $PF_ARN --role-arn $ROLE_ARN
region = $REGION
CFG
chown "$PROM_USER":"$PROM_USER" "$CONF_DIR/aws-config"; chmod 640 "$CONF_DIR/aws-config"

# 4) 给 Prometheus 服务注入环境变量（drop-in，不动原 unit）
mkdir -p "/etc/systemd/system/${PROM_SERVICE}.service.d"
cat > "/etc/systemd/system/${PROM_SERVICE}.service.d/amp-edge.conf" <<DROPIN
[Service]
Environment="AWS_CONFIG_FILE=$CONF_DIR/aws-config"
Environment="AWS_SDK_LOAD_CONFIG=1"
Environment="AWS_PROFILE=amp-edge"
DROPIN
# 4a) 韧性 drop-in：防止断网后 Prometheus 永久 failed（真实案例：设备断网 4 天数据中断）
#   - sigv4 凭证在配置加载阶段向 rolesanywhere.<region>.amazonaws.com 获取，断网时失败 -> exit-code=1
#   - 发行版 unit 多为 Restart=on-abnormal，不覆盖 exit-code 退出 -> 崩了不重启
#   - systemd 默认 StartLimitBurst=5/10s，长时间断网时重试几次就彻底放弃
cat > "/etc/systemd/system/${PROM_SERVICE}.service.d/10-resilience.conf" <<'RESIL'
[Unit]
# 等网络与时钟就绪再启动（时钟偏差过大 SigV4 也会被拒）
After=network-online.target time-sync.target
Wants=network-online.target
# 取消重试次数上限：断网数小时后恢复仍能自愈
StartLimitIntervalSec=0

[Service]
# 覆盖主 unit 的 on-abnormal：任何退出（含配置加载失败 exit-code=1）都重启；systemctl stop 不受影响
Restart=always
# 失败后 30s 再试，避免断网期间狂刷日志
RestartSec=30s
RESIL
systemctl daemon-reload

# 4b) 检测环境残留（EnvironmentFile 会覆盖上面的 drop-in，必须人工处理）
# 只输出行号和变量名，不输出值：残留里可能有 AWS_SECRET_ACCESS_KEY，
# 终端回显会进入 JumpServer 会话录像。
show_aws_var_names() {  # stdin: grep -n 输出；stdout: "    line N: VAR VAR"
  while IFS=: read -r ln rest; do
    names=$(grep -oE 'AWS_[A-Z_]+' <<<"$rest" | sort -u | tr '\n' ' ')
    echo "    line ${ln}: ${names}"
  done
}
CONFLICT=0
for f in "/etc/default/${PROM_SERVICE}" "/etc/sysconfig/${PROM_SERVICE}"; do
  if [ -f "$f" ] && HITS=$(grep -nE 'AWS_(PROFILE|SHARED_CREDENTIALS_FILE|ACCESS_KEY_ID|SECRET_ACCESS_KEY|CONFIG_FILE)' "$f" 2>/dev/null); then
    echo "[!] ⚠️  检测到 $f 中存在 AWS_* 环境残留（仅显示变量名，不显示值）:"
    show_aws_var_names <<<"$HITS"
    CONFLICT=1
  fi
done
if HITS=$(systemctl cat "${PROM_SERVICE}" 2>/dev/null \
   | awk '/^# \//{skip = ($0 ~ /amp-edge\.conf/)} !skip' \
   | grep -nE 'Environment(File)?=.*AWS_'); then
  echo "[!] ⚠️  检测到 unit 文件中存在 AWS_* 环境定义（仅显示变量名，不显示值）:"
  show_aws_var_names <<<"$HITS"
  CONFLICT=1
fi
if [ "$CONFLICT" = 1 ]; then
  cat <<'WARN'
[!] ==========================================================================
[!] systemd 规则：EnvironmentFile 的值会覆盖 drop-in 的 Environment=，
[!] 残留的 AWS_PROFILE / AWS_SHARED_CREDENTIALS_FILE 会把凭证链引向错误路径(403)。
[!] 请处理上述残留：改为 AWS_PROFILE=amp-edge，注释/删除 AWS_SHARED_CREDENTIALS_FILE。
[!] 若残留指向旧的静态 AK/SK 文件：请同时到 IAM 禁用/删除该 Access Key 并清除文件。
[!] ==========================================================================
WARN
fi

# 5) 凭证链自检（以采集用户身份直接调 helper）
echo "[i] 验证凭证链..."
CRED_JSON=$(sudo -u "$PROM_USER" "$BIN" credential-process \
  --certificate "$CONF_DIR/device.crt" --private-key "$CONF_DIR/device.key" \
  --trust-anchor-arn "$TA_ARN" --profile-arn "$PF_ARN" --role-arn "$ROLE_ARN")
echo "$CRED_JSON" | grep -q AccessKeyId && echo "[✓] Roles Anywhere 凭证获取成功" \
  || { echo "[✗] 凭证获取失败：$CRED_JSON"; exit 1; }

# 6) 收尾：全新安装 -> 自动校验并启动；已有 Prometheus -> 打印合并片段
if [ "$PROM_FRESH" = 1 ]; then
  promtool check config /etc/prometheus/prometheus.yml
  systemctl enable --now "${PROM_SERVICE}"
  sleep 3; systemctl restart "${PROM_SERVICE}"   # 确保吃到 drop-in 环境变量
  cat <<SNIPPET

===== 全新安装完成，配置已自动生成并启动，无需手工合并 =====
===== 验证:
  journalctl -u ${PROM_SERVICE} -f     # 不应出现 401/403
  systemctl show ${PROM_SERVICE} -p Restart -p RestartUSec -p StartLimitIntervalUSec   # 应为 always / 30s / 0（断网自愈）
  # 若仍 403：几乎必是凭证被环境残留带偏——核对上方环境残留警告
  # Grafana/awscurl 查询: up{instance="${DEV}"} 应为 1
SNIPPET
else
  cat <<SNIPPET

===== 检测到已有 Prometheus：将以下内容合入 prometheus.yml 后执行:
=====   promtool check config <配置文件> && systemctl restart ${PROM_SERVICE}
=====   （必须 restart 而非 reload：drop-in 的凭证环境变量和断网自愈 Restart 策略只在重启时生效）
# 1) 在抓取 node_exporter 的 job 里加 relabel（注意：external_labels 无法覆盖
#    抓取自动生成的 instance 标签，必须用 relabel_configs）:
scrape_configs:
  - job_name: node
    static_configs:
      - targets: ["127.0.0.1:9100"]
    relabel_configs:
      - target_label: instance
        replacement: ${DEV}   # ← 每台设备唯一
# 2) remote_write:
remote_write:
  - url: ${RW_URL}
    sigv4:
      region: ${REGION}
      profile: amp-edge       # ← 必须保留！第一道凭证保障，缺失则SDK走环境变量凭证链(易被残留带偏->403)

===== 验证:
  journalctl -u ${PROM_SERVICE} -f     # 不应出现 401/403
  systemctl show ${PROM_SERVICE} -p Restart -p RestartUSec -p StartLimitIntervalUSec   # 应为 always / 30s / 0（断网自愈）
  # 若仍 403：几乎必是凭证被环境残留带偏——核对 yml 的 profile 行 + 上方环境残留警告
  # Grafana/awscurl 查询: up{instance="${DEV}"} 应为 1
===== 建议: node_exporter 加 --collector.systemd.unit-include 白名单控制系列数
SNIPPET
fi
echo "[✓] 设备端安装完成"
INSTALLER_EOF
  chmod +x "$PKG/install-edge-collector.sh"

  #--- 3. 打包 ---
  local TARBALL="${WORKDIR}/devices/device-${DEV}.tar.gz"
  tar -czf "$TARBALL" -C "${WORKDIR}/devices" "$DEV"
  log "设备包已生成: ${TARBALL}"
  echo
  info "传输到设备（示例）: scp ${TARBALL} user@device:/tmp/"
  info "设备上执行:  tar xzf /tmp/device-${DEV}.tar.gz && cd ${DEV} && sudo bash install-edge-collector.sh"
  info "⚠️  包内含私钥——传输后请删除本地与传输途中的副本；证书 ${DAYS} 天后到期需重签"
}

#===============================================================================
case "${1:-}" in
  init)   shift; cmd_init "$@" ;;
  device) shift; cmd_device "$@" ;;
  *) sed -n '2,20p' "$0"; exit 1 ;;
esac
