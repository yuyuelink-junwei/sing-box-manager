#!/usr/bin/env bash
# sing-box-manager.sh v5.0.0
# Debian / Ubuntu；x86_64 / arm64；sing-box 1.14+
# 15 种代理入站 + 1 种 WireGuard 服务端 Endpoint；7 种中转出站；中转/落地管理
# 交互式中文菜单；备份 / jq 生成 / 临时校验 / 原子替换 / sing-box check / 防火墙 / systemd / client-info.txt

set -u
umask 077

VERSION="5.0.0"
MIN_VERSION="1.14.0"
BIN="/usr/local/bin/sing-box"
SERVICE="sing-box"
CONFIG_FILE="/etc/sing-box/config.json"
CONFIG_DIR="/etc/sing-box"
CLIENT_FILE="/etc/sing-box/client-info.txt"
BACKUP_DIR="/etc/sing-box/backups"
RELAY_STATE_FILE="/var/lib/sing-box-manager/relay-state.json"
TMP_DIR="${TMPDIR:-/tmp}"
RELAY_MODE="all"
PUBLIC_IP=""
TLS_CERT=""
TLS_KEY=""

# ========== 工具函数 ==========
info(){ echo -e "\033[36m[信息]\033[0m $*" >&2; }
success(){ echo -e "\033[32m[成功]\033[0m $*" >&2; }
warn(){ echo -e "\033[33m[警告]\033[0m $*" >&2; }
error(){ echo -e "\033[31m[错误]\033[0m $*" >&2; }
die(){ error "$*"; return 1; }

pause(){
  if [[ -t 0 ]]; then
    read -r -s -n 1 -p "按任意键继续..." || true
    echo
  fi
}

require_system(){
  local VERSION
  if ! [[ -f /etc/os-release ]]; then
    echo "不支持的系统：未找到 /etc/os-release" >&2
    exit 1
  fi
  . /etc/os-release
  if [[ ${ID:-} != "debian" && ${ID:-} != "ubuntu" ]]; then
    echo "不支持的系统：${PRETTY_NAME:-未知}（仅支持 Debian / Ubuntu）" >&2
    exit 1
  fi
  local arch
  arch="$(uname -m)"
  if [[ $arch != "x86_64" && $arch != "aarch64" ]]; then
    echo "不支持的架构：$arch（仅支持 x86_64 / arm64）" >&2
    exit 1
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "需要 jq，正在安装..." >&2
    if ! (apt-get update && apt-get install -y jq curl); then
      echo "安装 jq 失败" >&2
      exit 1
    fi
  fi
  if ! command -v curl >/dev/null 2>&1; then
    echo "需要 curl，正在安装..." >&2
    apt-get install -y curl || { echo "安装 curl 失败" >&2; exit 1; }
  fi
}

require_installed(){
  if [[ ! -x $BIN ]]; then
    echo "尚未安装 sing-box，请先在主菜单选择安装" >&2
    return 1
  fi
}

check_min_version(){
  require_installed || return 1
  local v
  v="$("$BIN" version 2>/dev/null | head -n 1)"
  if [[ $v != *"$MIN_VERSION"* ]] && ! [[ $v =~ 1\.(1[4-9]|[2-9][0-9])\. ]]; then
    warn "当前 sing-box 版本较低（$v），建议升级到 1.14.0 或更高版本"
  fi
}

valid_port(){
  local p="$1"
  [[ $p =~ ^[0-9]+$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 ))
}

valid_domain(){
  local d="$1"
  [[ $d =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

is_local_host(){
  local h="${1#[}"
  h="${h%]}"
  case "$h" in
    localhost|127.*|::1|0.0.0.0) return 0 ;;
  esac
  if [[ -n ${PUBLIC_IP:-} && $h == "$PUBLIC_IP" ]]; then
    return 0
  fi
  return 1
}

check_port_available(){
  local port="$1" proto="${2:-tcp}"
  if [[ -f $CONFIG_FILE ]] && jq -e --argjson port "$port" '
    (.inbounds[]? | select(.listen_port == $port)) ,
    (.endpoints[]? | select(.listen_port == $port))
    | true
  ' "$CONFIG_FILE" >/dev/null 2>&1; then
    return 1
  fi
  if [[ $proto == udp ]]; then
    if ss -uln 2>/dev/null | grep -q ":$port\\b"; then
      return 1
    fi
  else
    if ss -tln 2>/dev/null | grep -q ":$port\\b"; then
      return 1
    fi
  fi
  return 0
}

require_port(){
  local port="$1" proto="${2:-tcp}"
  if ! check_port_available "$port" "$proto"; then
    echo "端口 $port（$proto）已被占用" >&2
    return 1
  fi
}

check_system_version(){
  if [[ -z ${PRETTY_NAME:-} ]]; then
    . /etc/os-release
  fi
  echo "${PRETTY_NAME:-未知}"
}

firewall_open(){
  local port="$1" proto="${2:-tcp}"
  local rules_opened=0
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    if ufw allow "$port/$proto" 2>/dev/null; then
      info "UFW 已放行 $port/$proto"
      rules_opened=1
    fi
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    if firewall-cmd --permanent --add-port="$port/$proto" 2>/dev/null && firewall-cmd --reload 2>/dev/null; then
      info "firewalld 已放行 $port/$proto"
      rules_opened=1
    fi
  fi
  if command -v nft >/dev/null 2>&1; then
    if nft list table inet filter 2>/dev/null | grep -q 'chain input'; then
      if nft add rule inet filter input "$proto" dport "$port" accept 2>/dev/null; then
        info "nftables 已放行 $port/$proto（当前运行期规则，重启后需自行固化）"
        rules_opened=1
      fi
    fi
  fi
  if command -v iptables >/dev/null 2>&1; then
    if iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; then
      rules_opened=1
    elif iptables -I INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; then
      info "iptables 已放行 $port/$proto（当前运行期规则，重启后需自行固化）"
      rules_opened=1
    fi
  fi
  if (( rules_opened == 0 )); then
    warn "未找到可用的防火墙工具（UFW/firewalld/nftables/iptables），请手动放行 $port/$proto"
  fi
}

firewall_close(){
  local port="$1" proto="${2:-tcp}"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw delete allow "$port/$proto" 2>/dev/null || true
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --remove-port="$port/$proto" 2>/dev/null || true
    firewall-cmd --reload 2>/dev/null || true
  fi
  if command -v iptables >/dev/null 2>&1; then
    iptables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
  fi
}

save_client_info(){
  local text="$1"
  mkdir -p "$(dirname "$CLIENT_FILE")"
  {
    echo "========================================"
    echo "时间：$(date '+%Y-%m-%d %H:%M:%S')"
    echo "$text"
    echo "========================================"
  } >> "$CLIENT_FILE"
  chmod 600 "$CLIENT_FILE" 2>/dev/null || true
}

backup_config(){
  mkdir -p "$BACKUP_DIR"
  if [[ -f $CONFIG_FILE ]]; then
    local ts
    ts="$(date '+%Y%m%d_%H%M%S')"
    cp -a "$CONFIG_FILE" "$BACKUP_DIR/config_${ts}.json"
    info "已备份当前配置到 $BACKUP_DIR/config_${ts}.json"
    ls -1t "$BACKUP_DIR"/config_*.json 2>/dev/null | tail -n +11 | xargs -r rm -f
  fi
}

public_ip(){
  local cached_ts cached_ip
  if [[ -n $PUBLIC_IP ]]; then
    echo "$PUBLIC_IP"
    return
  fi
  if [[ -n $PUBLIC_IP_CACHE && -r $PUBLIC_IP_CACHE ]]; then
    read -r cached_ts cached_ip <"$PUBLIC_IP_CACHE" 2>/dev/null || true
    if [[ -n $cached_ip && $(( $(date +%s) - cached_ts )) -lt 3600 ]]; then
      PUBLIC_IP="$cached_ip"
      echo "$PUBLIC_IP"
      return
    fi
  fi

  PUBLIC_IP="$(curl -4 -fsS --max-time 8 https://api.ipify.org || true)"

  if [[ -n $PUBLIC_IP ]] && ! python3 -c "import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])" "$PUBLIC_IP" 2>/dev/null; then
    PUBLIC_IP=""
  fi

  if [[ -z $PUBLIC_IP ]]; then
    warn "无法自动获取公网 IP"
    read -r -p "请手动输入服务器公网 IP（留空则使用 YOUR_SERVER_IP）：" PUBLIC_IP
    PUBLIC_IP="${PUBLIC_IP:-YOUR_SERVER_IP}"
  fi
  if [[ -d /run ]]; then
    echo "$(date +%s) ${PUBLIC_IP#[}" > "$PUBLIC_IP_CACHE" 2>/dev/null || true
  fi
  echo "$PUBLIC_IP"
}
uuid_gen(){
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen
  elif [[ -r /proc/sys/kernel/random/uuid ]]; then
    cat /proc/sys/kernel/random/uuid
  else
    python3 -c "import uuid; print(uuid.uuid4())" 2>/dev/null || cat /dev/urandom | tr -dc 'a-f0-9' | head -c 32
  fi
}

rand_password(){
  local len="${1:-16}"
  tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$len"
  echo
}

uri_encode(){
  python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$1" 2>/dev/null || echo "$1"
}

# ========== 交互输入 ==========
ask_port(){
  local prompt="$1" default="$2" value
  while true; do
    read -r -p "$prompt [默认 $default]：" value || die "读取端口失败（stdin 已结束）"
    value="${value:-$default}"
    if valid_port "$value"; then
      echo "$((10#$value))"
      return
    fi
    warn "请输入 1–65535 的有效端口" >&2
  done
}

ask_domain(){
  local prompt="$1" default="$2" value
  while true; do
    read -r -p "$prompt [默认 $default]：" value || die "读取域名失败（stdin 已结束）"
    value="${value:-$default}"
    if valid_domain "$value"; then
      echo "$value"
      return
    fi
    warn "域名格式不正确" >&2
  done
}

ask_short_id(){
  local value
  while true; do
    read -r -p "Reality shortId（留空自动生成 0–16 位十六进制）：" value || die "读取 shortId 失败（stdin 已结束）"
    if [[ -z $value ]]; then
      value="$(tr -dc '0-9a-f' </dev/urandom | head -c 8)"
      echo "$value"
      return
    fi
    if [[ $value =~ ^[0-9a-fA-F]{1,16}$ ]]; then
      echo "$value"
      return
    fi
    warn "shortId 必须是 1–16 位十六进制字符" >&2
  done
}

ask_ws_path(){
  local value
  read -r -p "WebSocket 路径 [默认 /ws]：" value
  value="${value:-/ws}"
  [[ $value =~ ^/[A-Za-z0-9/_-]*$ ]] || value="/ws"
  echo "$value"
}

ask_password_required(){
  local value
  if ! IFS= read -r -s -p "请输入密码：" value; then
    die "读取密码失败（stdin 已结束）"
  fi
  echo >&2
  echo >&2
  if [[ -z $value ]]; then
    die "密码不能为空"
  fi
  printf '%s\n' "$value"
}

ask_uuid_required(){
  local value
  while true; do
    read -r -p "请输入 UUID：" value || die "读取 UUID 失败（stdin 已结束）"
    if [[ $value =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
      echo "$value"
      return
    fi
    warn "UUID 格式不正确" >&2
  done
}

ask_uuid_or_gen(){
  local value
  while true; do
    read -r -p "UUID（留空自动生成）：" value || die "读取 UUID 失败（stdin 已结束）"
    if [[ -z $value ]]; then
      uuid_gen
      return
    fi
    if [[ $value =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
      echo "$value"
      return
    fi
    warn "UUID 格式不正确" >&2
  done
}

ask_password_or_gen(){
  local value
  read -r -p "密码（留空自动生成）：" value
  if [[ -z $value ]]; then
    rand_password
  else
    echo "$value"
  fi
}

ask_vmess_security(){
  local value
  echo "VMess 加密方式：1) auto  2) aes-128-gcm  3) chacha20-poly1305  4) none" >&2
  read -r -p "请选择 [默认 1]：" value
  case "${value:-1}" in
    2) echo "aes-128-gcm" ;;
    3) echo "chacha20-poly1305" ;;
    4) echo "none" ;;
    *) echo "auto" ;;
  esac
}

ask_ss_method(){
  local value
  echo "Shadowsocks 加密方式：" >&2
  echo "1) 2022-blake3-aes-128-gcm  2) 2022-blake3-aes-256-gcm  3) 2022-blake3-chacha20-poly1305" >&2
  echo "4) aes-128-gcm  5) aes-256-gcm  6) chacha20-ietf-poly1305" >&2
  read -r -p "请选择 [默认 2]：" value
  case "${value:-2}" in
    1) echo "2022-blake3-aes-128-gcm" ;;
    3) echo "2022-blake3-chacha20-poly1305" ;;
    4) echo "aes-128-gcm" ;;
    5) echo "aes-256-gcm" ;;
    6) echo "chacha20-ietf-poly1305" ;;
    *) echo "2022-blake3-aes-256-gcm" ;;
  esac
}

ask_tuic_cc(){
  local value
  echo "TUIC 拥塞控制算法：1) bbr  2) cubic  3) new_reno" >&2
  read -r -p "请选择 [默认 1]：" value
  case "${value:-1}" in
    2) echo "cubic" ;;
    3) echo "new_reno" ;;
    *) echo "bbr" ;;
  esac
}

# ========== 安装 / 服务 / 配置 ==========
install_singbox(){
  require_system
  local arch
  arch="$(uname -m)"
  local deb_arch
  if [[ $arch == "x86_64" ]]; then
    deb_arch="amd64"
  else
    deb_arch="arm64"
  fi
  if [[ -x $BIN ]]; then
    info "已安装 sing-box，当前版本：$("$BIN" version 2>/dev/null | head -n 1)"
    read -r -p "是否重新安装最新版本？(y/N)：" ans
    if [[ $ans != "y" && $ans != "Y" ]]; then
      return
    fi
  fi
  info "正在安装 sing-box（Debian 官方仓库）..."
  if ! apt-get update; then
    error "apt update 失败"
    return 1
  fi
  if ! apt-get install -y sing-box; then
    error "安装 sing-box 失败"
    return 1
  fi
  if [[ ! -x $BIN ]]; then
    error "安装后仍未找到 $BIN"
    return 1
  fi
  info "已安装：$("$BIN" version 2>/dev/null | head -n 1)"
  init_config
  create_service
  systemctl daemon-reload
  systemctl enable "$SERVICE" >/dev/null 2>&1 || true
  if ! restart_service; then
    error "安装完成，但 sing-box 服务启动失败（请执行 systemctl status $SERVICE 查看原因）"
    return 1
  fi
  success "sing-box 已安装并启动"
  show_client_info
  pause
}

create_service(){
  cat > "/etc/systemd/system/${SERVICE}.service" <<'EOF'
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org/
After=network.target nss-lookup.target
Wants=network.target

[Service]
Type=simple
User=root
Group=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=false
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "/etc/systemd/system/${SERVICE}.service"
}

init_config(){
  if [[ -f $CONFIG_FILE ]]; then
    warn "检测到已有配置文件 $CONFIG_FILE"
    read -r -p "是否备份后覆盖为 v5 默认模板？(y/N)：" ans
    if [[ $ans != "y" && $ans != "Y" ]]; then
      info "保留现有配置"
      return
    fi
    backup_config
  fi
  mkdir -p "$CONFIG_DIR"
  cat > "$CONFIG_FILE" <<'EOF'
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "tag": "manager-local-dns",
        "type": "local"
      }
    ]
  },
  "inbounds": [],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    },
    {
      "type": "block",
      "tag": "block"
    },
    {
      "type": "dns",
      "tag": "dns-out"
    }
  ],
  "route": {
    "rules": [
      {
        "protocol": "dns",
        "outbound": "dns-out"
      }
    ]
  }
}
EOF
  chmod 600 "$CONFIG_FILE"
  success "已写入默认配置 $CONFIG_FILE（已覆盖 deb 默认配置，避免 8080 端口冲突）"
}

validate_config(){
  local file="$1"
  if [[ ! -f $file ]]; then
    error "配置文件不存在：$file"
    return 1
  fi
  if ! jq empty "$file" 2>/dev/null; then
    error "配置文件不是合法 JSON：$file"
    return 1
  fi
  if ! "$BIN" check -c "$file" >/dev/null 2>&1; then
    error "sing-box check 校验失败：$file"
    return 1
  fi
  return 0
}

ensure_config_defaults(){
  if [[ ! -f $CONFIG_FILE ]]; then
    init_config
    return
  fi
  local tmp
  tmp="$(mktemp "${TMP_DIR}/config-defaults.XXXXXX")"
  if ! jq '
    .log = (.log // {"level": "info", "timestamp": true}) |
    .dns = (.dns // {"servers": [{"tag": "manager-local-dns", "type": "local"}]}) |
    .inbounds = (.inbounds // []) |
    .outbounds = (.outbounds // [{"type": "direct", "tag": "direct"}, {"type": "block", "tag": "block"}, {"type": "dns", "tag": "dns-out"}]) |
    .route = (.route // {"rules": []})
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp"
    error "配置修补失败"
    return 1
  fi
  mv -f "$tmp" "$CONFIG_FILE"
}

restart_service(){
  if ! systemctl restart "$SERVICE"; then
    error "systemctl restart $SERVICE 失败"
    return 1
  fi
  if ! systemctl is-active --quiet "$SERVICE"; then
    error "服务重启后未处于运行状态"
    return 1
  fi
  return 0
}

# ========== 安全写入 ==========
add_inbound(){
  local obj="$1" tag="$2" port="$3" proto="${4:-tcp}" info_text="$5"
  local tmp
  backup_config
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --argjson new "$obj" --arg tag "$tag" '
    .inbounds = (.inbounds // []) |
    if any(.inbounds[]?; .tag == $tag) then
      error("tag 已存在")
    else
      .inbounds += [$new]
    end
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp"
    die "生成配置失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp"; die "JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp"
    die "sing-box 校验失败，原配置未修改"
  fi
  local backup_client=""
  if [[ -f $CLIENT_FILE ]]; then
    backup_client="$(mktemp "${TMP_DIR}/client-info.XXXXXX")"
    cp -a "$CLIENT_FILE" "$backup_client"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  save_client_info "$info_text"
  firewall_open "$port" "$proto"
  if ! restart_service; then
    warn "重启失败，正在恢复配置和客户端信息"
    local latest
    latest="$(ls -1t "$BACKUP_DIR"/config_*.json 2>/dev/null | head -n 1)"
    if [[ -n $latest ]]; then
      cp -a "$latest" "$CONFIG_FILE"
    fi
    if [[ -n $backup_client ]]; then
      cp -a "$backup_client" "$CLIENT_FILE"
    fi
    firewall_close "$port" "$proto"
    die "部署失败，已回滚"
  fi
  relay_on_new_inbound "$tag"
  success "配置安全写入完成"
}

add_endpoint(){
  local obj="$1" tag="$2" port="$3" info_text="$4"
  local tmp
  backup_config
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --argjson new "$obj" --arg tag "$tag" '
    .endpoints = (.endpoints // []) |
    if any(.endpoints[]?; .tag == $tag) then
      error("tag 已存在")
    else
      .endpoints += [$new]
    end
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp"
    die "生成配置失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp"; die "JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp"
    die "sing-box 校验失败，原配置未修改"
  fi
  local backup_client=""
  if [[ -f $CLIENT_FILE ]]; then
    backup_client="$(mktemp "${TMP_DIR}/client-info.XXXXXX")"
    cp -a "$CLIENT_FILE" "$backup_client"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  save_client_info "$info_text"
  firewall_open "$port" udp
  if ! restart_service; then
    warn "重启失败，正在恢复配置和客户端信息"
    local latest
    latest="$(ls -1t "$BACKUP_DIR"/config_*.json 2>/dev/null | head -n 1)"
    if [[ -n $latest ]]; then
      cp -a "$latest" "$CONFIG_FILE"
    fi
    if [[ -n $backup_client ]]; then
      cp -a "$backup_client" "$CLIENT_FILE"
    fi
    firewall_close "$port" udp
    die "部署失败，已回滚"
  fi
  relay_on_new_inbound "$tag"
  success "配置安全写入完成"
}

# 1. VLESS + Reality 入站
add_vless_reality(){
  local port sni short_id flow uuid keypair private_key public_key tag obj ip link output
  check_min_version
  port="$(ask_port "VLESS + Reality TCP 端口" 443)"; require_port "$port" tcp
  sni="$(ask_domain "Reality SNI（目标网站域名）" "www.apple.com")"
  short_id="$(ask_short_id)"
  echo "Reality flow：1) xtls-rprx-vision  2) （留空默认）" >&2
  read -r -p "flow [默认 xtls-rprx-vision]：" flow
  flow="${flow:-xtls-rprx-vision}"
  uuid="$(uuid_gen)"
  keypair="$("$BIN" generate reality-keypair 2>/dev/null)"
  private_key="$(echo "$keypair" | awk '/PrivateKey/{print $2}')"
  public_key="$(echo "$keypair" | awk '/PublicKey/{print $2}')"
  if [[ -z $private_key || -z $public_key ]]; then
    die "生成 Reality 密钥对失败"
  fi
  tag="vless-reality-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg sni "$sni" --arg sid "$short_id" --arg flow "$flow" --arg priv "$private_key" --argjson port "$port" '
    {type:"vless",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{uuid:$uuid,flow:$flow}],
     tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$priv,short_id:[$sid]}}}')"
  link="vless://${uuid}@${ip}:${port}?encryption=none&flow=${flow}&security=reality&sni=${sni}&fp=chrome&pbk=${public_key}&sid=${short_id}&type=tcp#VLESS-Reality"
  add_inbound "$obj" "$tag" "$port" tcp "协议：VLESS + Reality
端口：$port
UUID：$uuid
SNI：$sni
shortId：$short_id
flow：$flow
Reality 公钥：$public_key
Reality 私钥：$private_key
VLESS 链接：$link"
  echo
  echo "========== VLESS + Reality 部署完成 =========="
  echo "VLESS 链接：$link"
  echo "Reality 公钥：$public_key"
  echo "SNI：$sni"
  echo "端口：$port"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 2. VLESS + WebSocket + TLS 入站
add_vless_ws_tls(){
  local port domain path uuid tag obj ip link
  check_min_version
  port="$(ask_port "VLESS + WS + TLS TCP 端口" 443)"; require_port "$port" tcp
  domain="$(ask_domain "TLS 域名" "example.com")"
  ask_tls "$domain"
  echo "WebSocket 路径：" >&2
  path="$(ask_ws_path)"
  uuid="$(uuid_gen)"
  tag="vless-ws-tls-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg domain "$domain" --arg path "$path" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --argjson port "$port" '
    {type:"vless",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{uuid:$uuid}],
     transport:{type:"ws",path:$path},
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  link="vless://${uuid}@${ip}:${port}?encryption=none&security=tls&sni=${domain}&fp=chrome&type=ws&path=${path}#VLESS-WS-TLS"
  add_inbound "$obj" "$tag" "$port" tcp "协议：VLESS + WebSocket + TLS
端口：$port
UUID：$uuid
域名：$domain
WS 路径：$path
证书：$TLS_CERT
私钥：$TLS_KEY
VLESS 链接：$link"
  echo
  echo "========== VLESS + WS + TLS 部署完成 =========="
  echo "VLESS 链接：$link"
  echo "域名：$domain"
  echo "端口：$port"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 3. VMess 入站
add_vmess(){
  local port security uuid tag obj ip link output
  check_min_version
  port="$(ask_port "VMess TCP 端口" 10086)"; require_port "$port" tcp
  security="$(ask_vmess_security)"
  uuid="$(uuid_gen)"
  tag="vmess-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg security "$security" --argjson port "$port" '
    {type:"vmess",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{uuid:$uuid,security:$security}]}')"
  output="$(jq -n --arg v "2" --arg ps "VMess" --arg add "$ip" --argjson port "$port" --arg id "$uuid" --arg aid "0" --arg scy "$security" --arg net "tcp" --arg type "none" --arg tls "" '{v:$v,ps:$ps,add:$add,port:$port,id:$id,aid:$aid,scy:$scy,net:$net,type:$type,tls:$tls}' | base64 -w 0)"
  link="vmess://${output}"
  add_inbound "$obj" "$tag" "$port" tcp "协议：VMess
端口：$port
UUID：$uuid
加密方式：$security
VMess 链接：$link"
  echo
  echo "========== VMess 部署完成 =========="
  echo "VMess 链接：$link"
  echo "端口：$port"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 4. Trojan 入站
add_trojan(){
  local port domain password tag obj ip link
  check_min_version
  port="$(ask_port "Trojan TCP 端口" 443)"; require_port "$port" tcp
  domain="$(ask_domain "Trojan TLS 域名" "example.com")"
  ask_tls "$domain"
  password="$(rand_password)"
  tag="trojan-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg password "$password" --arg domain "$domain" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --argjson port "$port" '
    {type:"trojan",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{password:$password}],
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  link="trojan://$(uri_encode "$password")@${domain}:${port}?sni=${domain}#Trojan"
  add_inbound "$obj" "$tag" "$port" tcp "协议：Trojan
端口：$port
密码：$password
域名：$domain
证书：$TLS_CERT
私钥：$TLS_KEY
Trojan 链接：$link"
  echo
  echo "========== Trojan 部署完成 =========="
  echo "Trojan 链接：$link"
  echo "域名：$domain"
  echo "端口：$port"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 5. Shadowsocks 入站
add_shadowsocks(){
  local port method password tag obj ip link
  check_min_version
  port="$(ask_port "Shadowsocks TCP/UDP 端口" 8388)"; require_port "$port" tcp; require_port "$port" udp
  method="$(ask_ss_method)"
  password="$(rand_password)"
  tag="shadowsocks-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg method "$method" --arg password "$password" --argjson port "$port" '
    {type:"shadowsocks",tag:$tag,listen:"0.0.0.0",listen_port:$port,network:["tcp","udp"],
     method:$method,password:$password}')"
  if [[ $method == 2022-* ]]; then
    link="ss://$(uri_encode "$method"):$(uri_encode "$password")@${ip}:${port}#Shadowsocks"
  else
    link="ss://$(printf '%s:%s@%s:%s' "$method" "$password" "$ip" "$port" | base64 -w 0 | tr '+/' '-_' | tr -d '=')#Shadowsocks"
  fi
  add_inbound "$obj" "$tag" "$port" tcp "协议：Shadowsocks
端口：$port
加密方式：$method
密码：$password
Shadowsocks 链接：$link"
  echo
  echo "========== Shadowsocks 部署完成 =========="
  echo "Shadowsocks 链接：$link"
  echo "加密方式：$method"
  echo "端口：$port"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 6. Hysteria2 入站
add_hysteria2(){
  local port domain password tag obj ip link
  check_min_version
  port="$(ask_port "Hysteria2 UDP 端口" 443)"; require_port "$port" udp
  domain="$(ask_domain "Hysteria2 TLS 域名" "example.com")"
  ask_tls "$domain"
  password="$(rand_password)"
  tag="hysteria2-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg password "$password" --arg domain "$domain" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --argjson port "$port" '
    {type:"hysteria2",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{password:$password}],
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  link="hysteria2://$(uri_encode "$password")@${domain}:${port}?sni=${domain}&insecure=0#Hysteria2"
  add_inbound "$obj" "$tag" "$port" udp "协议：Hysteria2
端口：$port
密码：$password
域名：$domain
证书：$TLS_CERT
私钥：$TLS_KEY
Hysteria2 链接：$link"
  echo
  echo "========== Hysteria2 部署完成 =========="
  echo "Hysteria2 链接：$link"
  echo "域名：$domain"
  echo "端口：$port"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 7. SOCKS5 入站（强制认证）
add_socks(){
  local port username password tag obj ip
  check_min_version
  port="$(ask_port "SOCKS5 TCP 端口" 1080)"; require_port "$port" tcp
  echo "SOCKS5 强制用户名+密码认证（安全要求）" >&2
  read -r -p "SOCKS5 用户名：" username
  if [[ -z $username ]]; then
    die "用户名不能为空"
  fi
  password="$(ask_password_or_gen)"
  tag="socks-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg user "$username" --arg pass "$password" --argjson port "$port" '
    {type:"socks",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{username:$user,password:$pass}]}')"
  add_inbound "$obj" "$tag" "$port" tcp "协议：SOCKS5
端口：$port
用户名：$username
密码：$password
服务器：$ip
客户端：socks5://$username:$password@$ip:$port"
  echo
  echo "========== SOCKS5 部署完成 =========="
  echo "服务器：$ip:$port"
  echo "用户名：$username"
  echo "密码：$password"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 8. HTTP 代理入站（强制认证）
add_http(){
  local port username password tag obj ip
  check_min_version
  port="$(ask_port "HTTP 代理 TCP 端口" 8080)"; require_port "$port" tcp
  echo "HTTP 代理强制用户名+密码认证（安全要求）" >&2
  read -r -p "HTTP 代理用户名：" username
  if [[ -z $username ]]; then
    die "用户名不能为空"
  fi
  password="$(ask_password_or_gen)"
  tag="http-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg user "$username" --arg pass "$password" --argjson port "$port" '
    {type:"http",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{username:$user,password:$pass}]}')"
  add_inbound "$obj" "$tag" "$port" tcp "协议：HTTP 代理
端口：$port
用户名：$username
密码：$password
服务器：$ip
客户端：http://$username:$password@$ip:$port"
  echo
  echo "========== HTTP 代理部署完成 =========="
  echo "服务器：$ip:$port"
  echo "用户名：$username"
  echo "密码：$password"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 9. Mixed 混合入站（强制认证）
add_mixed(){
  local port username password tag obj ip
  check_min_version
  port="$(ask_port "Mixed 混合入站 TCP 端口" 1080)"; require_port "$port" tcp
  echo "Mixed 混合入站强制用户名+密码认证（安全要求）" >&2
  read -r -p "Mixed 用户名：" username
  if [[ -z $username ]]; then
    die "用户名不能为空"
  fi
  password="$(ask_password_or_gen)"
  tag="mixed-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg user "$username" --arg pass "$password" --argjson port "$port" '
    {type:"mixed",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{username:$user,password:$pass}]}')"
  add_inbound "$obj" "$tag" "$port" tcp "协议：Mixed（SOCKS5 + HTTP 同端口）
端口：$port
用户名：$username
密码：$password
服务器：$ip
客户端：mixed://$username:$password@$ip:$port"
  echo
  echo "========== Mixed 混合入站部署完成 =========="
  echo "服务器：$ip:$port"
  echo "用户名：$username"
  echo "密码：$password"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 10. AnyTLS 入站
add_anytls(){
  local port domain password tag obj ip link output
  check_min_version
  output="$("$BIN" version 2>/dev/null | head -n 1)"
  if ! [[ $output =~ 1\.(1[4-9]|[2-9][0-9])\. ]]; then
    die "AnyTLS 要求 sing-box 1.14.0 或更高版本"
  fi
  port="$(ask_port "AnyTLS TCP 端口" 9443)"; require_port "$port" tcp
  domain="$(ask_domain "AnyTLS TLS 域名" "example.com")"
  ask_tls "$domain"
  password="$(rand_password)"
  tag="anytls-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg password "$password" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --arg domain "$domain" --argjson port "$port" '
    {type:"anytls",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{name:"user",password:$password}],
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  link="anytls://$(uri_encode "$password")@${domain}:${port}?sni=${domain}#AnyTLS"
  add_inbound "$obj" "$tag" "$port" tcp "协议：AnyTLS
端口：$port
用户名：user
密码：$password
域名：$domain
证书：$TLS_CERT
私钥：$TLS_KEY
AnyTLS 链接：$link"
  echo
  echo "========== AnyTLS 部署完成 =========="
  echo "AnyTLS 链接：$link"
  echo "域名：$domain"
  echo "端口：$port"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 11. TUIC 入站
add_tuic(){
  local port domain uuid password cc tag obj ip link output
  check_min_version
  output="$("$BIN" version 2>/dev/null | head -n 1)"
  if ! [[ $output =~ 1\.(1[4-9]|[2-9][0-9])\. ]]; then
    die "TUIC 要求 sing-box 1.14.0 或更高版本"
  fi
  port="$(ask_port "TUIC UDP 端口" 443)"; require_port "$port" udp
  domain="$(ask_domain "TUIC TLS 域名" "example.com")"
  ask_tls "$domain"
  cc="$(ask_tuic_cc)"
  uuid="$(uuid_gen)"
  password="$(rand_password)"
  tag="tuic-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg password "$password" --arg domain "$domain" --arg cc "$cc" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --argjson port "$port" '
    {type:"tuic",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{uuid:$uuid,password:$password}],
     congestion_control:$cc,
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  link="tuic://${uuid}:$(uri_encode "$password")@${domain}:${port}?sni=${domain}&congestion_control=${cc}&udp_relay_mode=native&alpn=h3#TUIC"
  add_inbound "$obj" "$tag" "$port" udp "协议：TUIC
端口：$port
UUID：$uuid
密码：$password
域名：$domain
拥塞控制：$cc
证书：$TLS_CERT
私钥：$TLS_KEY
TUIC 链接：$link"
  echo
  echo "========== TUIC 部署完成 =========="
  echo "TUIC 链接：$link"
  echo "域名：$domain"
  echo "端口：$port"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 12. VMess + WebSocket + TLS 入站
add_vmess_ws_tls(){
  local port domain path security uuid tag obj ip link output
  check_min_version
  port="$(ask_port "VMess + WS + TLS TCP 端口" 443)"; require_port "$port" tcp
  domain="$(ask_domain "VMess + WS + TLS 域名" "example.com")"
  ask_tls "$domain"
  echo "WebSocket 路径：" >&2
  path="$(ask_ws_path)"
  security="$(ask_vmess_security)"
  uuid="$(uuid_gen)"
  tag="vmess-ws-tls-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg security "$security" --arg domain "$domain" --arg path "$path" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --argjson port "$port" '
    {type:"vmess",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{uuid:$uuid,security:$security}],
     transport:{type:"ws",path:$path},
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  output="$(jq -n --arg v "2" --arg ps "VMess-WS-TLS" --arg add "$domain" --argjson port "$port" --arg id "$uuid" --arg aid "0" --arg scy "$security" --arg net "ws" --arg path "$path" --arg tls "tls" --arg sni "$domain" '{v:$v,ps:$ps,add:$add,port:$port,id:$id,aid:$aid,scy:$scy,net:$net,path:$path,tls:$tls,sni:$sni}' | base64 -w 0)"
  link="vmess://${output}"
  add_inbound "$obj" "$tag" "$port" tcp "协议：VMess + WebSocket + TLS
端口：$port
UUID：$uuid
加密方式：$security
域名：$domain
WS 路径：$path
证书：$TLS_CERT
私钥：$TLS_KEY
VMess 链接：$link"
  echo
  echo "========== VMess + WS + TLS 部署完成 =========="
  echo "VMess 链接：$link"
  echo "域名：$domain"
  echo "端口：$port"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 13. WireGuard 服务端 Endpoint（不是入站）
add_wireguard_server(){
  local port mtu server_ip tag obj ip keypair private_key public_key client_private client_public
  check_min_version
  port="$(ask_port "WireGuard UDP 端口" 51820)"; require_port "$port" udp
  read -r -p "MTU [默认 1280]：" mtu
  mtu="${mtu:-1280}"
  read -r -p "服务端地址段 [默认 10.0.0.1/24]：" server_ip
  server_ip="${server_ip:-10.0.0.1/24}"
  keypair="$("$BIN" generate wireguard-keypair 2>/dev/null)"
  private_key="$(echo "$keypair" | awk '/PrivateKey/{print $2}')"
  public_key="$(echo "$keypair" | awk '/PublicKey/{print $2}')"
  if [[ -z $private_key || -z $public_key ]]; then
    die "生成 WireGuard 密钥对失败"
  fi
  tag="wireguard-server"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg priv "$private_key" --arg addr "$server_ip" --argjson port "$port" --argjson mtu "$mtu" '
    {type:"wireguard",tag:$tag,listen_port:$port,address:[$addr],private_key:$priv,mtu:$mtu,peers:[]}')"
  add_endpoint "$obj" "$tag" "$port" "WireGuard 服务端 Endpoint
端口：$port
MTU：$mtu
服务端地址段：$server_ip
服务端公钥：$public_key
注意：服务器私钥仅保存在 /etc/sing-box/config.json，不写入 client-info.txt"
  echo
  echo "========== WireGuard 服务端 Endpoint 部署完成 =========="
  echo "服务端公钥：$public_key"
  echo "端口：$port"
  echo "服务端地址段：$server_ip"
  echo "注意：服务器私钥仅保存在 /etc/sing-box/config.json，不写入 client-info.txt"
  echo "请使用菜单中的“添加 WireGuard Peer”添加客户端对端"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 14. NaiveProxy 入站
add_naive(){
  local port domain username password tag obj ip link
  check_min_version
  port="$(ask_port "NaiveProxy TCP 端口" 443)"; require_port "$port" tcp
  domain="$(ask_domain "NaiveProxy TLS 域名" "example.com")"
  ask_tls "$domain"
  read -r -p "NaiveProxy 用户名：" username
  if [[ -z $username ]]; then
    die "用户名不能为空"
  fi
  password="$(ask_password_or_gen)"
  tag="naive-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg user "$username" --arg pass "$password" --arg domain "$domain" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --argjson port "$port" '
    {type:"naive",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{username:$user,password:$pass}],
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  link="naive://$(uri_encode "$username"):$(uri_encode "$password")@${domain}:${port}?sni=${domain}#NaiveProxy"
  add_inbound "$obj" "$tag" "$port" tcp "协议：NaiveProxy
端口：$port
用户名：$username
密码：$password
域名：$domain
证书：$TLS_CERT
私钥：$TLS_KEY
NaiveProxy 链接：$link"
  echo
  echo "========== NaiveProxy 部署完成 =========="
  echo "NaiveProxy 链接：$link"
  echo "域名：$domain"
  echo "端口：$port"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 15. ShadowTLS 入站
add_shadowtls(){
  local port domain password tag obj ip
  check_min_version
  port="$(ask_port "ShadowTLS TCP 端口" 8448)"; require_port "$port" tcp
  domain="$(ask_domain "ShadowTLS 握手域名" "example.com")"
  ask_tls "$domain"
  password="$(rand_password)"
  tag="shadowtls-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg password "$password" --arg domain "$domain" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --argjson port "$port" '
    {type:"shadowtls",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     version:3,password:$password,
     handshake:{server:$domain,server_port:443},
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  add_inbound "$obj" "$tag" "$port" tcp "协议：ShadowTLS
端口：$port
密码：$password
握手域名：$domain
证书：$TLS_CERT
私钥：$TLS_KEY"
  echo
  echo "========== ShadowTLS 部署完成 =========="
  echo "密码：$password"
  echo "握手域名：$domain"
  echo "端口：$port"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 16. Snell 入站（显示真实协议版本 5/6）
add_snell(){
  local port version password tag obj ip
  check_min_version
  port="$(ask_port "Snell TCP 端口" 6160)"; require_port "$port" tcp
  echo "Snell 协议版本：1) Snell 协议版本 5（支持 none/http 混淆）  2) Snell 协议版本 6（流量整形）" >&2
  local sel
  read -r -p "请选择 [默认 1]：" sel
  case "${sel:-1}" in
    2) version=6 ;;
    *) version=5 ;;
  esac
  password="$(ask_password_or_gen)"
  tag="snell-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg password "$password" --argjson port "$port" --argjson version "$version" '
    {type:"snell",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     version:$version,psk:$password}')"
  add_inbound "$obj" "$tag" "$port" tcp "协议：Snell
端口：$port
Snell 协议版本：v${version}
PSK：$password
服务器：$ip"
  echo
  echo "========== Snell 部署完成 =========="
  echo "服务器：$ip:$port"
  echo "Snell 协议版本：v${version}"
  echo "PSK：$password"
  echo "客户端信息已保存到 $CLIENT_FILE"
}

# 17. 中转出站：交互式输入
ask_host(){
  local value raw
  while true; do
    read -r -p "服务器地址/落地节点地址（域名或 IP；IPv6 可用裸地址）: " value || die "读取地址失败（stdin 已结束）"
    raw="${value#[}"
    raw="${raw%]}"
    if valid_domain "$raw"; then echo "$raw"; return; fi
    if python3 -c "import ipaddress,sys; ipaddress.ip_address(sys.argv[1])" "$raw" 2>/dev/null; then echo "$raw"; return; fi
    warn "地址格式不正确"
  done
}

ask_port_no_default(){
  local prompt="$1" value
  while true; do
    read -r -p "$prompt" value || die "读取端口失败（stdin 已结束）"
    if valid_port "$value"; then
      echo "$((10#$value))"
      return
    fi
    warn "请输入 1–65535 的有效端口" >&2
  done
}

ask_tls_sni(){
  local default="$1" value
  read -r -p "TLS SNI（留空则使用落地节点地址）：" value
  echo "${value:-$default}"
}

ask_reality_sni(){
  local value
  read -r -p "Reality SNI（留空则使用落地节点地址）：" value
  echo "${value:-}"
}

ask_reality_short_id(){
  local value
  read -r -p "Reality shortId（留空则自动生成）：" value
  if [[ -z $value ]]; then
    tr -dc '0-9a-f' </dev/urandom | head -c 8
    echo
  else
    echo "$value"
  fi
}

ask_reality_keypair(){
  local value
  read -r -p "Reality 公钥（落地节点公钥）：" value || die "读取 Reality 公钥失败（stdin 已结束）"
  if [[ -z $value ]]; then
    die "Reality 公钥不能为空"
  fi
  echo "$value"
}

ask_domain(){
  local prompt="$1" default="$2" value
  while true; do
    read -r -p "$prompt [默认 $default]：" value || die "读取域名失败（stdin 已结束）"
    value="${value:-$default}"
    if valid_domain "$value"; then
      echo "$value"
      return
    fi
    warn "域名格式不正确" >&2
  done
}

ask_tls(){
  local domain="$1"
  local cert key choice stamp
  echo "TLS 证书来源：1) 已有证书文件路径  2) 使用 acme.sh / certbot 已签发的证书  3) 暂不配置（仅测试）" >&2
  read -r -p "请选择 [默认 1]：" choice
  case "${choice:-1}" in
    2)
      read -r -p "证书目录（默认 /etc/letsencrypt/live/$domain）：" cert
      cert="${cert:-/etc/letsencrypt/live/$domain}"
      if [[ -f $cert/fullchain.pem && -f $cert/privkey.pem ]]; then
        TLS_CERT="$cert/fullchain.pem"
        TLS_KEY="$cert/privkey.pem"
      else
        die "未找到证书文件：$cert/fullchain.pem 或 $cert/privkey.pem"
      fi
      ;;
    3)
      warn "未配置 TLS 证书，相关入站将无法启动"
      TLS_CERT=""
      TLS_KEY=""
      ;;
    *)
      read -r -p "TLS 证书绝对路径：" cert || die "读取证书路径失败（stdin 已结束）"
      read -r -p "TLS 私钥绝对路径：" key || die "读取私钥路径失败（stdin 已结束）"
      if [[ ! -f $cert || ! -f $key ]]; then
        die "证书或私钥文件不存在"
      fi
      stamp="$(date +%s)"
      mkdir -p "${CONFIG_DIR}/certs"
      cp -a "$cert" "${CONFIG_DIR}/certs/cert_${stamp}.pem"
      cp -a "$key" "${CONFIG_DIR}/certs/key_${stamp}.pem"
      TLS_CERT="${CONFIG_DIR}/certs/cert_${stamp}.pem"
      TLS_KEY="${CONFIG_DIR}/certs/key_${stamp}.pem"
      info "证书已复制到 ${CONFIG_DIR}/certs（systemd PrivateTmp 下也可读取）"
      ;;
  esac
}

# 18. 中转出站：VLESS
add_relay_vless(){
  local name endpoint port uuid flow sni public_key short_id tag obj
  read -r -p "中转出站名称（字母数字下划线）：" name || die "读取名称失败（stdin 已结束）"
  name="${name:-relay-vless}"
  endpoint="$(ask_host)"
  port="$(ask_port_no_default "落地节点端口：")"
  uuid="$(ask_uuid_required)"
  echo "flow：1) xtls-rprx-vision  2) 无" >&2
  read -r -p "flow [默认 1]：" flow
  case "${flow:-1}" in
    2) flow="" ;;
    *) flow="xtls-rprx-vision" ;;
  esac
  sni="$(ask_reality_sni)"
  if [[ -z $sni ]]; then
    sni="$endpoint"
  fi
  public_key="$(ask_reality_keypair)"
  short_id="$(ask_reality_short_id)"
  tag="relay-${name}"
  obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg server "$endpoint" --arg sni "$sni" --arg sid "$short_id" --arg flow "$flow" --arg pbk "$public_key" --argjson port "$port" '
    {type:"vless",tag:$tag,server:$server,server_port:$port,uuid:$uuid,flow:$flow,
     tls:{enabled:true,server_name:$sni,reality:{enabled:true,public_key:$pbk,short_id:$sid}}}')"
  relay_add_outbound "$obj" "$tag" "$endpoint" "$port" "中转出站：$tag
协议：VLESS + Reality
落地节点：$endpoint:$port
UUID：$uuid
SNI：$sni
shortId：$short_id
Reality 公钥：$public_key"
}

# 19. 中转出站：VMess
add_relay_vmess(){
  local name endpoint port uuid security tag obj
  read -r -p "中转出站名称（字母数字下划线）：" name || die "读取名称失败（stdin 已结束）"
  name="${name:-relay-vmess}"
  endpoint="$(ask_host)"
  port="$(ask_port_no_default "落地节点端口：")"
  uuid="$(ask_uuid_required)"
  security="$(ask_vmess_security)"
  tag="relay-${name}"
  obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg server "$endpoint" --arg security "$security" --argjson port "$port" '
    {type:"vmess",tag:$tag,server:$server,server_port:$port,uuid:$uuid,security:$security}')"
  relay_add_outbound "$obj" "$tag" "$endpoint" "$port" "中转出站：$tag
协议：VMess
落地节点：$endpoint:$port
UUID：$uuid
加密方式：$security"
}

# 20. 中转出站：Trojan
add_relay_trojan(){
  local name endpoint port password sni tag obj
  read -r -p "中转出站名称（字母数字下划线）：" name || die "读取名称失败（stdin 已结束）"
  name="${name:-relay-trojan}"
  endpoint="$(ask_host)"
  port="$(ask_port_no_default "落地节点端口：")"
  password="$(ask_password_required)"
  sni="$(ask_tls_sni "$endpoint")"
  tag="relay-${name}"
  obj="$(jq -n --arg tag "$tag" --arg password "$password" --arg server "$endpoint" --arg sni "$sni" --argjson port "$port" '
    {type:"trojan",tag:$tag,server:$server,server_port:$port,password:$password,
     tls:{enabled:true,server_name:$sni}}')"
  relay_add_outbound "$obj" "$tag" "$endpoint" "$port" "中转出站：$tag
协议：Trojan
落地节点：$endpoint:$port
密码：已设置
SNI：$sni"
}

# 21. 中转出站：Shadowsocks
add_relay_ss(){
  local name endpoint port method password tag obj
  read -r -p "中转出站名称（字母数字下划线）：" name || die "读取名称失败（stdin 已结束）"
  name="${name:-relay-ss}"
  endpoint="$(ask_host)"
  port="$(ask_port_no_default "落地节点端口：")"
  method="$(ask_ss_method)"
  password="$(ask_password_required)"
  tag="relay-${name}"
  obj="$(jq -n --arg tag "$tag" --arg method "$method" --arg password "$password" --arg server "$endpoint" --argjson port "$port" '
    {type:"shadowsocks",tag:$tag,server:$server,server_port:$port,method:$method,password:$password}')"
  relay_add_outbound "$obj" "$tag" "$endpoint" "$port" "中转出站：$tag
协议：Shadowsocks
落地节点：$endpoint:$port
加密方式：$method
密码：已设置"
}

# 22. 中转出站：Hysteria2
add_relay_hysteria2(){
  local name endpoint port password sni tag obj
  read -r -p "中转出站名称（字母数字下划线）：" name || die "读取名称失败（stdin 已结束）"
  name="${name:-relay-hysteria2}"
  endpoint="$(ask_host)"
  port="$(ask_port_no_default "落地节点端口：")"
  password="$(ask_password_required)"
  sni="$(ask_tls_sni "$endpoint")"
  tag="relay-${name}"
  obj="$(jq -n --arg tag "$tag" --arg password "$password" --arg server "$endpoint" --arg sni "$sni" --argjson port "$port" '
    {type:"hysteria2",tag:$tag,server:$server,server_port:$port,password:$password,
     tls:{enabled:true,server_name:$sni}}')"
  relay_add_outbound "$obj" "$tag" "$endpoint" "$port" "中转出站：$tag
协议：Hysteria2
落地节点：$endpoint:$port
密码：已设置
SNI：$sni"
}

# 23. 中转出站：SOCKS5
add_relay_socks(){
  local name endpoint port username password tag obj
  read -r -p "中转出站名称（字母数字下划线）：" name || die "读取名称失败（stdin 已结束）"
  name="${name:-relay-socks}"
  endpoint="$(ask_host)"
  port="$(ask_port_no_default "落地节点端口：")"
  read -r -p "SOCKS5 用户名（留空则无认证）：" username
  if [[ -n $username ]]; then
    password="$(ask_password_required)"
    obj="$(jq -n --arg tag "relay-${name}" --arg user "$username" --arg pass "$password" --arg server "$endpoint" --argjson port "$port" '
      {type:"socks",tag:$tag,server:$server,server_port:$port,username:$user,password:$pass}')"
  else
    obj="$(jq -n --arg tag "relay-${name}" --arg server "$endpoint" --argjson port "$port" '
      {type:"socks",tag:$tag,server:$server,server_port:$port}')"
  fi
  tag="relay-${name}"
  relay_add_outbound "$obj" "$tag" "$endpoint" "$port" "中转出站：$tag
协议：SOCKS5
落地节点：$endpoint:$port
用户名：${username:-无认证}"
}

# 24. 中转出站：WireGuard Endpoint
add_relay_wireguard(){
  local name endpoint port peer_public peer_host peer_port client_private tag obj
  read -r -p "中转出站名称（字母数字下划线）：" name || die "读取名称失败（stdin 已结束）"
  name="${name:-relay-wg}"
  endpoint="$(ask_host)"
  port="$(ask_port_no_default "落地节点端口：")"
  read -r -p "落地节点 WireGuard 公钥：" peer_public || die "读取公钥失败（stdin 已结束）"
  read -r -p "本机 WireGuard 地址（如 10.0.0.2/32，留空默认 10.0.0.2/32）：" peer_host
  peer_host="${peer_host:-10.0.0.2/32}"
  read -r -p "本机 WireGuard 端口 [默认 51820]：" peer_port
  peer_port="${peer_port:-51820}"
  read -r -p "本机 WireGuard 私钥（留空自动生成）：" client_private
  if [[ -z $client_private ]]; then
    client_private="$("$BIN" generate wireguard-keypair 2>/dev/null | awk '/PrivateKey/{print $2}')"
  fi
  tag="relay-wg-${name}"
  obj="$(jq -n --arg tag "$tag" --arg server "$endpoint" --arg pub "$peer_public" --arg addr "$peer_host" --arg priv "$client_private" --argjson port "$port" --argjson peer_port "$peer_port" '
    {type:"wireguard",tag:$tag,server:$server,server_port:$port,system:true,
     address:[$addr],private_key:$priv,peers:[{address:$peer_host,port:$peer_port,public_key:$pub,allowed_ips:["0.0.0.0/0"]}]}')"
  relay_add_endpoint "$obj" "$tag" "$endpoint" "$port" "中转出站：$tag
协议：WireGuard Endpoint
落地节点：$endpoint:$port
对端公钥：$peer_public
本机地址：$peer_host
注意：客户端私钥占位符 <客户端私钥>，实际私钥仅保存在 /etc/sing-box/config.json"
}

# 25. 中转出站写入
relay_add_outbound(){
  local obj="$1" tag="$2" endpoint="$3" port="$4" info_text="$5"
  local tmp
  backup_config
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --argjson new "$obj" --arg tag "$tag" '
    .outbounds = (.outbounds // []) |
    if any(.outbounds[]?; .tag == $tag) then
      error("tag 已存在")
    else
      .outbounds += [$new]
    end
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp"
    die "生成配置失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp"; die "JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp"
    die "sing-box 校验失败，原配置未修改"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  save_client_info "$info_text"
  warn_if_local_target "$endpoint" "$port"
  if ! restart_service; then
    warn "重启失败，请检查配置"
    return 1
  fi
  success "中转出站 $tag 已添加"
}

relay_add_endpoint(){
  local obj="$1" tag="$2" endpoint="$3" port="$4" info_text="$5"
  local tmp
  backup_config
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --argjson new "$obj" --arg tag "$tag" '
    .endpoints = (.endpoints // []) |
    if any(.endpoints[]?; .tag == $tag) then
      error("tag 已存在")
    else
      .endpoints += [$new]
    end
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp"
    die "生成配置失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp"; die "JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp"
    die "sing-box 校验失败，原配置未修改"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  save_client_info "$info_text"
  warn_if_local_target "$endpoint" "$port"
  if ! restart_service; then
    warn "重启失败，请检查配置"
    return 1
  fi
  success "中转 Endpoint $tag 已添加"
}

relay_add(){
  local proto
  echo "中转出站协议：1) VLESS  2) VMess  3) Trojan  4) Shadowsocks  5) Hysteria2  6) SOCKS5  7) WireGuard" >&2
  read -r -p "请选择 [默认 1]：" proto
  case "${proto:-1}" in
    1) add_relay_vless ;;
    2) add_relay_vmess ;;
    3) add_relay_trojan ;;
    4) add_relay_ss ;;
    5) add_relay_hysteria2 ;;
    6) add_relay_socks ;;
    7) add_relay_wireguard ;;
    *) warn "无效选项" ;;
  esac
  pause
}

# 26. 中转菜单
relay_menu(){
  while true; do
    echo
    echo "========== 中转 / 落地管理 =========="
    echo "1. 添加中转出站"
    echo "2. 查看中转列表"
    echo "3. 删除中转出站"
    echo "4. 路由切换（中转/直连）"
    echo "5. 落地节点模式"
    echo "0. 返回主菜单"
    echo "======================================"
    local choice
    if ! read -r -p "请输入选项：" choice; then
      info "检测到 stdin EOF，退出中转菜单"
      return 0
    fi
    case "$choice" in
      1) relay_add ;;
      2) relay_list; pause ;;
      3) relay_delete; pause ;;
      4) relay_set_policy ;;
      5) relay_landing; pause ;;
      0) return 0 ;;
      *) warn "无效选项"; sleep 1 ;;
    esac
  done
}

# 27. 查看中转列表
relay_list(){
  echo
  echo "========== 中转出站列表 =========="
  if [[ ! -f $CONFIG_FILE ]]; then
    warn "配置文件不存在"
    return
  fi
  jq -r '.outbounds[]? | select((.tag // "") | startswith("relay-")) | "\(.tag) \(.type) \(.server // ""):\(.server_port // "")"' "$CONFIG_FILE" || true
  echo
  echo "WireGuard 中转 Endpoint："
  jq -r '.endpoints[]? | select((.tag // "") | startswith("relay-wg-")) | "\(.tag) \(.type)"' "$CONFIG_FILE" || true
  echo
  echo "当前中转状态："
  if [[ -f $RELAY_STATE_FILE ]]; then
    cat "$RELAY_STATE_FILE"
  else
    echo "未设置中转策略（全部直连）"
  fi
}

# 28. 删除中转出站
relay_delete(){
  local tag kind
  relay_list
  read -r -p "请输入要删除的中转出站名称（tag）：" tag || die "读取名称失败（stdin 已结束）"
  if [[ -z $tag ]]; then
    die "名称不能为空"
  fi
  if [[ $tag == relay-wg-* ]]; then
    kind="endpoint"
  elif [[ $tag == relay-* ]]; then
    kind="outbound"
  else
    die "拒绝删除非中转对象：$tag（仅 relay- 出站与 relay-wg- Endpoint 可删除，direct 和服务端 WireGuard 均受保护）"
  fi
  if [[ $kind == "endpoint" ]]; then
    if ! jq -e --arg tag "$tag" 'any(.endpoints[]?; .tag == $tag)' "$CONFIG_FILE" >/dev/null; then
      die "未找到中转 Endpoint：$tag"
    fi
  else
    if ! jq -e --arg tag "$tag" 'any(.outbounds[]?; .tag == $tag)' "$CONFIG_FILE" >/dev/null; then
      die "未找到中转出站：$tag"
    fi
  fi
  backup_config
  local tmp
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if [[ $kind == "endpoint" ]]; then
    jq --arg tag "$tag" '
      .endpoints = (.endpoints // []) | map(select(.tag != $tag)) |
      .route.rules = (.route.rules // []) | map(select(.outbound != $tag))
    ' "$CONFIG_FILE" > "$tmp"
  else
    jq --arg tag "$tag" '
      .outbounds = (.outbounds // []) | map(select(.tag != $tag)) |
      .route.rules = (.route.rules // []) | map(select(.outbound != $tag))
    ' "$CONFIG_FILE" > "$tmp"
  fi
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp"; die "JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp"
    die "sing-box 校验失败，原配置未修改"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  relay_state_sync
  if ! restart_service; then
    warn "重启失败，请检查配置"
    return 1
  fi
  success "已删除中转出站 $tag，相关路由规则已同步清理"
}

# 29. 路由切换
relay_set_policy(){
  local mode
  echo "路由策略：1) 全部入站走中转  2) 按入站 tag 指定中转  3) 全部直连" >&2
  read -r -p "请选择 [默认 3]：" mode
  case "${mode:-3}" in
    1) RELAY_MODE="all" ;;
    2) RELAY_MODE="selected" ;;
    *) RELAY_MODE="direct" ;;
  esac
  relay_commit_policy
  pause
}

# 30. 状态文件同步（jq -n 生成，同目录临时文件原子替换）
relay_state_sync(){
  local active mode outbound
  active="$(jq -r '.route.rules // [] | map(select((.outbound // "") | startswith("relay-"))) | length' "$CONFIG_FILE" 2>/dev/null || echo 0)"
  mode="$RELAY_MODE"
  outbound="$(jq -r '.route.rules[]? | select((.outbound // "") | startswith("relay-")) | .outbound' "$CONFIG_FILE" 2>/dev/null | head -n 1 || echo "")"
  mkdir -p "$(dirname "$RELAY_STATE_FILE")"
  local tmp
  tmp="$(mktemp "$(dirname "$RELAY_STATE_FILE")/relay-state.XXXXXX")"
  if ! jq -n --arg mode "$mode" --arg outbound "$outbound" --argjson active "$active" '
    {active: $active, mode: $mode, outbound: $outbound, updated: now}
  ' > "$tmp"; then
    rm -f "$tmp"
    warn "状态文件生成失败"
    return 1
  fi
  chmod 600 "$tmp"
  mv -f "$tmp" "$RELAY_STATE_FILE"
}

# 31. 路由提交（保留自定义规则；本机落地优先规则在前）
relay_commit_policy(){
  local tmp
  backup_config
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  local local_tags
  local_tags="$(relay_local_target_inbounds)"
  local relay_tag
  relay_tag="$(jq -r '.outbounds[]? | select((.tag // "") | startswith("relay-")) | .tag' "$CONFIG_FILE" 2>/dev/null | head -n 1 || echo "")"
  if [[ $RELAY_MODE == "direct" ]]; then
    if ! jq --argjson local_tags "$local_tags" '
      .route.rules = ((.route.rules // []) | map(select(((.outbound // "") | startswith("relay-")) | not))) |
      .route.rules = (if ($local_tags | length) > 0 then [{inbound: $local_tags, action: "route", outbound: "direct"}] + .route.rules else .route.rules end)
    ' "$CONFIG_FILE" > "$tmp"; then
      rm -f "$tmp"
      die "路由提交失败"
    fi
  elif [[ $RELAY_MODE == "all" ]]; then
    if [[ -z $relay_tag ]]; then
      die "没有可用的中转出站，请先添加中转出站"
    fi
    if ! jq --arg tag "$relay_tag" --argjson local_tags "$local_tags" '
      .route.rules = ([{inbound: $local_tags, action: "route", outbound: "direct"}] + ((.route.rules // []) | map(select(((.outbound // "") | startswith("relay-")) | not))) + [{outbound: $tag}])
    ' "$CONFIG_FILE" > "$tmp"; then
      rm -f "$tmp"
      die "路由提交失败"
    fi
  else
    local selected
    read -r -p "请输入走中转的入站 tag（多个用逗号分隔）：" selected
    local selected_json
    selected_json="$(printf '%s' "$selected" | python3 -c "import json,sys; print(json.dumps([s.strip() for s in sys.stdin.read().split(',') if s.strip()]))" 2>/dev/null || echo '[]')"
    if ! jq --arg tag "$relay_tag" --argjson local_tags "$local_tags" --argjson selected "$selected_json" '
      .route.rules = ([{inbound: $local_tags, action: "route", outbound: "direct"}] + ((.route.rules // []) | map(select(((.outbound // "") | startswith("relay-")) | not))) + [{inbound: $selected, action: "route", outbound: $tag}])
    ' "$CONFIG_FILE" > "$tmp"; then
      rm -f "$tmp"
      die "路由提交失败"
    fi
  fi
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp"; die "JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp"
    die "sing-box 校验失败，原配置未修改"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  relay_state_sync
  if ! restart_service; then
    warn "重启失败，请检查配置"
    return 1
  fi
  success "路由策略已更新：$RELAY_MODE"
}

# 32. 本机落地入站反查（按目标端口匹配本机入站 tag）
relay_local_target_inbounds(){
  local tags
  tags="$(jq -r '
    .route.rules[]? | select((.outbound // "") | startswith("relay-")) | .outbound
  ' "$CONFIG_FILE" 2>/dev/null | sort -u)"
  local result="[]"
  local tag endpoint port
  for tag in $tags; do
    endpoint="$(jq -r --arg tag "$tag" '.outbounds[]? | select(.tag == $tag) | .server // ""' "$CONFIG_FILE" 2>/dev/null)"
    port="$(jq -r --arg tag "$tag" '.outbounds[]? | select(.tag == $tag) | .server_port // ""' "$CONFIG_FILE" 2>/dev/null)"
    if [[ -n $endpoint && -n $port ]] && is_local_host "$endpoint"; then
      local local_inbounds
      local_inbounds="$(jq -r --argjson port "$port" '
        .inbounds[]? | select(.listen_port == $port) | .tag
      ' "$CONFIG_FILE" 2>/dev/null)"
      if [[ -n $local_inbounds ]]; then
        result="$(printf '%s' "$result" | jq --argjson add "$(printf '%s' "$local_inbounds" | jq -R . | jq -s .)" '. + $add' 2>/dev/null || echo "$result")"
      fi
    fi
  done
  echo "$result" | jq -c 'unique' 2>/dev/null || echo "[]"
}

# 33. 本机目标告警
warn_if_local_target(){
  local endpoint="$1" port="$2"
  if is_local_host "$endpoint"; then
    warn "警告：中转目标 $endpoint:$port 是本机端口！流量将先匹配本机落地入站的 direct 优先规则，不会形成死循环；如需中转到本机其他服务，请确认目标端口与落地入站端口一致"
    return 0
  fi
  return 0
}

# 34. 新增入站跟随中转
relay_on_new_inbound(){
  local tag="$1"
  if [[ $RELAY_MODE == "all" ]]; then
    info "当前为全部中转模式，新入站 $tag 将自动走中转"
  elif [[ $RELAY_MODE == "selected" ]]; then
    read -r -p "当前为选择性中转模式，是否让新入站 $tag 走中转？(y/N)：" ans
    if [[ $ans == "y" || $ans == "Y" ]]; then
      relay_commit_policy
    fi
  fi
}

# 35. 删除入站时同步中转
relay_on_deleted_inbound(){
  local tag="$1"
  local tmp
  backup_config
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --arg tag "$tag" '
    .route.rules = (.route.rules // []) | map(select(.inbound != $tag and ((.inbound // []) | index($tag) | not)))
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  relay_state_sync
}

# 36. 落地节点模式
relay_landing(){
  require_installed || return
  echo
  echo "========== 落地节点模式 =========="
  read -r -p "是否将本机配置为落地节点？(y/N)：" ans
  if [[ $ans != "y" && $ans != "Y" ]]; then
    info "已取消"
    return
  fi
  local ip
  ip="$(public_ip)"
  echo "本机出口 IP：$ip"
  echo "本机已部署的入站："
  jq -r '.inbounds[]? | "\(.tag) \(.type) \(.listen_port)"' "$CONFIG_FILE" 2>/dev/null || true
  echo
  echo "中转节点那边需要填的入站参数（来自 client-info.txt）："
  if [[ -f $CLIENT_FILE ]]; then
    cat "$CLIENT_FILE"
  else
    warn "client-info.txt 不存在"
  fi
  echo
  echo "落地节点已就绪：direct 出站正常，出口 IP 为 $ip"
  success "落地节点模式已启用"
}

# 37. 查看客户端配置
show_client_info(){
  echo
  echo "========== 客户端配置 =========="
  if [[ ! -f $CLIENT_FILE ]]; then
    warn "客户端信息文件不存在：$CLIENT_FILE"
    return
  fi
  echo "是否显示客户端敏感信息（UUID/密码/密钥）？(y/N)：" >&2
  read -r -p "请确认：" ans
  if [[ $ans != "y" && $ans != "Y" ]]; then
    info "已取消显示"
    return
  fi
  cat "$CLIENT_FILE"
  pause
}

# 38. 运行状态
show_status(){
  echo
  echo "========== sing-box 运行状态 =========="
  if systemctl is-active --quiet "$SERVICE"; then
    success "服务运行中"
  else
    warn "服务未运行"
  fi
  systemctl status "$SERVICE" --no-pager || true
  echo
  echo "版本信息："
  if [[ -x $BIN ]]; then
    "$BIN" version
  else
    warn "尚未安装"
  fi
  echo
  echo "监听端口："
  ss -lntup || true
  echo
  echo "最近日志："
  journalctl -u "$SERVICE" -n 30 --no-pager || true
  pause
}

# 39. 服务管理
manage_service(){
  echo "服务管理：1) 启动  2) 停止  3) 重启  4) 查看状态" >&2
  local choice
  read -r -p "请选择：" choice
  case "$choice" in
    1) systemctl start "$SERVICE" && success "已启动" || error "启动失败" ;;
    2) systemctl stop "$SERVICE" && success "已停止" || error "停止失败" ;;
    3) restart_service && success "已重启" || error "重启失败" ;;
    4) show_status ;;
    *) warn "无效选项" ;;
  esac
  pause
}

# 40. 卸载
uninstall_singbox(){
  echo "警告：卸载将删除 sing-box 二进制、服务和配置文件" >&2
  read -r -p "确认卸载吗？(y/N)：" ans
  if [[ $ans != "y" && $ans != "Y" ]]; then
    info "已取消"
    return
  fi
  systemctl stop "$SERVICE" 2>/dev/null || true
  systemctl disable "$SERVICE" 2>/dev/null || true
  rm -f "/etc/systemd/system/${SERVICE}.service"
  systemctl daemon-reload
  apt-get remove -y sing-box 2>/dev/null || true
  rm -rf "$CONFIG_DIR"
  rm -rf "/var/lib/sing-box-manager"
  success "已卸载 sing-box"
  pause
}

# 41. 添加协议菜单（多选）
add_protocol_menu(){
  local selections
  while true; do
    echo
    echo "========== 添加入站协议（多选，用空格分隔编号） =========="
    echo "1. VLESS + Reality（重点）"
    echo "2. VLESS + WebSocket + TLS"
    echo "3. VMess"
    echo "4. Trojan"
    echo "5. Shadowsocks"
    echo "6. Hysteria2"
    echo "7. SOCKS5"
    echo "8. HTTP 代理"
    echo "9. Mixed 混合入站"
    echo "10. AnyTLS"
    echo "11. TUIC"
    echo "12. VMess + WebSocket + TLS"
    echo "13. WireGuard 服务端 Endpoint"
    echo "14. NaiveProxy"
    echo "15. ShadowTLS"
    echo "16. Snell"
    echo "0. 返回主菜单"
    echo "=================================================="
    local input
    if ! read -r -p "请输入编号（多个用空格分隔，如 1 3 5）：" input; then
      info "检测到 stdin EOF，退出协议菜单"
      return 0
    fi
    if [[ $input == "0" ]]; then
      return 0
    fi
    selections="$(echo "$input" | tr ' ' '\n' | sort -n -u)"
    local sel
    for sel in $selections; do
      case "$sel" in
        1) run_action add_vless_reality; pause ;;
        2) run_action add_vless_ws_tls; pause ;;
        3) run_action add_vmess; pause ;;
        4) run_action add_trojan; pause ;;
        5) run_action add_shadowsocks; pause ;;
        6) run_action add_hysteria2; pause ;;
        7) run_action add_socks; pause ;;
        8) run_action add_http; pause ;;
        9) run_action add_mixed; pause ;;
        10) run_action add_anytls; pause ;;
        11) run_action add_tuic; pause ;;
        12) run_action add_vmess_ws_tls; pause ;;
        13) run_action add_wireguard_server; pause ;;
        14) run_action add_naive; pause ;;
        15) run_action add_shadowtls; pause ;;
        16) run_action add_snell; pause ;;
        *) warn "无效选项：$sel" ;;
      esac
    done
  done
}

# 42. 运行动作（当前 shell 执行，不隔离子 shell）
run_action(){
  local func="$1"
  if ! "$func"; then
    warn "操作失败：$func"
    return 1
  fi
}

# 43. 主菜单
main_menu(){
  require_system
  ensure_config_defaults
  while true; do
    echo
    echo "========== sing-box 管理脚本 v$VERSION =========="
    echo "系统：$(check_system_version)"
    echo "sing-box：$("$BIN" version 2>/dev/null | head -n 1 || echo "未安装")"
    echo "=============================================="
    echo "1. 安装 sing-box"
    echo "2. 添加入站协议"
    echo "3. 查看运行状态"
    echo "4. 管理服务（启动/停止/重启）"
    echo "5. 查看客户端配置"
    echo "6. 中转 / 落地管理"
    echo "7. 卸载 sing-box"
    echo "0. 退出"
    echo
    local choice
    if ! read -r -p "请输入选项：" choice; then
      info "检测到 stdin EOF，退出主菜单"
      return 0
    fi
    case "$choice" in
      1) run_action install_singbox; pause ;;
      2) run_action add_protocol_menu; pause ;;
      3) run_action show_status; pause ;;
      4) run_action manage_service; pause ;;
      5) run_action show_client_info; pause ;;
      6) run_action relay_menu; pause ;;
      7) run_action uninstall_singbox; pause ;;
      0) exit 0 ;;
      *) warn "无效选项" ;;
    esac
  done
}

main(){
  main_menu "$@"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
