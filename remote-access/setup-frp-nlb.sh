#!/usr/bin/env bash
# ============================================================================
# setup-frp-nlb.sh — frp 设备接入入口② AWS 侧一键配置脚本（NLB 方案，L4 TCP 直通）
# 在 CloudShell 或已配置凭证的终端直接运行
#
# 为什么用 NLB：
#   · 设备隧道是长连接 TCP，NLB 在四层原样透传，不解包、不缓冲，交互延迟低
#   · TCP 空闲超时默认 350s，frp 30s 心跳即可保活；后续可增加 UDP 监听器承载 kcp/quic
#   · 加密由 frp 自带 TLS 完成（frpc transport.tls.enable=true，frps transport.tls.force=true）
#
# 自动完成（全部幂等，可重跑续接）:
#   1. 前置检查（实例 / IGW / 公网子网 / VPC BPA；BPA 豁免只建在 NLB 公网子网且需确认）
#   2. NLB 专用安全组 frp-nlb-sg（入站 443 ← 0.0.0.0/0；这是方案唯一的公网开口）
#   3. 目标组 TCP:7000 → frps 实例（Proxy Protocol v2 关闭、保留客户端 IP 开启）
#   4. 面向互联网的 NLB + TCP:443 监听器（跨可用区负载均衡开启）
#   5. frps 安全组放行: 7000 ← frp-nlb-sg；6001-6299 ← JumpServer SG
#   6. 等待目标健康，输出 NLB 域名（即设备端 frpc 的 serverAddr）
#
# 用法:
#   bash setup-frp-nlb.sh -i <frps实例ID> [-j <JumpServer安全组ID>] [-r region] [-p profile]
#                         [-n <NLB名称>] [-l <监听端口>] [-s <公网子网ID,逗号分隔>] [-b]
#   -b: 开启了 VPC Block Public Access 时不询问、直接为 NLB 公网子网创建子网级豁免（默认询问）
#   例: bash setup-frp-nlb.sh -i i-0123456789abcdef0 -j sg-0abcdef1234567890
#
# 已有同名 NLB（如手工建过的 frp-nlb）会被复用并校正属性，不会重建。
# 需要的 IAM 权限: ec2:Describe*, ec2:CreateSecurityGroup, ec2:AuthorizeSecurityGroupIngress,
#   ec2:CreateTags, ec2:DescribeVpcBlockPublicAccess*, ec2:CreateVpcBlockPublicAccessExclusion（仅 BPA 开启时）,
#   elasticloadbalancing:*（Describe/Create/Modify/Register/SetSecurityGroups）,
#   sts:GetCallerIdentity
# ============================================================================
set -euo pipefail

REGION="ap-northeast-1"
PROFILE=""
INSTANCE_ID=""
JMS_SG=""
NLB_NAME="frp-nlb"
TG_NAME="frp-nlb-tg"
NLB_SG_NAME="frp-nlb-sg"
LISTEN_PORT=443
CTRL_PORT=7000
PORT_START=6001
PORT_END=6299
SUBNETS=""
AUTO_BPA=0

usage() {
  echo "用法: $0 -i <frps实例ID> [-j <JumpServer安全组ID>] [-r region] [-p profile] [-n NLB名] [-l 监听端口] [-s 子网ID,子网ID] [-b]"
  echo "  -b  区域开启了 VPC Block Public Access 时，不询问直接为 NLB 公网子网创建子网级豁免"
  exit 1
}
while getopts "i:j:r:p:n:l:s:bh" opt; do
  case $opt in
    i) INSTANCE_ID=$OPTARG ;;
    j) JMS_SG=$OPTARG ;;
    r) REGION=$OPTARG ;;
    p) PROFILE=$OPTARG ;;
    n) NLB_NAME=$OPTARG ;;
    l) LISTEN_PORT=$OPTARG ;;
    s) SUBNETS=$OPTARG ;;
    b) AUTO_BPA=1 ;;
    *) usage ;;
  esac
done
[ -n "$INSTANCE_ID" ] || usage

AWS=(aws); [ -n "$PROFILE" ] && AWS+=(--profile "$PROFILE")
R=(--region "$REGION")

echo "==> 0. 身份与实例预检"
ACCOUNT=$("${AWS[@]}" sts get-caller-identity --query Account --output text)
read -r VPC _ FRPS_IP AZ FRPS_SG <<< "$("${AWS[@]}" ec2 describe-instances "${R[@]}" \
  --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].[VpcId,SubnetId,PrivateIpAddress,Placement.AvailabilityZone,SecurityGroups[0].GroupId]' \
  --output text)"
[ -n "$VPC" ] && [ "$VPC" != "None" ] || { echo "!! 实例 $INSTANCE_ID 不存在或无权限"; exit 1; }
NSG=$("${AWS[@]}" ec2 describe-instances "${R[@]}" --instance-ids "$INSTANCE_ID" \
  --query 'length(Reservations[0].Instances[0].SecurityGroups)' --output text)
[ "$NSG" -gt 1 ] && echo "    ⚠️ 实例挂了 $NSG 个安全组，脚本只操作第一个 ($FRPS_SG)，其余请自查"
PUBIP=$("${AWS[@]}" ec2 describe-instances "${R[@]}" --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
[ "$PUBIP" = "None" ] || echo "    ⚠️ frps 实例带公网 IP ($PUBIP)——方案要求 EC2 无公网 IP，建议释放"
echo "    账号=$ACCOUNT VPC=$VPC AZ=$AZ 私网IP=$FRPS_IP SG=$FRPS_SG"

echo "==> 1. 前置检查: IGW + 公网子网 + VPC BPA"
IGW=$("${AWS[@]}" ec2 describe-internet-gateways "${R[@]}" \
  --filters Name=attachment.vpc-id,Values="$VPC" \
  --query 'InternetGateways[0].InternetGatewayId' --output text)
[ "$IGW" != "None" ] && [ -n "$IGW" ] || { echo "!! VPC $VPC 未挂 Internet Gateway，面向互联网的 NLB 无法工作"; exit 1; }
if [ -z "$SUBNETS" ]; then
  # 公网子网 = 路由表里有指向 IGW 的 0.0.0.0/0 路由的子网（不能看 MapPublicIpOnLaunch，常为 false）
  PUB_RTBS=$("${AWS[@]}" ec2 describe-route-tables "${R[@]}" --filters Name=vpc-id,Values="$VPC" \
    --query "RouteTables[?Routes[?GatewayId=='$IGW' && DestinationCidrBlock=='0.0.0.0/0']].RouteTableId" --output text)
  read -ra PUB_RTB_LIST <<< "$PUB_RTBS"
  CAND_LIST=()
  for rtb in "${PUB_RTB_LIST[@]}"; do
    # shellcheck disable=SC2016  # 反引号是 JMESPath 字面量，不需要 shell 展开
    read -ra RTB_SUBNETS <<< "$("${AWS[@]}" ec2 describe-route-tables "${R[@]}" --route-table-ids "$rtb" \
      --query 'RouteTables[0].Associations[?SubnetId!=`null`].SubnetId' --output text)"
    [ "${#RTB_SUBNETS[@]}" -gt 0 ] && CAND_LIST+=("${RTB_SUBNETS[@]}")
  done
  [ "${#CAND_LIST[@]}" -gt 0 ] || { echo "!! VPC $VPC 没有任何公网子网（路由到 $IGW 的子网），请先创建或用 -s 指定"; exit 1; }
  # 每个 AZ 只能选一个子网
  SUBNETS=""
  PICKED_AZ=" "
  # 去重后逐个检查（兼容 macOS 自带的 bash 3.2，不使用 mapfile）
  for s in $(printf '%s\n' "${CAND_LIST[@]}" | sort -u); do
    SAZ=$("${AWS[@]}" ec2 describe-subnets "${R[@]}" --subnet-ids "$s" --query 'Subnets[0].AvailabilityZone' --output text)
    if [[ "$PICKED_AZ" == *" $SAZ "* ]]; then
      continue
    fi
    PICKED_AZ="$PICKED_AZ$SAZ "
    SUBNETS="${SUBNETS:+$SUBNETS,}$s"
  done
  if [[ "$PICKED_AZ" != *" $AZ "* ]]; then
    echo "    ⚠ 公网子网没有一个在 frps 的 AZ ($AZ)，依赖跨可用区转发（已自动开启）"
  fi
fi
echo "    公网子网: $SUBNETS"
BPA=$("${AWS[@]}" ec2 describe-vpc-block-public-access-options "${R[@]}" \
  --query 'VpcBlockPublicAccessOptions.InternetGatewayBlockMode' --output text 2>/dev/null || echo "off")
if [ "$BPA" != "off" ] && [ "$BPA" != "None" ]; then
  # 面向互联网的 NLB 在 BPA 开启时需要豁免。只对 NLB 所在的公网子网建子网级豁免，
  # 不做 VPC 级豁免；且必须经确认（-b）或交互式回答 y 才创建。
  NEED=()
  for SN in ${SUBNETS//,/ }; do
    EX=$("${AWS[@]}" ec2 describe-vpc-block-public-access-exclusions "${R[@]}" \
      --query "VpcBlockPublicAccessExclusions[?contains(ResourceArn, '${SN}') && State!='deleted-complete'].ExclusionId" \
      --output text 2>/dev/null || true)
    [ -n "$EX" ] && [ "$EX" != "None" ] || NEED+=("$SN")
  done
  if [ ${#NEED[@]} -eq 0 ]; then
    echo "    BPA 已开启（$BPA），所有公网子网已有豁免，继续"
  else
    echo "    该区域开启了 VPC Block Public Access（$BPA）。以下公网子网需要 allow-bidirectional 豁免，NLB 才能接收公网流量:"
    printf '      %s\n' "${NEED[@]}"
    if [ "$AUTO_BPA" != 1 ]; then
      if [ -t 0 ]; then
        read -r -p "    为上述子网创建子网级 BPA 豁免？[y/N] " ANS
        [[ "$ANS" =~ ^[Yy]$ ]] || { echo "!! 未创建豁免，退出。请与网络/安全团队确认后重跑，或加 -b 直接创建"; exit 1; }
      else
        echo "!! 非交互式运行且未指定 -b，不自动创建 BPA 豁免。确认后加 -b 重跑"; exit 1
      fi
    fi
    for SN in "${NEED[@]}"; do
      if ERR=$("${AWS[@]}" ec2 create-vpc-block-public-access-exclusion "${R[@]}" --subnet-id "$SN" \
          --internet-gateway-exclusion-mode allow-bidirectional \
          --tag-specifications "ResourceType=vpc-block-public-access-exclusion,Tags=[{Key=Name,Value=${NLB_NAME}}]" 2>&1); then
        echo "    已为子网 $SN 创建 BPA 豁免（清理时记得删除，见 README 的 Clean up）"
      elif grep -q "AlreadyExists" <<< "$ERR"; then
        echo "    子网 $SN 的豁免已存在，继续"
      else
        echo "!! 子网 $SN 的 BPA 豁免创建失败: $ERR"; exit 1
      fi
    done
  fi
fi

# 参数: $1=安全组ID $2=端口或端口范围 $3=来源（安全组ID 或 CIDR） $4=说明
auth_sg() {
  local src_opt=()
  if [[ "$3" == sg-* ]]; then
    src_opt=(--source-group "$3")
  else
    src_opt=(--cidr "$3")
  fi
  if ERR=$("${AWS[@]}" ec2 authorize-security-group-ingress "${R[@]}" --group-id "$1" \
      --protocol tcp --port "$2" "${src_opt[@]}" 2>&1); then
    echo "    已放行 $1: $2 <- $3 ($4)"
  elif grep -q "InvalidPermission.Duplicate" <<< "$ERR"; then
    echo "    规则已存在 $1: $2 <- $3 ($4)，跳过"
  else
    echo "!! 放行 $1 $2 失败: $ERR"; exit 1
  fi
}

echo "==> 2. NLB 安全组（幂等）"
# 先看是否已有同名 NLB 及其现挂安全组；没建过 SG 的旧 NLB 无法事后挂 SG（AWS 限制），走 CIDR 兜底
NLB_ARN=$("${AWS[@]}" elbv2 describe-load-balancers "${R[@]}" --names "$NLB_NAME" \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || echo "None")
EXIST_NLB_SG=""
if [ "$NLB_ARN" != "None" ] && [ -n "$NLB_ARN" ]; then
  EXIST_NLB_SG=$("${AWS[@]}" elbv2 describe-load-balancers "${R[@]}" --load-balancer-arns "$NLB_ARN" \
    --query 'LoadBalancers[0].SecurityGroups[0]' --output text)
  [ "$EXIST_NLB_SG" = "None" ] && EXIST_NLB_SG=""
fi
NLB_SG=$("${AWS[@]}" ec2 describe-security-groups "${R[@]}" \
  --filters Name=vpc-id,Values="$VPC" Name=group-name,Values="$NLB_SG_NAME" \
  --query 'SecurityGroups[0].GroupId' --output text)
if [ "$NLB_SG" = "None" ] || [ -z "$NLB_SG" ]; then
  NLB_SG=$("${AWS[@]}" ec2 create-security-group "${R[@]}" --vpc-id "$VPC" --group-name "$NLB_SG_NAME" \
    --description "frp device ingress NLB (only public opening of the platform)" \
    --query 'GroupId' --output text)
  "${AWS[@]}" ec2 create-tags "${R[@]}" --resources "$NLB_SG" --tags Key=Name,Value="$NLB_SG_NAME" >/dev/null
  echo "    已创建 $NLB_SG_NAME: $NLB_SG"
else
  echo "    复用 $NLB_SG_NAME: $NLB_SG"
fi
auth_sg "$NLB_SG" "$LISTEN_PORT" "0.0.0.0/0" "设备 frpc 接入（TLS+token 在 frps 校验）"

echo "==> 3. 目标组（幂等）"
TG_ARN=$("${AWS[@]}" elbv2 describe-target-groups "${R[@]}" --names "$TG_NAME" \
  --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || echo "None")
if [ "$TG_ARN" = "None" ] || [ -z "$TG_ARN" ]; then
  # 兼容：已有 NLB 的监听器已经指向别的目标组（如手工建的 frp-nlb-group）则沿用它
  if [ "$NLB_ARN" != "None" ] && [ -n "$NLB_ARN" ]; then
    TG_ARN=$("${AWS[@]}" elbv2 describe-listeners "${R[@]}" --load-balancer-arn "$NLB_ARN" \
      --query "Listeners[?Port==\`$LISTEN_PORT\`].DefaultActions[0].TargetGroupArn | [0]" --output text 2>/dev/null || echo "None")
    [ "$TG_ARN" != "None" ] && [ -n "$TG_ARN" ] && echo "    沿用已有监听器指向的目标组: ${TG_ARN##*/}"
  fi
fi
if [ "$TG_ARN" = "None" ] || [ -z "$TG_ARN" ]; then
  TG_ARN=$("${AWS[@]}" elbv2 create-target-group "${R[@]}" --name "$TG_NAME" --protocol TCP --port "$CTRL_PORT" \
    --vpc-id "$VPC" --target-type instance \
    --health-check-protocol TCP --health-check-interval-seconds 30 \
    --healthy-threshold-count 3 --unhealthy-threshold-count 3 \
    --query 'TargetGroups[0].TargetGroupArn' --output text)
  echo "    已创建目标组 $TG_NAME"
else
  echo "    复用目标组: ${TG_ARN##*/}"
fi
# 关键属性：frps 不解析 Proxy Protocol，必须关；保留客户端 IP 让 frps 日志记录设备真实源 IP
# （保留客户端 IP 需要 frps SG 放行来源 = NLB 安全组；旧 NLB 没挂 SG 时退回 CIDR 放行 + 不保留）
if [ "$NLB_ARN" != "None" ] && [ -n "$NLB_ARN" ] && [ -z "$EXIST_NLB_SG" ]; then
  PRESERVE=false
  echo "    ⚠️ 已有 NLB 创建时未挂安全组，无法保留客户端 IP（frps 日志将只见 NLB 内网地址）"
else
  PRESERVE=true
fi
"${AWS[@]}" elbv2 modify-target-group-attributes "${R[@]}" --target-group-arn "$TG_ARN" --attributes \
  Key=proxy_protocol_v2.enabled,Value=false \
  "Key=preserve_client_ip.enabled,Value=$PRESERVE" \
  Key=deregistration_delay.timeout_seconds,Value=30 >/dev/null
echo "    目标组属性: proxy_protocol_v2=false preserve_client_ip=$PRESERVE"
REG=$("${AWS[@]}" elbv2 describe-target-health "${R[@]}" --target-group-arn "$TG_ARN" \
  --query "TargetHealthDescriptions[?Target.Id=='$INSTANCE_ID'].Target.Id | [0]" --output text 2>/dev/null || echo "None")
if [ "$REG" = "None" ] || [ -z "$REG" ]; then
  "${AWS[@]}" elbv2 register-targets "${R[@]}" --target-group-arn "$TG_ARN" --targets Id="$INSTANCE_ID",Port="$CTRL_PORT"
  echo "    已注册目标 $INSTANCE_ID:$CTRL_PORT"
else
  echo "    目标 $INSTANCE_ID 已注册"
fi

echo "==> 4. NLB（幂等）"
if [ "$NLB_ARN" = "None" ] || [ -z "$NLB_ARN" ]; then
  IFS=',' read -ra SUBNET_LIST <<< "$SUBNETS"
  NLB_ARN=$("${AWS[@]}" elbv2 create-load-balancer "${R[@]}" --name "$NLB_NAME" --type network --scheme internet-facing \
    --ip-address-type ipv4 --subnets "${SUBNET_LIST[@]}" --security-groups "$NLB_SG" \
    --tags Key=Name,Value="$NLB_NAME" Key=Purpose,Value=frp-device-ingress \
    --query 'LoadBalancers[0].LoadBalancerArn' --output text)
  echo "    已创建 NLB: ${NLB_ARN##*loadbalancer/}"
  EXIST_NLB_SG="$NLB_SG"
else
  echo "    复用已有 NLB: ${NLB_ARN##*loadbalancer/}"
  if [ -n "$EXIST_NLB_SG" ] && [ "$EXIST_NLB_SG" != "$NLB_SG" ]; then
    # 旧 NLB 挂的是别的 SG（如 VPC default）：换成专用 SG，收敛公网开口
    "${AWS[@]}" elbv2 set-security-groups "${R[@]}" --load-balancer-arn "$NLB_ARN" --security-groups "$NLB_SG" >/dev/null
    echo "    已把 NLB 安全组从 $EXIST_NLB_SG 换为专用 $NLB_SG"
    EXIST_NLB_SG="$NLB_SG"
  fi
fi
"${AWS[@]}" elbv2 modify-load-balancer-attributes "${R[@]}" --load-balancer-arn "$NLB_ARN" \
  --attributes Key=load_balancing.cross_zone.enabled,Value=true >/dev/null
echo "    等待 NLB active..."
for i in $(seq 1 20); do
  ST=$("${AWS[@]}" elbv2 describe-load-balancers "${R[@]}" --load-balancer-arns "$NLB_ARN" --query 'LoadBalancers[0].State.Code' --output text)
  [ "$ST" = "active" ] && break
  printf "    [%02d/20] %s\r" "$i" "$ST"; sleep 15
done
echo ""
[ "$ST" = "active" ] || { echo "!! NLB 未就绪（$ST），稍后重跑本脚本续接"; exit 1; }
NLB_DNS=$("${AWS[@]}" elbv2 describe-load-balancers "${R[@]}" --load-balancer-arns "$NLB_ARN" --query 'LoadBalancers[0].DNSName' --output text)

echo "==> 5. 监听器 TCP:$LISTEN_PORT（幂等）"
LSN=$("${AWS[@]}" elbv2 describe-listeners "${R[@]}" --load-balancer-arn "$NLB_ARN" \
  --query "Listeners[?Port==\`$LISTEN_PORT\`].ListenerArn | [0]" --output text 2>/dev/null || echo "None")
if [ "$LSN" = "None" ] || [ -z "$LSN" ]; then
  "${AWS[@]}" elbv2 create-listener "${R[@]}" --load-balancer-arn "$NLB_ARN" --protocol TCP --port "$LISTEN_PORT" \
    --default-actions Type=forward,TargetGroupArn="$TG_ARN" >/dev/null
  echo "    已创建监听器 TCP:$LISTEN_PORT -> ${TG_ARN##*/}"
else
  echo "    监听器 TCP:$LISTEN_PORT 已存在"
fi

echo "==> 6. frps 安全组放行"
if [ "$PRESERVE" = true ]; then
  auth_sg "$FRPS_SG" "$CTRL_PORT" "$NLB_SG" "NLB转发frp控制端口"
else
  for s in $(echo "$SUBNETS" | tr ',' ' '); do
    CIDR=$("${AWS[@]}" ec2 describe-subnets "${R[@]}" --subnet-ids "$s" --query 'Subnets[0].CidrBlock' --output text)
    auth_sg "$FRPS_SG" "$CTRL_PORT" "$CIDR" "NLB节点子网(无SG旧NLB兜底)"
  done
fi
if [ -n "$JMS_SG" ]; then
  auth_sg "$FRPS_SG" "$PORT_START-$PORT_END" "$JMS_SG" "JumpServer访问设备映射端口"
else
  echo "    ⚠️ 未提供 -j <JumpServer安全组ID>，请手动放行:"
  echo "    aws ec2 authorize-security-group-ingress ${R[*]} --group-id $FRPS_SG --protocol tcp --port $PORT_START-$PORT_END --source-group <JumpServer-SG>"
fi

echo "==> 7. 等待目标健康（frps 必须已在 $INSTANCE_ID 上监听 $CTRL_PORT）"
for i in $(seq 1 12); do
  TH=$("${AWS[@]}" elbv2 describe-target-health "${R[@]}" --target-group-arn "$TG_ARN" \
    --query "TargetHealthDescriptions[?Target.Id=='$INSTANCE_ID'].TargetHealth.State | [0]" --output text)
  [ "$TH" = "healthy" ] && break
  printf "    [%02d/12] %s\r" "$i" "$TH"; sleep 10
done
echo ""
if [ "$TH" != "healthy" ]; then
  echo "    ⚠️ 目标 $TH：frps 未运行 / 未监听 $CTRL_PORT / frps SG 未放行。健康后设备即可接入，不必重跑"
fi

echo "============================================================"
echo " ✅ AWS 侧配置完成（NLB 方案）"
echo "   NLB 域名      : $NLB_DNS   ← 设备端 frpc 的 serverAddr（端口 $LISTEN_PORT，protocol=tcp，frp 自带 TLS）"
echo "   NLB / 目标组  : ${NLB_ARN##*loadbalancer/} / ${TG_ARN##*/} (目标 $TH)"
echo "   NLB 安全组    : $NLB_SG（$LISTEN_PORT ← 0.0.0.0/0，方案唯一公网开口）"
echo "   frps 私网 IP  : $FRPS_IP     ← JumpServer 资产地址"
echo ""
echo " 下一步:"
echo "   1) 设备端: sudo FRP_TOKEN_FILE=<token文件> bash setup-frp-client.sh $NLB_DNS <映射端口> <设备名>"
echo "      （token 文件位于 frps 实例的 /etc/frp/frp-token，经加密通道分发）"
echo "   2) 本机链路自检: bash test-frp-link.sh $NLB_DNS"
echo "============================================================"
