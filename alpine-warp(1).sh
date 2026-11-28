#!/bin/sh
# Alpine WARP split-routing + sing-box HY2/VLESS-Reality installer
# Target: Alpine Linux x86_64, OpenRC, sing-box >= 1.11
set -eu

APP="alpine-warp"
BASE="/etc/alpine-warp"
SB_DIR="/etc/sing-box"
CFG="$SB_DIR/config.json"
BACKUP_DIR="/root/alpine-warp-backups"
HY2_PORT="443"
REALITY_PORT="8443"
HY2_CERT="$BASE/hy2.crt"
HY2_KEY="$BASE/hy2.key"

log(){ printf '[%s] %s\n' "$APP" "$*"; }
die(){ printf '[%s] ERROR: %s\n' "$APP" "$*" >&2; exit 1; }
need_root(){ [ "$(id -u)" -eq 0 ] || die '请使用 root 执行。'; }

get_public_ip(){
  ip="$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  [ -n "$ip" ] || ip="$(curl -4fsS --max-time 8 https://ifconfig.me/ip 2>/dev/null || true)"
  [ -n "$ip" ] || die '无法自动获取公网 IPv4。请检查 VPS 网络后重试。'
  printf '%s' "$ip"
}

backup(){
  need_root
  [ -d "$BASE" ] || die '没有找到已安装配置。'
  mkdir -p "$BACKUP_DIR"
  stamp="$(date +%Y%m%d-%H%M%S)"
  tar -czf "$BACKUP_DIR/alpine-warp-$stamp.tar.gz" "$BASE" "$SB_DIR" 2>/dev/null
  log "备份完成：$BACKUP_DIR/alpine-warp-$stamp.tar.gz"
}

restore(){
  need_root
  mkdir -p "$BACKUP_DIR"
  file="${2:-}"
  if [ -z "$file" ]; then
    file="$(ls -1t "$BACKUP_DIR"/alpine-warp-*.tar.gz 2>/dev/null | head -n1 || true)"
  fi
  [ -n "$file" ] && [ -f "$file" ] || die '未找到备份。用法：sh alpine-warp.sh restore /root/alpine-warp-backups/xxx.tar.gz'
  tar -xzf "$file" -C /
  sing-box check -c "$CFG" || die '备份配置检查失败，未重启服务。'
  rc-service sing-box restart
  log "已恢复：$file"
}

diagnose(){
  echo '===== Alpine / architecture ====='
  cat /etc/alpine-release 2>/dev/null || true
  uname -m
  echo '===== service ====='
  rc-service sing-box status 2>&1 || true
  echo '===== sing-box version/config ====='
  sing-box version 2>&1 || true
  [ -f "$CFG" ] && sing-box check -c "$CFG" 2>&1 || true
  echo '===== listeners ====='
  ss -lntup 2>/dev/null | grep -E ":($HY2_PORT|$REALITY_PORT)\\b" || true
  echo '===== WARP endpoint config ====='
  [ -f "$BASE/wgcf-profile.conf" ] && grep -E '^(Address|Endpoint|Reserved) *=' "$BASE/wgcf-profile.conf" || true
  echo '===== recent log ====='
  tail -n 60 /var/log/sing-box/current 2>/dev/null || log '未发现 /var/log/sing-box/current；可查看：logread'
}

install(){
  need_root
  [ "$(uname -m)" = "x86_64" ] || die '此版本脚本按 Alpine x86_64 编写。'
  [ -f /etc/alpine-release ] || die '检测到的系统不是 Alpine Linux。'
  [ -x "$(command -v rc-service 2>/dev/null || true)" ] || die '未检测到 OpenRC。'
  mkdir -p "$BASE" "$SB_DIR" "$BACKUP_DIR"
  if [ -f "$CFG" ]; then
    log '发现旧配置，先自动备份。'
    backup
  fi
  log '安装依赖...'
  apk update
  apk add --no-cache curl jq openssl ca-certificates tar coreutils iproute2
  apk add --no-cache sing-box sing-box-openrc || die '当前 Alpine 软件源没有可用 sing-box。请启用 community 仓库后重试。'
  sbver="$(sing-box version | head -n1 | sed 's/[^0-9.]//g')"
  [ -n "$sbver" ] || die '无法识别 sing-box 版本。'
  major="$(printf '%s' "$sbver" | cut -d. -f1)"
  minor="$(printf '%s' "$sbver" | cut -d. -f2)"
  [ "$major" -gt 1 ] || { [ "$major" -eq 1 ] && [ "$minor" -ge 11 ]; } || die "sing-box $sbver 太旧，需要 1.11 或更新版本。"

  log '获取 WARP WireGuard 配置（通过 wgcf 注册免费 WARP 设备）...'
  mkdir -p "$BASE/wgcf-work"
  cd "$BASE/wgcf-work"
  asset="$(curl -fsSL https://api.github.com/repos/ViRb3/wgcf/releases/latest | jq -r '.assets[] | select(.name == "wgcf_2.3.1_linux_amd64") | .browser_download_url' | head -n1)"
  [ -n "$asset" ] || die '无法取得 wgcf 下载地址。'
  curl -fL "$asset" -o wgcf
  chmod 700 wgcf
  if [ ! -f wgcf-account.toml ]; then ./wgcf register --accept-tos; fi
  ./wgcf generate --keepalive 25
  [ -s wgcf-profile.conf ] || die 'wgcf 未生成 WireGuard 配置。'
  cp wgcf-account.toml wgcf-profile.conf "$BASE/"

  wg_priv="$(awk -F' *= *' '/^PrivateKey/{print $2; exit}' wgcf-profile.conf)"
  wg_addr="$(awk -F' *= *' '/^Address/{print $2; exit}' wgcf-profile.conf | cut -d, -f1 | tr -d ' ')"
  wg_pub="$(awk -F' *= *' '/^PublicKey/{print $2; exit}' wgcf-profile.conf)"
  wg_ep="$(awk -F' *= *' '/^Endpoint/{print $2; exit}' wgcf-profile.conf)"
  wg_reserved="$(awk -F' *= *' '/^Reserved/{print $2; exit}' wgcf-profile.conf | tr -d ' ')"
  [ -n "$wg_priv" ] && [ -n "$wg_addr" ] && [ -n "$wg_pub" ] && [ -n "$wg_ep" ] || die '无法解析 WARP WireGuard 配置。'
  wg_host="${wg_ep%:*}"; wg_port="${wg_ep##*:}"
  wg_ip="$(getent ahostsv4 "$wg_host" 2>/dev/null | awk 'NR==1{print $1}')"
  [ -n "$wg_ip" ] || die '无法解析 Cloudflare WARP 接入点地址。'
  reserved_json="$(printf '%s' "${wg_reserved:-0,0,0}" | awk -F, '{printf "[%s,%s,%s]",$1,$2,$3}')"
  address_json="$(printf '%s' "$wg_addr" | jq -R 'split(",")')"
  private_ip="$(get_public_ip)"

  log '生成 HY2 自签名证书与 Reality 密钥...'
  openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
    -keyout "$HY2_KEY" -out "$HY2_CERT" -subj "/CN=$private_ip" >/dev/null 2>&1
  chmod 600 "$HY2_KEY"
  reality="$(sing-box generate reality-keypair)"
  reality_priv="$(printf '%s\n' "$reality" | awk -F': ' '/PrivateKey/{print $2;exit}')"
  reality_pub="$(printf '%s\n' "$reality" | awk -F': ' '/PublicKey/{print $2;exit}')"
  [ -n "$reality_priv" ] && [ -n "$reality_pub" ] || die 'Reality 密钥生成失败。'
  short_id="$(openssl rand -hex 8)"
  hy2_pass="$(openssl rand -hex 24)"
  vless_uuid="$(cat /proc/sys/kernel/random/uuid)"
  obfs_pass="$(openssl rand -hex 16)"

  export private_ip wg_priv wg_addr wg_pub wg_ip wg_port reserved_json address_json \
    reality_priv short_id hy2_pass vless_uuid obfs_pass HY2_PORT REALITY_PORT HY2_CERT HY2_KEY
  jq -n \
    --arg ip "$private_ip" --arg wgpriv "$wg_priv" --arg wgpub "$wg_pub" \
    --arg wghost "$wg_ip" --argjson wgport "$wg_port" --argjson wgres "$reserved_json" \
    --argjson wgaddr "$address_json" --arg rpriv "$reality_priv" --arg sid "$short_id" \
    --arg uuid "$vless_uuid" --arg hp "$hy2_pass" --arg op "$obfs_pass" \
    --arg cert "$HY2_CERT" --arg key "$HY2_KEY" \
    '{
      log:{level:"info",timestamp:true},
      endpoints:[{type:"wireguard",tag:"warp",system:false,mtu:1280,address:$wgaddr,private_key:$wgpriv,peers:[{address:$wghost,port:$wgport,public_key:$wgpub,allowed_ips:["0.0.0.0/0"],persistent_keepalive_interval:25,reserved:$wgres}]}],
      inbounds:[
        {type:"hysteria2",tag:"hy2-in",listen:"::",listen_port:443,users:[{password:$hp}],obfs:{type:"salamander",password:$op},tls:{enabled:true,certificate_path:$cert,key_path:$key}},
        {type:"vless",tag:"reality-in",listen:"::",listen_port:8443,users:[{uuid:$uuid,flow:"xtls-rprx-vision"}],tls:{enabled:true,server_name:"www.microsoft.com",reality:{enabled:true,handshake:{server:"www.microsoft.com",server_port:443},private_key:$rpriv,short_id:[$sid]}}}
      ],
      outbounds:[{type:"direct",tag:"direct"}],
      route:{rules:[
        {action:"sniff"},
        {domain_suffix:["google.com","googleapis.com","gstatic.com","googlevideo.com","youtube.com","youtu.be","ytimg.com","ggpht.com","googleusercontent.com","googleusercontent.com","gemini.google.com","generativelanguage.googleapis.com","bard.google.com","ai.google.dev","chatgpt.com","openai.com","oaistatic.com","oaiusercontent.com"],action:"route",outbound:"warp"}
      ],final:"direct",auto_detect_interface:true}
    }' > "$CFG"
  chmod 600 "$CFG"
  sing-box check -c "$CFG" || die 'sing-box 配置检查失败。'

  # Save client details; HY2 requires insecure=true because the certificate is self-signed.
  cat > "$BASE/connection-info.txt" <<INFO
Server IPv4: $private_ip
HY2: hysteria2://$hy2_pass@$private_ip:443/?insecure=1&sni=$private_ip&obfs=salamander&obfs-password=$obfs_pass#Alpine-HY2
VLESS Reality: vless://$vless_uuid@$private_ip:8443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.microsoft.com&fp=chrome&pbk=$reality_pub&sid=$short_id&type=tcp#Alpine-Reality

HY2 certificate: self-signed; client must enable insecure/allowInsecure.
WARP routing: Google / YouTube / Gemini / OpenAI domain suffixes -> WARP; other domains -> VPS direct.
INFO
  chmod 600 "$BASE/connection-info.txt"

  # Ensure OpenRC service exists; Alpine package usually installs /etc/init.d/sing-box.
  [ -x /etc/init.d/sing-box ] || die 'sing-box OpenRC 服务脚本未安装。请检查 Alpine sing-box 包。'
  rc-update add sing-box default >/dev/null 2>&1 || true
  rc-service sing-box restart || rc-service sing-box start
  sleep 2
  rc-service sing-box status >/dev/null 2>&1 || die 'sing-box 服务启动失败，请运行 diagnose。'
  log '安装完成。连接信息：/etc/alpine-warp/connection-info.txt'
  log '请确认 VPS 防火墙放行 UDP 443 和 TCP 8443。'
  log '注意：HY2 自签名证书，客户端必须启用跳过证书验证。'
}

case "${1:-}" in
  install) install ;;
  backup) backup ;;
  restore) restore "$@" ;;
  diagnose) diagnose ;;
  *) echo 'Alpine WARP Split Routing'; echo '用法：'; echo '  sh alpine-warp.sh install'; echo '  sh alpine-warp.sh backup'; echo '  sh alpine-warp.sh restore [备份文件.tar.gz]'; echo '  sh alpine-warp.sh diagnose'; exit 1 ;;
esac
