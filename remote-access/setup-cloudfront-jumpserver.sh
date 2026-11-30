#!/usr/bin/env bash
# setup-cloudfront-jumpserver.sh
# 为已有的 JumpServer EC2（私有子网）配置 CloudFront VPC Origin 入口
# 流程已在亚太东京区域端到端验证
#
# 用法:
#   bash setup-cloudfront-jumpserver.sh [-p <aws_profile>] -r <region> -i <jumpserver_instance_id>
#        [-P <http_port>] [-g <sg_id>]
#        [-d <自定义域名> -c <ACM 证书 ARN，须在 us-east-1>]   # 推荐：查看器侧最低 TLSv1.2_2021
#        [-w <WAF Web ACL ARN，CLOUDFRONT 作用域>]               # 推荐：七层防护
#        [-l <日志桶域名，如 my-logs.s3.amazonaws.com>]          # 推荐：访问日志（桶需启用 ACL）
# 示例:
#   bash setup-cloudfront-jumpserver.sh -r ap-northeast-1 -i i-0123456789abcdef0 \
#     -d bastion.example.com -c arn:aws:acm:us-east-1:111122223333:certificate/EXAMPLE \
#     -w arn:aws:wafv2:us-east-1:111122223333:global/webacl/EXAMPLE/EXAMPLE \
#     -l my-cf-logs.s3.amazonaws.com
#   # AWS CloudShell 中可省略 -p（使用当前控制台登录身份）
#
# 安全基线说明:
#   · 不带 -d/-c 时使用 CloudFront 默认证书（*.cloudfront.net），查看器侧最低 TLS 版本固定为 TLSv1 且不可调整，
#     仅建议用于测试。生产环境请使用自定义域名和 ACM 证书（脚本设置 MinimumProtocolVersion=TLSv1.2_2021）。
#   · 回源为 HTTP：流量经 VPC Origin 在 VPC 内的托管网络接口到达私有子网中的实例，不经过公网，
#     且实例端口只对 CloudFront-VPCOrigins-Service-SG 开放。若要求链路全程 TLS，请为 JumpServer 配置
#     与源站域名匹配的受信任证书，并把 VPC Origin 改为 https-only。
#   · 复用已存在的 Distribution 时，-d/-c/-w/-l 不会被应用，请在控制台核对。
#
# Windows 用户: 请在 AWS CloudShell（推荐）或 WSL 中运行。
# 不要用 Git Bash —— MSYS 路径转换会破坏 file:// 参数，导致创建 Distribution 失败。
#
# 脚本做的事:
#   1. 预检: 实例运行中 / VPC 挂有 IGW / VPC DNS 属性已启用（False 会阻断并给出修复命令）
#   2. 创建 CloudFront VPC Origin 指向该实例 (HTTP <port>)，轮询等待 Deployed (5-15 分钟)
#      —— 已存在同名 VPC Origin 时自动复用，脚本可安全重跑
#   3. 创建 CloudFront Distribution (WebSocket 兼容: CachingDisabled + AllViewerExceptHostHeader)
#      —— 已存在指向同一 VPC Origin 的 Distribution 时自动复用
#   4. 放行 JumpServer 安全组 <port> 端口 <- CloudFront-VPCOrigins-Service-SG (幂等)
#   5. 输出 CloudFront 域名，以及 JumpServer 的 DOMAINS 与 Endpoint.host 配置指引
set -euo pipefail

PORT=80
PROFILE=""
SG_OVERRIDE=""
ALIAS=""
CERT_ARN=""
WEB_ACL_ARN=""
LOG_BUCKET=""
while getopts "p:r:i:P:g:d:c:w:l:" opt; do
  case $opt in
    p) PROFILE=$OPTARG ;;
    r) REGION=$OPTARG ;;
    i) INSTANCE=$OPTARG ;;
    P) PORT=$OPTARG ;;
    g) SG_OVERRIDE=$OPTARG ;;
    d) ALIAS=$OPTARG ;;
    c) CERT_ARN=$OPTARG ;;
    w) WEB_ACL_ARN=$OPTARG ;;
    l) LOG_BUCKET=$OPTARG ;;
    *) exit 1 ;;
  esac
done
: "${REGION:?用 -r 指定区域, 如 ap-northeast-1}"
: "${INSTANCE:?用 -i 指定 JumpServer 实例 ID}"
if [ -n "$ALIAS" ] || [ -n "$CERT_ARN" ]; then
  [ -n "$ALIAS" ] && [ -n "$CERT_ARN" ] || { echo "!! -d 与 -c 必须同时提供"; exit 1; }
  case "$CERT_ARN" in
    arn:aws:acm:us-east-1:*) ;;
    *) echo "!! CloudFront 只能使用 us-east-1 区域的 ACM 证书"; exit 1 ;;
  esac
fi
case "$LOG_BUCKET" in
  ""|*.s3.amazonaws.com) ;;
  *) echo "!! -l 需要桶域名格式，如 my-logs.s3.amazonaws.com"; exit 1 ;;
esac

# -p 可选: 本地多账号环境用 -p 指定目标账号的 profile；CloudShell 等环境凭证场景省略
AWS=(aws); [ -n "$PROFILE" ] && AWS+=(--profile "$PROFILE")
R=(--region "$REGION")

echo "==> 0. 身份确认"
"${AWS[@]}" sts get-caller-identity --query '{Account:Account,Arn:Arn}' --output text
ACCOUNT=$("${AWS[@]}" sts get-caller-identity --query Account --output text)

echo "==> 1. 预检: 实例状态与网络信息"
# 字段分开查询，避免 PrivateDnsName 为空时 read 字段错位
read -r STATE VPC <<< "$("${AWS[@]}" ec2 describe-instances "${R[@]}" --instance-ids "$INSTANCE" \
  --query 'Reservations[0].Instances[0].[State.Name,VpcId]' --output text)"
DNSNAME=$("${AWS[@]}" ec2 describe-instances "${R[@]}" --instance-ids "$INSTANCE" \
  --query 'Reservations[0].Instances[0].PrivateDnsName' --output text)
SG_LIST=$("${AWS[@]}" ec2 describe-instances "${R[@]}" --instance-ids "$INSTANCE" \
  --query 'Reservations[0].Instances[0].SecurityGroups[].GroupId' --output text)
echo "    state=$STATE vpc=$VPC dns=$DNSNAME sgs=$SG_LIST"
[ "$STATE" = "running" ] || { echo "!! 实例不是 running 状态"; exit 1; }
if [ -z "$DNSNAME" ] || [ "$DNSNAME" = "None" ]; then
  echo "!! 实例没有私有 DNS 名（通常因 VPC 未开 enableDnsHostnames），先修复 DNS 属性后重跑"; exit 1
fi

# 安全组: 单个自动使用；多个必须用 -g 明确指定（避免放行到错误的组）
if [ -n "$SG_OVERRIDE" ]; then
  SG=$SG_OVERRIDE
else
  SG_COUNT=$(wc -w <<< "$SG_LIST" | tr -d ' ')
  if [ "$SG_COUNT" -eq 1 ]; then
    SG=$SG_LIST
  else
    echo "!! 实例挂有 $SG_COUNT 个安全组: $SG_LIST"
    echo "   请用 -g <sg-id> 指定 JumpServer 监听 $PORT 端口对应的安全组后重跑"; exit 1
  fi
fi
echo "    使用安全组: $SG"

# VPC Origins 硬性要求: VPC 必须挂有 IGW (即使实例在私有子网)
IGW_COUNT=$("${AWS[@]}" ec2 describe-internet-gateways "${R[@]}" \
  --filters Name=attachment.vpc-id,Values="$VPC" \
  --query 'length(InternetGateways)' --output text)
[ "$IGW_COUNT" -ge 1 ] || { echo "!! VPC $VPC 未挂 IGW，VPC Origins 无法工作。先给 VPC 挂一个 IGW（不需要改私有子网路由）"; exit 1; }

# DNS 属性: 两项必须为 True，否则阻断（VPC Origins 前置条件）
DNS_FAIL=0
for ATTR in enableDnsSupport enableDnsHostnames; do
  VAL=$("${AWS[@]}" ec2 describe-vpc-attribute "${R[@]}" --vpc-id "$VPC" --attribute "$ATTR" \
    --query '*.Value' --output text 2>/dev/null || echo unknown)
  echo "    $ATTR=$VAL"
  [ "$VAL" = "True" ] || DNS_FAIL=1
done
[ "$DNS_FAIL" -eq 0 ] || { echo "!! VPC DNS 属性未启用，先执行: aws ec2 modify-vpc-attribute --vpc-id $VPC --enable-dns-support 以及 --enable-dns-hostnames，再重跑"; exit 1; }

echo "==> 2. 创建 VPC Origin (指向 $INSTANCE:$PORT)"
VO_NAME="jumpserver-vpc-origin"
VO_ID=$("${AWS[@]}" cloudfront list-vpc-origins \
  --query "VpcOriginList.Items[?Name=='$VO_NAME'] | [0].Id" --output text 2>/dev/null || echo None)
if [ -n "$VO_ID" ] && [ "$VO_ID" != "None" ]; then
  echo "    发现已存在的同名 VPC Origin: $VO_ID，复用（如它并非指向本实例，请先在控制台删除或改名后重跑）"
else
  VO_ID=$("${AWS[@]}" cloudfront create-vpc-origin \
    --vpc-origin-endpoint-config "Name=$VO_NAME,Arn=arn:aws:ec2:$REGION:$ACCOUNT:instance/$INSTANCE,HTTPPort=$PORT,HTTPSPort=443,OriginProtocolPolicy=http-only,OriginSslProtocols={Quantity=1,Items=[TLSv1.2]}" \
    --query 'VpcOrigin.Id' --output text)
  echo "    $VO_ID (Deploying, 实测约 12 分钟)"
fi

ST=$("${AWS[@]}" cloudfront get-vpc-origin --id "$VO_ID" --query 'VpcOrigin.Status' --output text)
if [ "$ST" != "Deployed" ]; then
  echo "    当前状态 $ST，开始轮询..."
  for i in $(seq 1 40); do
    sleep 30
    ST=$("${AWS[@]}" cloudfront get-vpc-origin --id "$VO_ID" --query 'VpcOrigin.Status' --output text)
    echo "    [$((i*30))s] $ST"
    [ "$ST" = "Deployed" ] && break
  done
fi
[ "$ST" = "Deployed" ] || {
  echo "!! VPC Origin 20 分钟未就绪（当前 $ST）。已创建的 VPC Origin ($VO_ID) 不会丢失；"
  echo "   稍后用相同参数重跑本脚本即可 —— 脚本会自动复用它并从这里继续。"; exit 1; }

echo "==> 3. 创建 Distribution"
# 幂等: 若已有 Distribution 指向该 VPC Origin 则复用
EXIST=$("${AWS[@]}" cloudfront list-distributions \
  --query "DistributionList.Items[?Origins.Items[?VpcOriginConfig.VpcOriginId=='$VO_ID']] | [0].[Id,DomainName]" \
  --output text 2>/dev/null || echo None)
if [ -n "$EXIST" ] && [ "$EXIST" != "None" ]; then
  read -r CF_ID CF_DOMAIN <<< "$EXIST"
  echo "    发现已存在指向 $VO_ID 的 Distribution: $CF_ID，复用"
else
  if [ -n "$CERT_ARN" ]; then
    ALIASES_JSON="{ \"Quantity\": 1, \"Items\": [\"$ALIAS\"] }"
    VIEWER_CERT_JSON="{ \"ACMCertificateArn\": \"$CERT_ARN\", \"SSLSupportMethod\": \"sni-only\", \"MinimumProtocolVersion\": \"TLSv1.2_2021\" }"
  else
    ALIASES_JSON='{ "Quantity": 0 }'
    VIEWER_CERT_JSON='{ "CloudFrontDefaultCertificate": true, "MinimumProtocolVersion": "TLSv1" }'
    echo "    ⚠ 未提供 -d/-c：使用默认证书，查看器侧最低 TLS 版本为 TLSv1，仅建议用于测试"
  fi
  if [ -n "$LOG_BUCKET" ]; then
    LOGGING_JSON="{ \"Enabled\": true, \"IncludeCookies\": false, \"Bucket\": \"$LOG_BUCKET\", \"Prefix\": \"jumpserver/\" }"
  else
    LOGGING_JSON='{ "Enabled": false, "IncludeCookies": false, "Bucket": "", "Prefix": "" }'
    echo "    ⚠ 未提供 -l：未开启访问日志，建议在控制台补开"
  fi
  [ -n "$WEB_ACL_ARN" ] || echo "    ⚠ 未提供 -w：未关联 WAF，建议在控制台关联 Web ACL"
  CFG=$(mktemp)
  cat > "$CFG" <<EOF
{
  "CallerReference": "jumpserver-$(date +%s)",
  "Comment": "JumpServer bastion via VPC Origin",
  "Enabled": true,
  "Origins": { "Quantity": 1, "Items": [ {
    "Id": "jumpserver-origin",
    "DomainName": "$DNSNAME",
    "VpcOriginConfig": { "VpcOriginId": "$VO_ID", "OriginReadTimeout": 60, "OriginKeepaliveTimeout": 30 },
    "CustomHeaders": { "Quantity": 0 }, "ConnectionAttempts": 3, "ConnectionTimeout": 10
  } ] },
  "DefaultCacheBehavior": {
    "TargetOriginId": "jumpserver-origin",
    "ViewerProtocolPolicy": "redirect-to-https",
    "AllowedMethods": { "Quantity": 7,
      "Items": ["GET","HEAD","OPTIONS","PUT","POST","PATCH","DELETE"],
      "CachedMethods": { "Quantity": 2, "Items": ["GET","HEAD"] } },
    "CachePolicyId": "4135ea2d-6df8-44a3-9df3-4b5a84be39ad",
    "OriginRequestPolicyId": "b689b0a8-53d0-40ab-baf2-68738e2966ac",
    "Compress": true
  },
  "Aliases": $ALIASES_JSON,
  "ViewerCertificate": $VIEWER_CERT_JSON,
  "Logging": $LOGGING_JSON,
  "WebACLId": "$WEB_ACL_ARN",
  "PriceClass": "PriceClass_200",
  "HttpVersion": "http2",
  "IsIPV6Enabled": false
}
EOF
  read -r CF_DOMAIN CF_ID <<< "$("${AWS[@]}" cloudfront create-distribution \
    --distribution-config "file://$CFG" \
    --query 'Distribution.[DomainName,Id]' --output text)"
  rm -f "$CFG"
fi
echo "    id=$CF_ID domain=$CF_DOMAIN"

echo "==> 4. 放行安全组: $SG :$PORT <- CloudFront-VPCOrigins-Service-SG"
CF_SG=$("${AWS[@]}" ec2 describe-security-groups "${R[@]}" \
  --filters Name=vpc-id,Values="$VPC" Name=group-name,Values=CloudFront-VPCOrigins-Service-SG \
  --query 'SecurityGroups[0].GroupId' --output text)
[ "$CF_SG" != "None" ] || { echo "!! 未找到 CloudFront-VPCOrigins-Service-SG（VPC Origin 部署后才出现）"; exit 1; }
# 幂等: 仅当错误为"规则已存在"时跳过，其他错误（如权限不足）如实报错并中止
if ERR=$("${AWS[@]}" ec2 authorize-security-group-ingress "${R[@]}" --group-id "$SG" \
    --protocol tcp --port "$PORT" --source-group "$CF_SG" 2>&1); then
  echo "    已放行 ($CF_SG)"
elif grep -q "InvalidPermission.Duplicate" <<< "$ERR"; then
  echo "    规则已存在，跳过"
else
  echo "!! 放行失败: $ERR"; exit 1
fi

cat <<DONE

✅ 完成。Distribution 部署约需 5-10 分钟，之后访问:
   https://${ALIAS:-$CF_DOMAIN}${ALIAS:+   （请先把 $ALIAS 的 DNS CNAME 指向 $CF_DOMAIN）}

⚠️ 最后一步（登录 JumpServer 主机执行，否则登录报 CSRF 或 Web 终端无法连接）:
   1) 备份 /opt/jumpserver/config/config.txt
   2) 在 DOMAINS 中加入 ${ALIAS:-$CF_DOMAIN}（已有 DOMAINS 行时用逗号追加，不要重复添加整行）
   3) 在 JumpServer 安装目录执行 ./jmsctl.sh restart
   4) 登录 JumpServer Web 控制台：系统设置 -> 终端管理 -> 端点管理，把 Endpoint.host 设为 ${ALIAS:-$CF_DOMAIN}
      本架构的源请求策略不转发浏览器的原始 Host 头，Endpoint.host 留空时 Web 终端无法连接

请按组织的安全策略配置管理员账号、MFA 和密码策略。
DONE
