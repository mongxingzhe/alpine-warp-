#!/bin/sh
# Alpine NAT VPS: sing-box HY2 + VLESS Reality + Cloudflare WARP split routing
# Tested target: Alpine Linux 3.24 x86_64, sing-box 1.14.6 musl
set -eu

SB_VERSION="1.14.6"
HY2_PORT="20000"
REALITY_PORT="20001"
SB_DIR="/etc/sing-box"
WARP_DIR="$SB_DIR/warp"
BACKUP_DIR="/root/alpine-warp-backups"
NODE_FILE="$SB_DIR/node-info.txt"
CONFIG="$SB_DIR/config.json"
SERVICE="/etc/init.d/sing-box"

say() { printf '%s\n' "$*"; }
fail() { say "错误：$*" >&2; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || fail "请使用 root 执行。"; }
valid_port() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

install_packages() {
  say "[1/7] 安装必要工具..."
  apk add --no-cache curl jq openssl ca-certificates tar coreutils >/dev/null
  update-ca-certificates >/dev/null 2>&1 || true
}

verify_download() {
  file="$1"; digest="$2"
  if [ -n "$digest" ]; then
    expected=${digest#sha256:}
    actual=$(sha256sum "$file" | awk '{print $1}')
    [ "$expected" = "$actual" ] || fail "SHA256 校验失败：$file"
    say "SHA256 校验通过。"
  else
    say "提示：GitHub API 未提供该文件 digest，跳过 SHA256 校验。"
  fi
}

install_singbox() {
  say "[2/7] 下载 Sing-box ${SB_VERSION} musl..."
  release_json=$(curl -fsSL "https://api.github.com/repos/SagerNet/sing-box/releases/tags/v${SB_VERSION}") || fail "无法读取 Sing-box GitHub Release。"
  asset="sing-box-${SB_VERSION}-linux-amd64-musl.tar.gz"
  url=$(printf '%s' "$release_json" | jq -r --arg n "$asset" '.assets[] | select(.name==$n) | .browser_download_url' | head -n 1)
  digest=$(printf '%s' "$release_json" | jq -r --arg n "$asset" '.assets[] | select(.name==$n) | (.digest // "")' | head -n 1)
  [ -n "$url" ] && [ "$url" != null ] || fail "Release 中没有找到 $asset。"
  mkdir -p /tmp/alpine-warp-install
  curl -fL --connect-timeout 15 --max-time 180 -o /tmp/alpine-warp-install/sing-box.tar.gz "$url"
  verify_download /tmp/alpine-warp-install/sing-box.tar.gz "$digest"
  tar -xzf /tmp/alpine-warp-install/sing-box.tar.gz -C /tmp/alpine-warp-install
  install -m 0755 "/tmp/alpine-warp-install/sing-box-${SB_VERSION}-linux-amd64-musl/sing-box" /usr/local/bin/sing-box
  /usr/local/bin/sing-box version | head -n 1
  rm -rf /tmp/alpine-warp-install
}

install_wgcf_and_register() {
  say "[3/7] 自动注册 Cloudflare WARP 并生成 WireGuard 配置..."
  mkdir -p "$WARP_DIR"
  cd "$WARP_DIR"
  wgcf_release=$(curl -fsSL https://api.github.com/repos/ViRb3/wgcf/releases/latest) || fail "无法读取 wgcf Release。"
  wgcf_asset=$(printf '%s' "$wgcf_release" | jq -r '.assets[] | select(.name | test("linux_amd64$")) | .name' | head -n 1)
  wgcf_url=$(printf '%s' "$wgcf_release" | jq -r '.assets[] | select(.name | test("linux_amd64$")) | .browser_download_url' | head -n 1)
  wgcf_digest=$(printf '%s' "$wgcf_release" | jq -r --arg n "$wgcf_asset" '.assets[] | select(.name==$n) | (.digest // "")' | head -n 1)
  [ -n "$wgcf_url" ] && [ "$wgcf_url" != null ] || fail "没有找到适用于 Linux amd64 的 wgcf。"
  curl -fL --connect-timeout 15 --max-time 180 -o "$WARP_DIR/wgcf" "$wgcf_url"
  verify_download "$WARP_DIR/wgcf" "$wgcf_digest"
  chmod 0755 "$WARP_DIR/wgcf"
  if [ ! -s "$WARP_DIR/wgcf-account.toml" ]; then
    "$WARP_DIR/wgcf" register --accept-tos || fail "WARP 自动注册失败。请检查 GitHub/Cloudflare 网络后重试。"
  fi
  "$WARP_DIR/wgcf" generate || fail "wgcf generate 失败。"
  profile="$WARP_DIR/wgcf-profile.conf"
  [ -s "$profile" ] || fail "没有生成 wgcf-profile.conf。"

  WARP_PRIVATE=$(awk -F'= *' '/^PrivateKey[[:space:]]*=/{gsub(/\r/,"",$2); print $2; exit}' "$profile")
  WARP_ADDR_LINE=$(awk -F'= *' '/^Address[[:space:]]*=/{gsub(/\r/,"",$2); print $2; exit}' "$profile")
  WARP_ADDRESS=$(printf '%s' "$WARP_ADDR_LINE" | tr ',' '\n' | awk '/\./{gsub(/^[ \t]+|[ \t]+$/, ""); print; exit}')
  WARP_PEER=$(awk -F'= *' '/^PublicKey[[:space:]]*=/{gsub(/\r/,"",$2); print $2; exit}' "$profile")
  WARP_EP=$(awk -F'= *' '/^Endpoint[[:space:]]*=/{gsub(/\r/,"",$2); print $2; exit}' "$profile")
  [ -n "$WARP_PRIVATE" ] && [ -n "$WARP_ADDRESS" ] && [ -n "$WARP_PEER" ] && [ -n "$WARP_EP" ] || fail "WARP 配置缺少必要字段。"

  # wgcf-account.toml does not store client_id. Fetch it from Cloudflare's
  # authenticated registration endpoint; sing-box needs its decoded 3 bytes.
  DEVICE_ID=$(awk -F"'" '/^device_id[[:space:]]*=/{print $2; exit}' "$WARP_DIR/wgcf-account.toml")
  ACCESS_TOKEN=$(awk -F"'" '/^access_token[[:space:]]*=/{print $2; exit}' "$WARP_DIR/wgcf-account.toml")
  [ -n "$DEVICE_ID" ] && [ -n "$ACCESS_TOKEN" ] || fail "wgcf-account.toml 缺少 device_id 或 access_token。"
  warp_api=$(curl -fsSL --connect-timeout 15 --max-time 30 \
    -H 'User-Agent: okhttp/3.12.1' \
    -H "Authorization: Bearer $ACCESS_TOKEN" \
    "https://api.cloudflareclient.com/v0a884/reg/$DEVICE_ID") || fail "无法从 Cloudflare API 获取 WARP client_id。"
  CLIENT_ID=$(printf '%s' "$warp_api" | jq -r '.config.client_id // empty')
  [ -n "$CLIENT_ID" ] || fail "Cloudflare API 返回内容中没有 config.client_id。"
  WARP_RESERVED=$(printf '%s' "$CLIENT_ID" | base64 -d 2>/dev/null | od -An -tu1 | awk '{$1=$1; gsub(/ +/, ", "); print}')
  [ -n "$WARP_RESERVED" ] || fail "无法从 WARP client_id 解码 reserved 字节。"
  [ "$(printf '%s' "$WARP_RESERVED" | awk -F, '{print NF}')" -eq 3 ] || fail "WARP client_id 解码后不是 3 字节，停止安装。"
  WARP_RESERVED_JSON="[$WARP_RESERVED]"
  # wgcf endpoint is normally IPv4:port. Keep IPv6 bracket-safe as well.
  case "$WARP_EP" in
    \[*\]:*) WARP_HOST=${WARP_EP%:*}; WARP_HOST=${WARP_HOST#\[}; WARP_HOST=${WARP_HOST%\]} ; WARP_HOST="[$WARP_HOST]" ; WARP_PEER_PORT=${WARP_EP##*:} ;;
    *:*) WARP_HOST=${WARP_EP%:*}; WARP_PEER_PORT=${WARP_EP##*:} ;;
    *) fail "WARP Endpoint 格式不正确：$WARP_EP" ;;
  esac
  valid_port "$WARP_PEER_PORT" || fail "WARP Endpoint 端口格式不正确。"
  say "WARP 配置已生成；Reserved 字节：$WARP_RESERVED_JSON"
}

make_service() {
  cat > "$SERVICE" <<'SERVICE_EOF'
#!/sbin/openrc-run
name="sing-box"
command="/usr/local/bin/sing-box"
command_args="run -c /etc/sing-box/config.json"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.log"
depend() {
  need net
  after firewall
}
SERVICE_EOF
  chmod 0755 "$SERVICE"
  rc-update add sing-box default >/dev/null 2>&1 || true
}

install_all() {
  need_root
  [ -f /etc/alpine-release ] || fail "当前系统不是 Alpine Linux。"
  [ "$(uname -m)" = "x86_64" ] || fail "此版本脚本当前只针对 x86_64。"
  [ "$(cat /etc/alpine-release | cut -d. -f1)" -ge 3 ] || fail "Alpine 版本过旧。"
  if [ -f "$CONFIG" ]; then
    say "检测到已有配置，先自动备份。"
    backup_all
  fi
  install_packages
  install_singbox

  say "[4/7] 设置 NAT 公网映射端口。"
  say "HY2 内部 UDP 端口固定为 ${HY2_PORT}；Reality 内部 TCP 端口固定为 ${REALITY_PORT}。"
  printf '请输入商家面板中映射到 UDP %s 的【公网 UDP 端口】[默认 30000]：' "$HY2_PORT"
  read PUB_UDP || true
  PUB_UDP=${PUB_UDP:-30000}
  valid_port "$PUB_UDP" || fail "公网 UDP 端口无效。"
  printf '请输入商家面板中映射到 TCP %s 的【公网 TCP 端口】[默认 30001]：' "$REALITY_PORT"
  read PUB_TCP || true
  PUB_TCP=${PUB_TCP:-30001}
  valid_port "$PUB_TCP" || fail "公网 TCP 端口无效。"
  printf '请输入 Reality 握手域名 [默认 www.microsoft.com]：'
  read REALITY_SNI || true
  REALITY_SNI=${REALITY_SNI:-www.microsoft.com}

  say "[5/7] 生成 HY2、Reality 和 WARP 参数..."
  install_wgcf_and_register
  mkdir -p "$SB_DIR" "$BACKUP_DIR"
  chmod 0700 "$SB_DIR" "$WARP_DIR"
  HY2_PASSWORD=$(openssl rand -hex 24)
  UUID=$(/usr/local/bin/sing-box generate uuid)
  SHORT_ID=$(openssl rand -hex 8)
  keypair=$(/usr/local/bin/sing-box generate reality-keypair)
  REALITY_PRIVATE=$(printf '%s\n' "$keypair" | awk -F': ' '/PrivateKey:/{print $2; exit}')
  REALITY_PUBLIC=$(printf '%s\n' "$keypair" | awk -F': ' '/PublicKey:/{print $2; exit}')
  [ -n "$REALITY_PRIVATE" ] && [ -n "$REALITY_PUBLIC" ] || fail "Reality 密钥生成失败。"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$SB_DIR/hy2.key" -out "$SB_DIR/hy2.crt" -days 3650 \
    -subj "/CN=${REALITY_SNI}" >/dev/null 2>&1
  chmod 0600 "$SB_DIR/hy2.key" "$SB_DIR/warp/wgcf-account.toml" "$SB_DIR/warp/wgcf-profile.conf" 2>/dev/null || true

  PUBLIC_IP=$(curl -4 -fsS --max-time 12 https://api.ipify.org || true)
  [ -n "$PUBLIC_IP" ] || fail "无法自动检测公网 IPv4。"

  say "[6/7] 写入 sing-box 配置..."
  jq -n \
    --arg hy2pass "$HY2_PASSWORD" \
    --arg cert "$SB_DIR/hy2.crt" --arg certkey "$SB_DIR/hy2.key" \
    --arg uuid "$UUID" --arg sni "$REALITY_SNI" \
    --arg realitypriv "$REALITY_PRIVATE" --arg sid "$SHORT_ID" \
    --arg warppriv "$WARP_PRIVATE" --arg warpaddr "$WARP_ADDRESS" \
    --arg warphost "$WARP_HOST" --argjson warpport "$WARP_PEER_PORT" \
    --arg warppub "$WARP_PEER" --argjson reserved "$WARP_RESERVED_JSON" \
    '{
      log: {level:"info", timestamp:true},
      inbounds: [
        {type:"hysteria2", tag:"hy2-in", listen:"0.0.0.0", listen_port:20000,
         users:[{password:$hy2pass}],
         tls:{enabled:true, certificate_path:$cert, key_path:$certkey}},
        {type:"vless", tag:"vless-reality-in", listen:"0.0.0.0", listen_port:20001,
         users:[{uuid:$uuid}],
         tls:{enabled:true, server_name:$sni,
           reality:{enabled:true, handshake:{server:$sni, server_port:443},
             private_key:$realitypriv, short_id:[$sid]}}}
      ],
      endpoints:[
        {type:"wireguard", tag:"warp", system:false, mtu:1280,
         address:[$warpaddr], private_key:$warppriv,
         peers:[{address:$warphost, port:$warpport, public_key:$warppub,
           allowed_ips:["0.0.0.0/0"], persistent_keepalive_interval:25,
           reserved:$reserved}]}
      ],
      outbounds:[{type:"direct", tag:"direct"}],
      route:{
        rules:[
          {action:"sniff"},
          {domain_suffix:["google.com","googleapis.com","googleapis.cn","gstatic.com","googleusercontent.com","googlevideo.com","youtube.com","youtubei.googleapis.com","ytimg.com","ggpht.com","gvt1.com","gvt2.com","googleusercontent.cn","gemini.google.com","ai.google.dev","chatgpt.com","openai.com","oaistatic.com","oaiusercontent.com","anthropic.com","claude.ai","perplexity.ai"], action:"route", outbound:"warp"}
        ],
        final:"direct", auto_detect_interface:true
      }
    }' > "$CONFIG"
  chmod 0600 "$CONFIG"
  /usr/local/bin/sing-box check -c "$CONFIG" || fail "Sing-box 配置检查失败；配置文件保留在 $CONFIG，未启动服务。"

  make_service
  say "[7/7] 启动服务..."
  rc-service sing-box restart || rc-service sing-box start
  sleep 2
  rc-service sing-box status >/dev/null 2>&1 || fail "Sing-box 服务没有正常启动，请运行 diagnose。"

  cat > "$NODE_FILE" <<NODE_EOF
Alpine WARP / Sing-box 节点信息
公网 IPv4: $PUBLIC_IP
HY2 公网 UDP 端口: $PUB_UDP
HY2 内部 UDP 端口: $HY2_PORT
HY2 密码: $HY2_PASSWORD
HY2 证书: 自签名（客户端需启用允许不安全证书）
VLESS Reality 公网 TCP 端口: $PUB_TCP
VLESS Reality 内部 TCP 端口: $REALITY_PORT
VLESS UUID: $UUID
Reality SNI: $REALITY_SNI
Reality Public Key: $REALITY_PUBLIC
Reality Short ID: $SHORT_ID
Reality Flow: none
WARP: 自动注册的免费 WARP 账户；Google / YouTube / ChatGPT / OpenAI / Claude / Perplexity 域名走 WARP，其余默认直连。

HY2 分享链接:
hysteria2://$HY2_PASSWORD@$PUBLIC_IP:$PUB_UDP/?insecure=1&sni=$REALITY_SNI#Alpine-HY2

VLESS Reality 分享链接:
vless://$UUID@$PUBLIC_IP:$PUB_TCP?encryption=none&security=reality&sni=$REALITY_SNI&fp=chrome&pbk=$REALITY_PUBLIC&sid=$SHORT_ID&type=tcp#Alpine-Reality

重要：请在 NAT 商家面板确认已设置 UDP $PUB_UDP -> $HY2_PORT，以及 TCP $PUB_TCP -> $REALITY_PORT。
NODE_EOF
  chmod 0600 "$NODE_FILE"
  say ""
  say "安装完成。节点信息保存在：$NODE_FILE（权限 600，请勿公开分享）"
  cat "$NODE_FILE"
  say ""
  say "下一步：在商家 NAT 面板建立上述 UDP/TCP 映射，再从手机网络测试连接。"
}

backup_all() {
  need_root
  [ -d "$SB_DIR" ] || fail "未找到 $SB_DIR，似乎尚未安装。"
  mkdir -p "$BACKUP_DIR"
  stamp=$(date +%Y%m%d-%H%M%S)
  archive="$BACKUP_DIR/alpine-warp-$stamp.tar.gz"
  set --
  [ -e /etc/sing-box ] && set -- "$@" etc/sing-box
  [ -e /etc/init.d/sing-box ] && set -- "$@" etc/init.d/sing-box
  [ -e /usr/local/bin/sing-box ] && set -- "$@" usr/local/bin/sing-box
  [ "$#" -gt 0 ] || fail "没有可备份的 Sing-box 文件。"
  tar -czf "$archive" -C / "$@"
  chmod 0600 "$archive"
  say "备份完成：$archive"
}

restore_all() {
  need_root
  mkdir -p "$BACKUP_DIR"
  archive=${2:-}
  if [ -z "$archive" ]; then
    archive=$(ls -1t "$BACKUP_DIR"/alpine-warp-*.tar.gz 2>/dev/null | head -n 1 || true)
  fi
  [ -n "$archive" ] && [ -f "$archive" ] || fail "没有找到备份。可指定：sh alpine-warp.sh restore /root/alpine-warp-backups/文件名.tar.gz"
  say "将恢复：$archive"
  printf '恢复会覆盖当前 Sing-box 配置，确认继续？输入 YES：'
  read confirm || true
  [ "$confirm" = "YES" ] || fail "用户取消恢复。"
  rc-service sing-box stop >/dev/null 2>&1 || true
  tar -xzf "$archive" -C /
  chmod 0600 "$CONFIG" 2>/dev/null || true
  /usr/local/bin/sing-box check -c "$CONFIG" || fail "恢复后的配置检查失败。"
  rc-update add sing-box default >/dev/null 2>&1 || true
  rc-service sing-box restart
  say "恢复完成。"
}

diagnose_all() {
  need_root
  say "===== Alpine / 架构 ====="
  cat /etc/alpine-release 2>/dev/null || true
  uname -m
  say "===== 内存 / 磁盘 ====="
  free -m 2>/dev/null || true
  df -h / 2>/dev/null || true
  say "===== Sing-box 版本 ====="
  /usr/local/bin/sing-box version 2>&1 | head -n 4 || true
  say "===== 配置检查 ====="
  if [ -x /usr/local/bin/sing-box ] && [ -f "$CONFIG" ]; then
    /usr/local/bin/sing-box check -c "$CONFIG" 2>&1 || true
  else
    say "尚未安装或缺少配置文件。"
  fi
  say "===== OpenRC 服务 ====="
  rc-service sing-box status 2>&1 || true
  say "===== 监听端口 ====="
  netstat -lnptu 2>&1 | grep -E '20000|20001|Active|Proto' || true
  say "===== 公网 IPv4 ====="
  curl -4 -sS --max-time 10 https://api.ipify.org 2>&1 || true
  say ""
  say "提醒：NAT 映射是否生效，必须从 VPS 外部网络测试；本机监听不能证明商家公网转发正常。"
  say "提醒：已先执行 sniff 再按域名分流；ECH、加密 DNS 或无法嗅探的连接仍可能无法按域名命中 WARP。"
  say "提醒：WARP 域名分流需用客户端实际访问 Google/AI 服务验证；本项不会把服务器自身诊断流量误报为 WARP 流量。"
}

usage() {
  cat <<'USAGE'
用法：
  sh alpine-warp.sh install
  sh alpine-warp.sh backup
  sh alpine-warp.sh restore [备份文件.tar.gz]
  sh alpine-warp.sh diagnose
USAGE
}

case "${1:-}" in
  install) install_all ;;
  backup) backup_all ;;
  restore) restore_all "$@" ;;
  diagnose) diagnose_all ;;
  *) usage; exit 1 ;;
esac
