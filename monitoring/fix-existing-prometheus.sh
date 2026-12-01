#!/usr/bin/env bash
#===============================================================================
# fix-existing-prometheus.sh —— 存量设备接入修复（配合 install-edge-collector.sh）
#
# 适用场景：
#   设备上【已经有】apt/yum 安装的 Prometheus（如 Ubuntu 22.04 自带 2.31）和/或
#   apt 版 prometheus-node-exporter。此时 install-edge-collector.sh 会走
#   "已有 Prometheus，跳过安装" 分支，只打印合并片段，不改任何配置，结果是：
#     · 平台版 node_exporter 起不来（9100 被 apt 版 prometheus-node-exporter 占用，
#       且安装器按 node_exporter.service 命名探测，认不出 apt 版）
#     · prometheus.yml 没有 remote_write —— 从未向 AMP 写过数据
#     · drop-in 注入的凭证环境变量未加载（进程未重启）
#   表现：安装器全部 [✓]，但云端 up{instance="<DEV>"} 查询返回 result: []。
#
#   另一类故障（接入成功后才出现）：设备断网期间 Prometheus 重启，配置加载阶段向
#   Roles Anywhere 取 sigv4 凭证失败 -> exit-code=1；发行版 unit 的 Restart=on-abnormal
#   不覆盖 exit-code，加上 systemd 默认 StartLimitBurst=5/10s，服务永久 failed，
#   网络恢复也不自愈（真实案例：数据中断 4 天）。
#
# 本脚本补齐以上四件事，幂等、可重复执行：
#   1. 卸掉 apt 版 prometheus-node-exporter(+collectors)，释放 9100
#   2. 调用同目录 install-edge-collector.sh（证书/helper/drop-in/凭证自检/平台版 node_exporter）
#   3. 在现有 prometheus.yml 末尾追加 remote_write（sigv4 + write_relabel 设 instance），
#      promtool 校验，失败自动回滚备份
#   4. 写韧性 drop-in 10-resilience.conf（Restart=always / RestartSec=30s /
#      StartLimitIntervalSec=0 / After=network-online.target time-sync.target）
#   5. restart Prometheus（reload 不会加载 drop-in 环境变量），核验凭证注入、Restart 策略与日志
#   已接入但撞上断网 failed 的设备直接重跑本脚本即可：remote_write 已存在会跳过，只补 drop-in 并重启。
#
# 边界（不做的事）：
#   · 不改现有 scrape_configs（只提示缺 9100 抓取 job 时需手工加）
#   · yml 已有【指向其他目标】的 remote_write 时不自动合并，打印片段退出码 2
#   · 不碰 /var/lib/prometheus 本地数据
#
# 用法（设备上 root）：
#   cd <设备包目录>          # 含 device.crt device.key install-edge-collector.sh
#   sudo bash fix-existing-prometheus.sh
#   sudo bash fix-existing-prometheus.sh /path/to/install-edge-collector.sh   # 安装器不在同目录时
# 可选环境变量：
#   PROM_SERVICE=prometheus                  # systemd 服务名
#   PROM_CFG=/etc/prometheus/prometheus.yml  # 配置文件（默认从 unit/ARGS 的 --config.file 推断）
#   KEEP_REGEX='node_.*|up'                  # 上传到 AMP 的指标白名单（write_relabel keep）
#===============================================================================
set -euo pipefail

PROM_SERVICE="${PROM_SERVICE:-prometheus}"
PROM_CFG="${PROM_CFG:-}"
KEEP_REGEX_DEFAULT='node_.*|up'
KEEP_REGEX="${KEEP_REGEX:-$KEEP_REGEX_DEFAULT}"
INSTALLER="${1:-$(dirname "$(readlink -f "$0")")/install-edge-collector.sh}"
BAK=""; APPENDED=0

ok(){ echo "[✓] $*"; }
info(){ echo "[i] $*"; }
warn(){ echo "[!] $*"; }
die(){ echo "[✗] $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "请以 root 执行"
[ -f "$INSTALLER" ] || die "找不到 install-edge-collector.sh：$INSTALLER（放到设备包目录运行，或把路径作为第 1 个参数传入）"
cd "$(dirname "$(readlink -f "$INSTALLER")")"

#--- 0) 从设备包安装器读取本设备参数（由 setup-amp-edge.sh device 生成的头部变量）
getvar(){ grep -m1 -E "^$1=\"" "$INSTALLER" | cut -d'"' -f2; }
DEV=$(getvar DEV); REGION=$(getvar REGION); RW_URL=$(getvar RW_URL)
[ -n "$DEV" ] && [ -n "$REGION" ] && [ -n "$RW_URL" ] || die "无法从 $INSTALLER 读取 DEV/REGION/RW_URL（不是 setup-amp-edge.sh 生成的设备包？）"
info "设备: $DEV | 区域: $REGION"
info "remote_write: $RW_URL"

#--- 1) 前置：必须已有 Prometheus；没有则直接交给安装器（全新安装会自动配置并启动）
if ! systemctl list-unit-files 2>/dev/null | grep -q "^${PROM_SERVICE}\.service"; then
  warn "未检测到 ${PROM_SERVICE}.service —— 这是全新设备，直接运行 install-edge-collector.sh 即可自动完成"
  exec bash "$INSTALLER"
fi
PROM_BIN=$(command -v prometheus || echo /usr/bin/prometheus)
PROMTOOL=$(command -v promtool || echo /usr/bin/promtool)
[ -x "$PROMTOOL" ] || die "找不到 promtool，无法校验配置，不继续（apt 版 prometheus 自带 /usr/bin/promtool）"
PROM_VER=$("$PROM_BIN" --version 2>&1 | head -1 | grep -oE '[0-9]+\.[0-9]+' | head -1)
MAJ=${PROM_VER%%.*}; MIN=${PROM_VER##*.}
if [ "$MAJ" -lt 2 ] || { [ "$MAJ" -eq 2 ] && [ "$MIN" -lt 26 ]; }; then
  die "Prometheus $PROM_VER 不支持 remote_write sigv4（需 ≥ 2.26）。请卸载旧版后运行 install-edge-collector.sh 全新安装"
fi
ok "已有 Prometheus v$PROM_VER（支持 sigv4）"

# 配置文件：优先 unit / EnvironmentFile 里非注释行的 --config.file，否则默认路径
if [ -z "$PROM_CFG" ]; then
  PROM_CFG=$( { systemctl cat "$PROM_SERVICE" 2>/dev/null; cat "/etc/default/$PROM_SERVICE" "/etc/sysconfig/$PROM_SERVICE" 2>/dev/null; } \
    | grep -vE '^[[:space:]]*#' | grep -oE -- '--config\.file[= ]"?[^" ]+' | head -1 | sed -E 's/--config\.file[= ]"?//' || true )
  PROM_CFG="${PROM_CFG:-/etc/prometheus/prometheus.yml}"
fi
[ -f "$PROM_CFG" ] || die "配置文件不存在：$PROM_CFG（用 PROM_CFG=/path 指定）"
info "配置文件: $PROM_CFG"

#--- 2) 清掉 apt 版 node exporter（占 9100；安装器的 node_exporter.service 探测认不出它的命名）
export DEBIAN_FRONTEND=noninteractive
APT_NE_PKGS=()
if command -v dpkg >/dev/null; then
  for p in prometheus-node-exporter prometheus-node-exporter-collectors; do
    dpkg -s "$p" >/dev/null 2>&1 && APT_NE_PKGS+=("$p")
  done
fi
if [ "${#APT_NE_PKGS[@]}" -gt 0 ]; then
  info "检测到 apt 版 node exporter: ${APT_NE_PKGS[*]}，卸载（其 textfile collector 的 apt/smartmon 指标随之移除）"
  systemctl disable --now prometheus-node-exporter 2>/dev/null || true
  apt-get purge -y "${APT_NE_PKGS[@]}"
  systemctl daemon-reload
  ok "apt 版 node exporter 已卸载"
fi
# 9100 若仍被非平台进程占用则不能继续
OCC=$(ss -tlnpH 'sport = :9100' 2>/dev/null | grep -oE 'users:\(\("[^"]+"' | cut -d'"' -f2 | sort -u | tr '\n' ' ' || true)
if [ -n "$OCC" ] && [ "$OCC" != "node_exporter " ]; then
  die "9100 端口被 [$OCC] 占用，请先停掉该进程后重试"
fi

#--- 3) 平台版 node_exporter + 证书/helper/drop-in/凭证自检（交给安装器，幂等）
# 安装器探测条件是 "unit 存在 或 command -v node_exporter"：unit 丢了但二进制在会被误判为已安装而跳过，
# 先删二进制让它完整重装。
if ! [ -f /etc/systemd/system/node_exporter.service ] && [ -x /usr/local/bin/node_exporter ]; then
  warn "node_exporter unit 缺失但二进制存在，删除二进制让安装器完整重装"
  rm -f /usr/local/bin/node_exporter
fi
echo
info "运行 install-edge-collector.sh（末尾打印的\"合并片段\"无需手工处理，本脚本随后自动写入）"
echo "---------------- install-edge-collector.sh ----------------"
bash "$INSTALLER"
echo "-----------------------------------------------------------"
echo
systemctl enable --now node_exporter >/dev/null 2>&1 || true
for _ in $(seq 1 10); do curl -fs 127.0.0.1:9100/metrics >/dev/null 2>&1 && break; sleep 1; done
if curl -fs 127.0.0.1:9100/metrics 2>/dev/null | grep -q '^node_'; then
  ok "node_exporter 运行中（127.0.0.1:9100）"
else
  die "node_exporter 未就绪：journalctl -u node_exporter -n 30 --no-pager"
fi

#--- 4) remote_write：无则追加；已有本设备 URL 则跳过；已有其他目标则交人工
if grep -qE '^[[:space:]]*remote_write:' "$PROM_CFG"; then
  if grep -qF "$RW_URL" "$PROM_CFG"; then
    ok "$PROM_CFG 已包含本设备的 remote_write，跳过写入"
  else
    cat <<SNIPPET
[✗] $PROM_CFG 已存在指向其他目标的 remote_write，本脚本不自动合并（避免破坏现有远端）。
    请手工在现有 remote_write 列表中追加下面一项，然后执行:
      $PROMTOOL check config $PROM_CFG && systemctl restart $PROM_SERVICE

  - url: $RW_URL
    sigv4:
      region: $REGION
      profile: amp-edge
    write_relabel_configs:
      - source_labels: [__name__]
        regex: '$KEEP_REGEX'
        action: keep
      - target_label: instance
        replacement: $DEV
SNIPPET
    exit 2
  fi
else
  BAK="${PROM_CFG}.bak-$(date +%F-%H%M%S)"
  cp -a "$PROM_CFG" "$BAK"
  info "已备份现有配置: $BAK"
  cat >> "$PROM_CFG" <<EOF

# ---- amp-edge: 由 fix-existing-prometheus.sh 追加于 $(date -u +%FT%TZ)，设备 $DEV ----
remote_write:
  - url: $RW_URL
    sigv4:
      region: $REGION
      profile: amp-edge       # 第一道凭证保障，勿删（缺失则 SDK 走环境变量凭证链，易被残留带偏 -> 403）
    write_relabel_configs:
      - source_labels: [__name__]
        regex: '$KEEP_REGEX'  # 只上传主机指标，避免把本地其他 job 全灌进 AMP
        action: keep
      - target_label: instance
        replacement: $DEV     # 设备唯一标识（external_labels 覆盖不了抓取生成的 instance，必须 relabel）
EOF
  if ! "$PROMTOOL" check config "$PROM_CFG"; then
    cp -a "$BAK" "$PROM_CFG"
    die "配置校验失败，已回滚到 $BAK"
  fi
  ok "remote_write 已写入并通过 promtool 校验"
  APPENDED=1
fi
# 现有配置必须在抓 9100，否则 node_* 指标无处可来
if ! grep -qE '(127\.0\.0\.1|localhost):9100' "$PROM_CFG"; then
  warn "$PROM_CFG 中没有抓取 127.0.0.1:9100 的 job —— 需手工在 scrape_configs 加一项 targets: [\"127.0.0.1:9100\"]，否则 AMP 收不到 node_* 指标"
fi

#--- 5) 环境残留（EnvironmentFile 的值会覆盖 drop-in 的 Environment=，把凭证链带偏 -> 403）
# 只输出行号和变量名，不输出值（残留里可能含 AWS_SECRET_ACCESS_KEY，终端回显会进会话录像）
for f in "/etc/default/${PROM_SERVICE}" "/etc/sysconfig/${PROM_SERVICE}"; do
  if [ -f "$f" ] && HITS=$(grep -nE '^[^#]*AWS_(PROFILE|SHARED_CREDENTIALS_FILE|ACCESS_KEY_ID|SECRET_ACCESS_KEY|CONFIG_FILE)' "$f"); then
    while IFS=: read -r ln rest; do
      echo "    line ${ln}: $(grep -oE 'AWS_[A-Z_]+' <<<"$rest" | sort -u | tr '\n' ' ')"
    done <<<"$HITS"
    warn "$f 存在 AWS_* 残留（上方仅列变量名），请改为 AWS_PROFILE=amp-edge 并删除其余项，否则必 403"
  fi
done

#--- 5b) 韧性 drop-in（断网自愈）。新版安装器已写入；旧设备包生成的安装器没有，这里兜底保证存在
#   真实案例：设备断网，Prometheus 启动时取 Roles Anywhere 凭证失败 exit-code=1；发行版 unit 的
#   Restart=on-abnormal 不覆盖 exit-code，加上 StartLimitBurst 默认 5 次/10s，服务永久 failed，数据中断 4 天。
RESIL_CONF="/etc/systemd/system/${PROM_SERVICE}.service.d/10-resilience.conf"
mkdir -p "$(dirname "$RESIL_CONF")"
cat > "$RESIL_CONF" <<'RESIL'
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
ok "韧性 drop-in 已写入: $RESIL_CONF"

#--- 6) restart（reload 不加载 drop-in 环境变量 / Restart 策略）并核验
systemctl daemon-reload
systemctl reset-failed "$PROM_SERVICE" 2>/dev/null || true    # 清掉历史 start-limit 计数
systemctl restart "$PROM_SERVICE"
sleep 2
systemctl is-active --quiet "$PROM_SERVICE" || die "$PROM_SERVICE 启动失败：journalctl -u $PROM_SERVICE -n 50 --no-pager"
ENVLINE=$(systemctl show "$PROM_SERVICE" -p Environment --value)
if echo "$ENVLINE" | grep -q 'AWS_PROFILE=amp-edge' && echo "$ENVLINE" | grep -q 'AWS_CONFIG_FILE=/etc/amp-edge/aws-config'; then
  ok "凭证环境变量已注入进程"
else
  die "drop-in 未生效，当前 Environment: $ENVLINE"
fi
RST=$(systemctl show "$PROM_SERVICE" -p Restart --value)
SLI=$(systemctl show "$PROM_SERVICE" -p StartLimitIntervalUSec --value)
if [ "$RST" = always ] && { [ "$SLI" = 0 ] || [ "$SLI" = infinity ]; }; then
  ok "断网自愈策略已生效（Restart=$RST, StartLimitIntervalUSec=$SLI, RestartUSec=$(systemctl show "$PROM_SERVICE" -p RestartUSec --value)）"
else
  warn "韧性 drop-in 未完全生效（Restart=$RST, StartLimitIntervalUSec=$SLI）——检查 systemctl cat $PROM_SERVICE 中是否有后加载的 drop-in 覆盖了它"
fi
info "等待 20s 观察 remote_write 日志（正常时安静无输出）..."
sleep 20
SINCE=$(date -d '-40 sec' '+%F %T' 2>/dev/null || date '+%F %T')
if journalctl -u "$PROM_SERVICE" --since "$SINCE" --no-pager 2>/dev/null \
   | grep -iE 'level=(error|warn)' | grep -iE 'remote|sigv4|credential|status 40[13]|forbidden|unauthorized'; then
  die "remote_write 报错（上方）。403/401 几乎必是凭证链问题：核对 yml 的 profile: amp-edge、/etc/amp-edge/aws-config、上方残留警告"
fi
ok "重启后 20s 内 remote_write 无错误"

#--- 7) 汇总
QUERY_URL="${RW_URL%/remote_write}/query?query=up%7Binstance%3D%22${DEV}%22%7D"
cat <<DONE

===== 修复完成: $DEV =====
  Prometheus    : v$PROM_VER ($PROM_SERVICE)，配置 $PROM_CFG$( [ "$APPENDED" = 1 ] && echo "，已追加 remote_write（备份 $BAK）" )
  node_exporter : 平台版 v1.11.x，127.0.0.1:9100
  凭证          : IAM Roles Anywhere（profile amp-edge），drop-in 已加载
  断网自愈      : Restart=always / RestartSec=30s / StartLimitIntervalSec=0（$RESIL_CONF）
  上传范围      : 指标名匹配 '$KEEP_REGEX'，instance=$DEV

云端验证（等 1-2 个抓取周期，在有 AWS 凭证的机器上执行）:
  awscurl --service aps --region $REGION "$QUERY_URL"
  期望 result 中出现 "value":[...,"1"]；若仍为 [] 等 1 分钟再查，仍空则看设备日志:
  journalctl -u $PROM_SERVICE --since '5 min ago' --no-pager | grep -iE 'level=(error|warn)'
  （注意：grep 403 会把时间戳 .403Z 也染色，以 level=error 为准）
DONE
