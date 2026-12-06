#!/usr/bin/env bash
# sing-box-manager.sh v4.0.0
# Debian / Ubuntu；x86_64 / arm64；sing-box 1.14+
# 15 种代理入站 + WireGuard Endpoint
# 7 种中转出站；中转路由；落地模式
# 备份 / 临时文件 / 原子替换 / sing-box check / 防火墙 / systemd / client-info.txt

set -Euo pipefail
umask 077

VERSION="4.0.0"
MIN_VERSION="1.14.0"

CONFIG_DIR="/etc/sing-box"
CONFIG_FILE="$CONFIG_DIR/config.json"
CLIENT_FILE="$CONFIG_DIR/client-info.txt"
BACKUP_DIR="$CONFIG_DIR/backups"
STATE_DIR="/var/lib/sing-box-manager"
RELAY_STATE_FILE="$STATE_DIR/relay-state.json"
SERVICE_FILE="/etc/systemd/system/sing-box.service"
PUBLIC_IP_CACHE="/run/sing-box-manager-public-ip"

BIN="/usr/bin/sing-box"
SERVICE="sing-box"

WG_IF="sbwg0"
WG_TAG="wireguard-server"
WG_PORT=51820

TMP_DIR=""
PUBLIC_IP=""
INSECURE=false

RED='\033[31m'
GREEN='\033[32m'
YELLOW='\033[33m'
BLUE='\033[34m'
CYAN='\033[36m'
NC='\033[0m'

info(){ echo -e "${BLUE}[信息]${NC} $*"; }
success(){ echo -e "${GREEN}[成功]${NC} $*"; }
warn(){ echo -e "${YELLOW}[警告]${NC} $*" >&2; }
error(){ echo -e "${RED}[错误]${NC} $*" >&2; }

pause(){
  echo
  local _
  read -r -p "按 Enter 键继续..." _ || true
}

die(){ error "$*"; exit 1; }

cleanup(){
  if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
    rm -rf -- "$TMP_DIR"
  fi
}

trap cleanup EXIT

require_root(){
  [[ $EUID -eq 0 ]] || { error "请使用 root 权限运行"; exit 1; }
}

require_system(){
  [[ -f /etc/os-release ]] || die "无法识别系统"
  local ID PRETTY_NAME VERSION VERSION_ID NAME
  source /etc/os-release
  case "${ID:-}" in
    debian|ubuntu)
      info "操作系统：${PRETTY_NAME}"
      ;;
    *)
      die "仅支持 Debian / Ubuntu"
      ;;
  esac

  ARCH="$(dpkg --print-architecture)"
  case "$ARCH" in
    amd64)
      info "系统架构：x86_64"
      ;;
    arm64)
      info "系统架构：ARM64"
      ;;
    *)
      die "不支持的架构：$ARCH"
      ;;
  esac

  command -v systemctl >/dev/null 2>&1 || die "当前系统不支持 systemd"
  command -v python3 >/dev/null 2>&1 || die "需要安装 python3"
}

check_min_version(){
  local output
  output="$("$BIN" version 2>/dev/null | head -n 1)"
  [[ $output =~ ([0-9]+\.[0-9]+\.[0-9]+) ]] || die "无法读取 sing-box 版本"
  local v="${BASH_REMATCH[1]}"

  if ! printf '%s\n%s\n' "$MIN_VERSION" "$v" | sort -V -C; then
    die "需要 sing-box ${MIN_VERSION} 或更高版本"
  fi
}

ensure_tmp_dir(){
  if [[ -z ${TMP_DIR:-} ]]; then
    TMP_DIR="$(mktemp -d /tmp/sing-box-manager.XXXXXX)"
    chmod 700 "$TMP_DIR"
  fi
}

require_installed(){
  [[ -x $BIN ]] || { warn "请先安装 sing-box"; return 1; }
  [[ -f $CONFIG_FILE ]] || { warn "配置文件不存在，请先安装 sing-box"; return 1; }
}

install_deps(){
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y curl wget jq openssl ca-certificates gnupg iproute2 dnsutils coreutils uuid-runtime python3 less util-linux
}

backup_config(){
  local timestamp
  timestamp="$(date +%Y%m%d_%H%M%S_%N)"
  mkdir -p "$BACKUP_DIR" "$STATE_DIR"
  chmod 700 "$BACKUP_DIR" "$STATE_DIR"

  if [[ -f $CONFIG_FILE ]]; then
    cp -a "$CONFIG_FILE" "${BACKUP_DIR}/config_${timestamp}.json"
    success "配置备份完成"
  fi

  if [[ -f $CLIENT_FILE ]]; then
    cp -a "$CLIENT_FILE" "${BACKUP_DIR}/client-info_${timestamp}.txt"
  fi

  if [[ -f $RELAY_STATE_FILE ]]; then
    cp -a "$RELAY_STATE_FILE" "${BACKUP_DIR}/relay-state_${timestamp}.json"
  fi

  local count
  count="$(ls -1t "$BACKUP_DIR"/config_*.json 2>/dev/null | wc -l)"
  if (( count > 10 )); then
    ls -1t "$BACKUP_DIR"/config_*.json 2>/dev/null | tail -n +11 | xargs -r rm -f --
  fi
}

save_client_info(){
  local content="$1"
  mkdir -p "$CONFIG_DIR" "$STATE_DIR"
  touch "$CLIENT_FILE"
  chmod 600 "$CLIENT_FILE"
  {
    echo
    echo "================================================"
    echo "部署时间：$(date '+%F %T')"
    echo "服务器 IP：$(public_ip)"
    echo "================================================"
    echo "$content"
    echo
  } >> "$CLIENT_FILE"
  chmod 600 "$CLIENT_FILE"

  local size lines
  size="$(stat -c %s "$CLIENT_FILE" 2>/dev/null || echo 0)"
  lines="$(wc -l < "$CLIENT_FILE" 2>/dev/null || echo 0)"
  if (( size > 1048576 )); then
    tail -n 5000 "$CLIENT_FILE" > "${CLIENT_FILE}.tmp"
    mv -f "${CLIENT_FILE}.tmp" "$CLIENT_FILE"
    chmod 600 "$CLIENT_FILE"
  fi
}

firewall_open(){
  local port="$1" proto="${2:-tcp}"
  info "尝试放行 ${port}/${proto}"
  if command -v ufw >/dev/null 2>&1 &&
     ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${port}/${proto}" || true
    success "UFW 规则已提交"
    return
  fi

  if command -v firewall-cmd >/dev/null 2>&1 &&
     firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="${port}/${proto}" || true
    firewall-cmd --reload || true
    success "firewalld 规则已提交"
    return
  fi

  warn "未发现 UFW 或 firewalld。请手动配置系统防火墙或云安全组，放行 ${port}/${proto}。"
}

firewall_close(){
  local port="$1" proto="${2:-tcp}"
  if command -v ufw >/dev/null 2>&1 &&
     ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw delete allow "${port}/${proto}" || true
    return
  fi

  if command -v firewall-cmd >/dev/null 2>&1 &&
     firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --remove-port="${port}/${proto}" || true
    firewall-cmd --reload || true
    return
  fi

  if command -v iptables >/dev/null 2>&1; then
    iptables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
    ip6tables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
  fi
}

public_ip(){
  if [[ -n $PUBLIC_IP ]]; then echo "$PUBLIC_IP"; return; fi

  local now cached
  now="$(date +%s)"
  if [[ -f $PUBLIC_IP_CACHE ]]; then
    cached="$(cat "$PUBLIC_IP_CACHE" 2>/dev/null || true)"
    local ts ip
    ts="${cached%% *}"
    ip="${cached#* }"
    if [[ $ts =~ ^[0-9]+$ ]] && (( now - ts < 600 )) && [[ -n $ip ]]; then
      PUBLIC_IP="$ip"
      echo "$PUBLIC_IP"
      return
    fi
  fi

  PUBLIC_IP="$(curl -4 -fsS --max-time 8 https://api.ipify.org || true)"

  if [[ -n $PUBLIC_IP ]] && ! python3 -c "import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])" "$PUBLIC_IP" 2>/dev/null; then
    PUBLIC_IP=""
  fi

  if [[ -z $PUBLIC_IP ]]; then
    PUBLIC_IP="$(curl -6 -fsS --max-time 8 https://api64.ipify.org || true)"
    if [[ -n $PUBLIC_IP ]] && ! python3 -c "import ipaddress,sys; ipaddress.IPv6Address(sys.argv[1])" "$PUBLIC_IP" 2>/dev/null; then
      PUBLIC_IP=""
    fi
  fi

  if [[ -z $PUBLIC_IP ]]; then
    warn "无法自动获取公网 IP"
    read -r -p "请手动输入服务器公网 IP（留空则使用 YOUR_SERVER_IP）：" PUBLIC_IP
    PUBLIC_IP="${PUBLIC_IP:-YOUR_SERVER_IP}"
  fi

  if [[ $PUBLIC_IP == *:* ]]; then
    PUBLIC_IP="[${PUBLIC_IP}]"
  fi

  if [[ -d /run ]]; then
    echo "$(date +%s) ${PUBLIC_IP#[}" > "$PUBLIC_IP_CACHE" 2>/dev/null || true
  fi

  echo "$PUBLIC_IP"
}

uuid_gen(){ "$BIN" generate uuid; }
rand_hex(){ "$BIN" generate rand --hex "$1"; }
rand_base64(){ "$BIN" generate rand --base64 "$1"; }

rand_password(){
  if [[ -x $BIN ]]; then
    rand_hex 24
  else
    openssl rand -hex 12
  fi
}

reality_keys(){
  local output
  output="$("$BIN" generate reality-keypair 2>&1)" || die "Reality 密钥生成失败"
  REALITY_PRIVATE_KEY="$(printf '%s\n' "$output" | sed -nE 's/^[[:space:]]*PrivateKey:[[:space:]]*//p' | head -n 1)"
  REALITY_PUBLIC_KEY="$(printf '%s\n' "$output" | sed -nE 's/^[[:space:]]*PublicKey:[[:space:]]*//p' | head -n 1)"
  [[ -n $REALITY_PRIVATE_KEY && -n $REALITY_PUBLIC_KEY ]] || die "无法解析 Reality 密钥"
}

ask_tls(){
  local expected_domain="$1"
  local cert key cert_pub key_pub expires days_left
  while true; do
    read -r -p "TLS 证书绝对路径：" cert
    if [[ -f $cert && $cert == /* ]] &&
       openssl x509 -in "$cert" -noout -checkend 604800 >/dev/null 2>&1; then
      break
    fi
    if [[ -f $cert ]]; then
      expires="$(openssl x509 -in "$cert" -enddate -noout 2>/dev/null | cut -d= -f2)"
      if [[ -n $expires ]]; then
        warn "证书将于 ${expires} 到期，请先续期"
      fi
    fi
    warn "证书文件无效、已过期或 7 天内到期，请重新输入"
  done

  while true; do
    read -r -p "TLS 私钥绝对路径：" key
    if [[ -f $key && $key == /* ]] &&
       openssl pkey -in "$key" -noout >/dev/null 2>&1; then
      break
    fi
    warn "私钥文件无效，请重新输入"
  done

  if ! openssl x509 -in "$cert" -noout -checkhost "$expected_domain" >/dev/null 2>&1; then
    die "证书域名与 ${expected_domain} 不匹配"
  fi

  cert_pub="$(openssl x509 -in "$cert" -pubkey -noout |
              openssl pkey -pubin -outform DER 2>/dev/null |
              sha256sum | awk '{print $1}')"
  key_pub="$(openssl pkey -in "$key" -pubout -outform DER 2>/dev/null |
             sha256sum | awk '{print $1}')"

  [[ $cert_pub == $key_pub ]] || die "TLS 证书与私钥不匹配"

  TLS_CERT="$cert"; TLS_KEY="$key"
  success "TLS 证书与私钥校验通过"
}

valid_port(){
  [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

ask_port(){
  local prompt="$1" default="$2" value
  while true; do
    read -r -p "${prompt} [默认 ${default}]：" value
    value="${value:-$default}"
    if valid_port "$value"; then
      echo "$((10#$value))"
      return
    fi
    warn "请输入 1–65535 的有效端口" >&2
  done
}

check_port_available(){
  local port="$1" proto="${2:-tcp}"
  if [[ -f $CONFIG_FILE ]] && jq -e --argjson port "$port" '
    any(.inbounds[]?; .listen_port == $port) or
    any(.endpoints[]?; .listen_port == $port)
  ' "$CONFIG_FILE" >/dev/null 2>&1; then
    return 1
  fi
  if [[ $proto == udp ]]; then
    if ss -H -lun | awk '{print $5}' | grep -Eq "(:|\])${port}$"; then return 1; fi
  else
    if ss -H -lnt | awk '{print $4}' | grep -Eq "(:|\])${port}$"; then return 1; fi
  fi
  return 0
}

require_port(){
  check_port_available "$1" "$2" || die "端口 $1 已被占用"
}

valid_domain(){
  local d="$1" label
  [[ ${#d} -le 253 ]] || return 1
  [[ $d =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || return 1
  [[ $d != *..* ]] || return 1
  [[ $d != *--* ]] || return 1
  local IFS='.'
  read -ra labels <<<"$d"
  for label in "${labels[@]}"; do
    [[ $label =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]] || return 1
    [[ $label != -* ]] || return 1
  done
  [[ $d =~ ^[0-9]+$ ]] && return 1
  return 0
}

ask_domain(){
  local prompt="$1" default="$2" value
  while true; do
    read -r -p "${prompt} [默认 ${default}]：" value
    value="${value:-$default}"
    if valid_domain "$value"; then echo "$value"; return; fi
    warn "域名格式无效" >&2
  done
}

valid_user(){ [[ $1 =~ ^[A-Za-z0-9_.@-]{1,64}$ ]]; }

ask_user_required(){
  local prompt="$1" value
  read -r -p "$prompt" value
  valid_user "$value" || die "用户名格式错误"
  echo "$value"
}

public_server_address(){
  local ip
  ip="$(public_ip)"
  if [[ $ip == *:* ]]; then
    echo "[${ip}]"
  else
    echo "$ip"
  fi
}

uri_encode(){
  python3 -c "import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=''))" "$1"
}

uri_host(){
  local host="$1"
  if [[ $host == *:* ]]; then
    echo "[${host}]"
  else
    echo "$host"
  fi
}

ask_relay_name(){
  local value
  read -r -p "中转名称（仅限字母、数字、下划线、连字符）：" value
  [[ $value =~ ^[A-Za-z0-9_-]{1,64}$ ]] || die "中转名称格式错误"
  echo "$value"
}

ask_relay_target(){
  local value
  read -r -p "落地节点地址（域名或 IP；IPv6 可用裸地址）：" value
  if valid_domain "$value"; then echo "$value"; return; fi
  if python3 -c "import ipaddress,sys; ipaddress.ip_address(sys.argv[1])" "$value" 2>/dev/null; then echo "$value"; return; fi
  die "落地节点地址格式错误"
}

ask_mtu(){
  local value
  while true; do
    read -r -p "MTU [默认 1280]：" value
    value="${value:-1280}"
    if [[ $value =~ ^[0-9]+$ ]] && (( 10#$value >= 576 && 10#$value <= 9000 )); then
      echo "$((10#$value))"
      return
    fi
    warn "MTU 必须为 576–9000"
  done
}

valid_cidr(){
  python3 -c "import ipaddress,sys; ipaddress.ip_network(sys.argv[1], strict=False)" "$1" 2>/dev/null
}

ask_cidr_list(){
  local prompt="$1" default="$2" value item
  while true; do
    read -r -p "${prompt} [默认 ${default}]：" value
    value="${value:-$default}"
    for item in $value; do
      valid_cidr "$item" || { warn "CIDR 格式错误"; continue 2; }
    done
    echo "$value"; return
  done
}

valid_wg_key(){
  [[ $1 =~ ^[A-Za-z0-9+/]{43}=$ ]]
}

valid_base64_bytes(){
  local expected="$1" value="$2"
  local actual
  actual="$(python3 -c "import base64,sys; print(len(base64.b64decode(sys.argv[1], validate=True)))" "$value" 2>/dev/null || echo -1)"
  [[ $actual -eq $expected ]]
}

ask_peer_pubkey(){
  local value
  while true; do
    read -r -p "对端公钥（WireGuard 44 字符 base64）：" value
    valid_wg_key "$value" && { echo "$value"; return; }
    warn "公钥格式不正确"
  done
}

ask_endpoint(){
  local value host port
  while true; do
    read -r -p "对端 Endpoint（主机:端口；IPv6 用 [地址]:端口）：" value
    if [[ $value =~ ^\[([0-9A-Fa-f:]+)\]:([0-9]{1,5})$ ]]; then
      host="${BASH_REMATCH[1]}"
      port="${BASH_REMATCH[2]}"
    elif [[ $value =~ ^([A-Za-z0-9.-]+):([0-9]{1,5})$ ]]; then
      host="${BASH_REMATCH[1]}"
      port="${BASH_REMATCH[2]}"
    else
      warn "Endpoint 格式不正确"
      continue
    fi
    valid_port "$port" || { warn "端口无效"; continue; }
    if valid_domain "$host"; then echo "$value"; return; fi
    if python3 -c "import ipaddress,sys; ipaddress.ip_address(sys.argv[1])" "$host" 2>/dev/null; then echo "$value"; return; fi
    warn "Endpoint 主机格式不正确"
  done
}

ask_keepalive(){
  local value
  read -r -p "PersistentKeepalive 秒 [默认 25，0 表示关闭]：" value
  value="${value:-25}"
  [[ $value =~ ^[0-9]+$ ]] || die "Keepalive 必须为数字"
  [[ $value -le 65535 ]] || die "Keepalive 不能超过 65535"
  echo "$((10#$value))"
}

ask_sni(){
  local value
  while true; do
    read -r -p "SNI / TLS 域名：" value
    valid_domain "$value" && { echo "$value"; return; }
    warn "域名格式不正确"
  done
}

ask_flow(){
  local value
  read -r -p "flow [默认 xtls-rprx-vision，留空表示不启用]：" value
  value="${value:-xtls-rprx-vision}"
  [[ $value == xtls-rprx-vision || -z $value ]] || die "仅支持 xtls-rprx-vision"
  echo "$value"
}

ask_short_id(){
  local value
  while true; do
    read -r -p "shortId [默认随机生成]：" value
    if [[ -z $value ]]; then echo "$(rand_hex 8)"; return; fi
    [[ $value =~ ^([0-9a-fA-F]{2}){1,8}$ ]] && { echo "$value"; return; }
    warn "shortId 必须为 2–16 位偶数长度十六进制"
  done
}

ask_ws_path(){
  local value
  read -r -p "WebSocket 路径 [默认 /ws]：" value
  value="${value:-/ws}"
  [[ $value =~ ^/[A-Za-z0-9/_-]+$ ]] || die "WebSocket 路径无效"
  echo "$value"
}

ask_password_required(){
  local value
  read -r -s -p "密码（必填，不能包含反斜杠）：" value
  echo
  [[ -n $value ]] || die "密码不能为空"
  [[ $value != *\\* ]] || die "密码不能包含反斜杠"
  echo "$value"
}

ask_uuid_required(){
  local value
  read -r -p "UUID：" value
  [[ $value =~ ^[0-9a-fA-F-]{36}$ ]] || die "UUID 格式错误"
  echo "$value"
}

ask_uuid_or_gen(){
  local value
  read -r -p "UUID [默认随机生成]：" value
  if [[ -z $value ]]; then
    uuid_gen
  else
    [[ $value =~ ^[0-9a-fA-F-]{36}$ ]] || die "UUID 格式错误"
    echo "$value"
  fi
}

ask_password_or_gen(){
  local value
  read -r -p "密码 [默认随机生成]：" value
  if [[ -z $value ]]; then rand_password; else echo "$value"; fi
}

ask_vmess_security(){
  local value
  read -r -p "VMess 加密方式 [auto/aes-128-gcm/chacha20-poly1305，默认 auto]：" value
  value="${value:-auto}"
  case "$value" in
    auto|aes-128-gcm|chacha20-poly1305) echo "$value" ;;
    *) die "不支持的 VMess 加密方式" ;;
  esac
}

ask_ss_method(){
  local value
  echo "1) 2022-blake3-aes-128-gcm" >&2
  echo "2) 2022-blake3-aes-256-gcm" >&2
  echo "3) aes-128-gcm" >&2
  echo "4) aes-256-gcm" >&2
  echo "5) chacha20-ietf-poly1305" >&2
  read -r -p "请选择 [默认 1]：" value
  value="${value:-1}"
  case "$value" in
    1) echo "2022-blake3-aes-128-gcm" ;;
    2) echo "2022-blake3-aes-256-gcm" ;;
    3) echo "aes-128-gcm" ;;
    4) echo "aes-256-gcm" ;;
    5) echo "chacha20-ietf-poly1305" ;;
    *) die "选项无效" ;;
  esac
}

ask_tuic_cc(){
  local value
  echo "1) bbr（推荐）" >&2
  echo "2) cubic" >&2
  echo "3) new_reno" >&2
  read -r -p "请选择 [默认 1]：" value
  value="${value:-1}"
  case "$value" in
    1) echo "bbr" ;;
    2) echo "cubic" ;;
    3) echo "new_reno" ;;
    *) die "选项无效" ;;
  esac
}

install_singbox(){
  ensure_tmp_dir
  require_system
  install_deps
  mkdir -p "$CONFIG_DIR" "$STATE_DIR"
  chmod 700 "$CONFIG_DIR" "$STATE_DIR"

  if [[ -f $CONFIG_FILE ]]; then
    warn "发现已有配置文件"
    read -r -p "安装前是否备份现有配置？[Y/n]：" answer
    if [[ $answer =~ ^[Nn]$ ]]; then
      info "用户选择不备份，继续安装"
    else
      backup_config
    fi
  fi

  info "配置 sing-box 官方软件源"
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://sing-box.app/gpg.key -o /etc/apt/keyrings/sagernet.asc
  chmod 644 /etc/apt/keyrings/sagernet.asc
  cat > /etc/apt/sources.list.d/sagernet.sources <<'EOF'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF
  apt-get update
  info "安装最新稳定版 sing-box"
  apt-get install -y sing-box
  [[ -x $BIN ]] || die "sing-box 安装失败"
  "$BIN" version
  create_service
  init_config
  check_min_version
  systemctl enable "$SERVICE"
  restart_service
  success "sing-box 安装完成"
}

create_service(){
  cat > "$SERVICE_FILE" <<'EOF'
[Unit]
Description=sing-box Service
Documentation=https://sing-box.sagernet.org/
After=network-online.target
Wants=network-online.target

[Service]
User=root
Type=simple
ExecStart=/usr/bin/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576
NoNewPrivileges=true
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
SystemCallFilter=@system-service
SystemCallErrorNumber=EPERM

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$SERVICE_FILE"
  systemctl daemon-reload
  systemctl enable "$SERVICE"
  success "systemd 服务创建完成"
}

init_config(){
  if [[ ! -f $CONFIG_FILE ]]; then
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
        "address": "local"
      }
    ]
  },
  "inbounds": [],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "endpoints": [],
  "route": {
    "final": "direct",
    "default_domain_resolver": "manager-local-dns",
    "auto_detect_interface": true
  }
}
EOF
  fi
  chmod 600 "$CONFIG_FILE"
}

validate_config(){
  [[ -f $CONFIG_FILE ]] || die "配置文件不存在"
  jq empty "$CONFIG_FILE" || die "JSON 格式错误"
  "$BIN" check -c "$CONFIG_FILE" || die "sing-box 配置检查失败"
  success "配置检查通过"
}

ensure_config_defaults(){
  local tmp
  backup_config
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq '
    .dns.servers = (
      if any(.dns.servers[]?; .tag == "manager-local-dns") then
        .dns.servers
      else
        ((.dns.servers // []) + [{tag:"manager-local-dns",address:"local"}])
      end
    ) |
    .route.default_domain_resolver = "manager-local-dns" |
    .route.auto_detect_interface = true |
    .endpoints = (.endpoints // [])
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp"
    die "配置迁移失败"
  fi
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp"; die "JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp"
    die "迁移后配置检查失败"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  success "配置默认字段已迁移"
}

restart_service(){
  systemctl restart "$SERVICE"
  sleep 2
  if systemctl is-active --quiet "$SERVICE"; then
    success "sing-box 运行正常"
  else
    error "服务启动失败"
    systemctl status "$SERVICE" --no-pager || true
    journalctl -u "$SERVICE" -n 40 --no-pager || true
    return 1
  fi
}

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

# 1. VLESS + Reality
add_vless_reality(){
  local port sni uuid shortid flow tag ip obj link flow_query
  port="$(ask_port "Reality TCP 端口" 443)"; require_port "$port" tcp
  sni="$(ask_domain "Reality SNI" "www.apple.com")"
  shortid="$(ask_short_id)"
  flow="$(ask_flow)"
  uuid="$(uuid_gen)"
  reality_keys
  tag="vless-reality-${port}"
  ip="$(public_ip)"
  if [[ -n $flow ]]; then
    obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg flow "$flow" --arg sni "$sni" --arg private "$REALITY_PRIVATE_KEY" --arg shortid "$shortid" --argjson port "$port" '
      {type:"vless",tag:$tag,listen:"0.0.0.0",listen_port:$port,
       users:[{uuid:$uuid,flow:$flow}],
       tls:{enabled:true,server_name:$sni,
            reality:{enabled:true,
                     handshake:{server:$sni,server_port:443},
                     private_key:$private,short_id:[$shortid]}}}')"
    flow_query="&flow=${flow}"
  else
    obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg sni "$sni" --arg private "$REALITY_PRIVATE_KEY" --arg shortid "$shortid" --argjson port "$port" '
      {type:"vless",tag:$tag,listen:"0.0.0.0",listen_port:$port,
       users:[{uuid:$uuid}],
       tls:{enabled:true,server_name:$sni,
            reality:{enabled:true,
                     handshake:{server:$sni,server_port:443},
                     private_key:$private,short_id:[$shortid]}}}')"
    flow_query=""
  fi
  link="vless://${uuid}@${ip}:${port}?encryption=none${flow_query}&security=reality&sni=${sni}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${shortid}&type=tcp#VLESS-Reality"
  add_inbound "$obj" "$tag" "$port" tcp "协议：VLESS + Reality
地址：${ip}
端口：${port}
UUID：${uuid}
Flow：${flow:-未启用}
SNI：${sni}
PublicKey：${REALITY_PUBLIC_KEY}
ShortID：${shortid}
PrivateKey：保存在服务器配置文件
连接链接：
${link}"
  echo "VLESS 链接：$link"
  success "Reality 部署完成"
}

# 2. VLESS + WS + TLS
add_vless_ws_tls(){
  local port domain path uuid tag ip obj link
  port="$(ask_port "VLESS WS TLS TCP 端口" 8443)"; require_port "$port" tcp
  domain="$(ask_domain "TLS 域名" "example.com")"
  path="$(ask_ws_path)"
  ask_tls "$domain"
  uuid="$(uuid_gen)"
  tag="vless-ws-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg path "$path" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --arg domain "$domain" --argjson port "$port" '
    {type:"vless",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{uuid:$uuid}],
     transport:{type:"ws",path:$path},
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  link="vless://${uuid}@${domain}:${port}?encryption=none&security=tls&sni=${domain}&type=ws&host=${domain}&path=${path//\//%2F}#VLESS-WS-TLS"
  add_inbound "$obj" "$tag" "$port" tcp "协议：VLESS + WS + TLS
域名：${domain}
端口：${port}
UUID：${uuid}
WS Path：${path}
连接链接：
${link}"
  echo "$link"
  success "VLESS WS TLS 部署完成"
}

# 3. VMess TCP
add_vmess(){
  local port uuid sec tag ip obj j link
  port="$(ask_port "VMess TCP 端口" 10086)"; require_port "$port" tcp
  uuid="$(uuid_gen)"
  sec="$(ask_vmess_security)"
  tag="vmess-tcp-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg sec "$sec" --argjson port "$port" '
    {type:"vmess",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{uuid:$uuid,alterId:0}]}')"
  j="$(jq -n --arg address "$ip" --arg uuid "$uuid" --arg sec "$sec" --argjson port "$port" '
    {v:"2",ps:"VMess-TCP",add:$address,port:($port|tostring),id:$uuid,aid:"0",
     scy:$sec,net:"tcp",type:"none",host:"",path:"",tls:""}')"
  link="vmess://$(printf '%s' "$j" | base64 -w 0)"
  add_inbound "$obj" "$tag" "$port" tcp "协议：VMess TCP
地址：${ip}
端口：${port}
UUID：${uuid}
Alter ID：0
加密：${sec}
连接链接：
${link}
注意：此模式未启用 TLS。"
  echo "$link"
  success "VMess TCP 部署完成"
}

# 4. Trojan + TLS
add_trojan(){
  local port domain password tag obj link
  port="$(ask_port "Trojan TCP 端口" 8444)"; require_port "$port" tcp
  domain="$(ask_domain "Trojan 域名" "example.com")"
  ask_tls "$domain"
  password="$(rand_password)"
  tag="trojan-${port}"
  obj="$(jq -n --arg tag "$tag" --arg password "$password" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --arg domain "$domain" --argjson port "$port" '
    {type:"trojan",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{password:$password}],
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  link="trojan://$(uri_encode "$password")@${domain}:${port}?security=tls&sni=${domain}#Trojan"
  add_inbound "$obj" "$tag" "$port" tcp "协议：Trojan + TLS
域名：${domain}
端口：${port}
密码：${password}
连接链接：
${link}"
  echo "$link"
  success "Trojan 部署完成"
}

# 5. Shadowsocks（已按 SIP022 更正版替换）
add_shadowsocks(){
  local port method password tag ip ip_uri obj link
  port="$(ask_port "Shadowsocks TCP/UDP 端口" 8388)"
  method="$(ask_ss_method)"
  if [[ $method == 2022-* ]]; then
    password="$(rand_hex 32)"
  else
    password="$(rand_password)"
  fi
  tag="ss-${port}"
  ip="$(public_ip)"
  ip_uri="$(uri_host "$ip")"
  obj="$(jq -n --arg tag "$tag" --arg method "$method" --arg password "$password" --argjson port "$port" '
    {type:"shadowsocks",tag:$tag,listen:"0.0.0.0",listen_port:$port,network:"tcp,udp",
     method:$method,password:$password}')"
  if [[ $method == 2022-* ]]; then
    link="ss://$(uri_encode "$method"):$(uri_encode "$password")@${ip_uri}:${port}#Shadowsocks"
  else
    link="ss://$(printf '%s' "${method}:${password}" | base64 -w 0 | tr -d '=' | tr '/+' '_-')@${ip_uri}:${port}#Shadowsocks"
  fi
  add_inbound "$obj" "$tag" "$port" "tcp,udp" "协议：Shadowsocks
地址：${ip}
端口：${port}
加密方式：${method}
密码：${password}
连接链接：
${link}"
  echo "$link"
  success "Shadowsocks 部署完成（TCP + UDP）"
}

# 6. Hysteria2
add_hysteria2(){
  local port domain password tag obj link
  port="$(ask_port "Hysteria2 UDP 端口" 8445)"; require_port "$port" udp
  domain="$(ask_domain "Hysteria2 域名" "example.com")"
  ask_tls "$domain"
  password="$(rand_password)"
  tag="hysteria2-${port}"
  obj="$(jq -n --arg tag "$tag" --arg password "$password" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --arg domain "$domain" --argjson port "$port" '
    {type:"hysteria2",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{password:$password}],
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  link="hysteria2://$(uri_encode "$password")@${domain}:${port}/?sni=${domain}#Hysteria2"
  add_inbound "$obj" "$tag" "$port" udp "协议：Hysteria2
域名：${domain}
UDP 端口：${port}
密码：${password}
连接链接：
${link}"
  echo "$link"
  success "Hysteria2 部署完成"
}

# 7. SOCKS5 入站（强制认证）
add_socks(){
  local port username password tag obj ip
  port="$(ask_port "SOCKS5 TCP 端口" 1080)"; require_port "$port" tcp
  username="$(ask_user_required "用户名：")"
  password="$(rand_password)"
  tag="socks-${port}"
  obj="$(jq -n --arg tag "$tag" --arg username "$username" --arg password "$password" --argjson port "$port" '
    {type:"socks",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{username:$username,password:$password}]}')"
  ip="$(public_ip)"
  add_inbound "$obj" "$tag" "$port" tcp "协议：SOCKS5
地址：${ip}
端口：${port}
用户名：${username}
密码：${password}"
  echo "SOCKS5 ${ip}:${port} 用户名=${username} 密码=${password}"
}

# 8. HTTP 代理（强制认证）
add_http(){
  local port username password tag obj ip
  port="$(ask_port "HTTP TCP 端口" 8080)"; require_port "$port" tcp
  username="$(ask_user_required "用户名：")"
  password="$(rand_password)"
  tag="http-${port}"
  obj="$(jq -n --arg tag "$tag" --arg username "$username" --arg password "$password" --argjson port "$port" '
    {type:"http",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{username:$username,password:$password}]}')"
  ip="$(public_ip)"
  add_inbound "$obj" "$tag" "$port" tcp "协议：HTTP 代理
地址：${ip}
端口：${port}
用户名：${username}
密码：${password}"
  echo "HTTP 代理 ${ip}:${port} 用户名=${username} 密码=${password}"
}

# 9. Mixed 入站（强制认证）
add_mixed(){
  local port username password tag obj ip
  port="$(ask_port "Mixed TCP 端口" 2080)"; require_port "$port" tcp
  username="$(ask_user_required "用户名：")"
  password="$(rand_password)"
  tag="mixed-${port}"
  obj="$(jq -n --arg tag "$tag" --arg username "$username" --arg password "$password" --argjson port "$port" '
    {type:"mixed",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{username:$username,password:$password}]}')"
  ip="$(public_ip)"
  add_inbound "$obj" "$tag" "$port" tcp "协议：Mixed
地址：${ip}
端口：${port}
支持：SOCKS4 / SOCKS4a / SOCKS5 / HTTP
用户名：${username}
密码：${password}"
  echo "Mixed ${ip}:${port} 用户名=${username} 密码=${password}"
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
服务器：${domain}
IP：${ip}
端口：${port}
用户名：user
密码：${password}
TLS Server Name：${domain}
证书：${TLS_CERT}
连接链接：
${link}

客户端参数：
type: anytls
server: ${domain}
server_port: ${port}
password: ${password}
tls.server_name: ${domain}"
  echo "AnyTLS ${domain}:${port} 密码=${password} 链接：$link"
}

# 11. TUIC 入站
add_tuic(){
  local port domain cc uuid password tag obj ip link
  port="$(ask_port "TUIC UDP 端口" 8446)"; require_port "$port" udp
  domain="$(ask_domain "TUIC TLS 域名" "example.com")"
  ask_tls "$domain"
  cc="$(ask_tuic_cc)"
  uuid="$(uuid_gen)"
  password="$(rand_password)"
  tag="tuic-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg password "$password" --arg cc "$cc" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --arg domain "$domain" --argjson port "$port" '
    {type:"tuic",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{uuid:$uuid,password:$password}],
     congestion_control:$cc,
     zero_rtt_handshake:false,
     tls:{enabled:true,server_name:$domain,alpn:["h3"],certificate_path:$cert,key_path:$key}}')"
  link="tuic://${uuid}:$(uri_encode "$password")@${domain}:${port}?congestion_control=${cc}&udp_relay_mode=native&alpn=h3&sni=${domain}#TUIC"
  add_inbound "$obj" "$tag" "$port" udp "协议：TUIC
服务器：${domain}
IP：${ip}
UDP 端口：${port}
UUID：${uuid}
密码：${password}
拥塞控制：${cc}
UDP Relay Mode：native
TLS SNI：${domain}
ALPN：h3
0-RTT：关闭
连接链接：
${link}

客户端参数：
type: tuic
server: ${domain}
server_port: ${port}
uuid: ${uuid}
password: ${password}
congestion_control: ${cc}
udp_relay_mode: native
tls.server_name: ${domain}
tls.alpn: h3
zero_rtt_handshake: false"
  echo "TUIC ${domain}:${port} UUID=${uuid} 密码=${password} 拥塞控制=${cc}"
}

# 12. VMess + WS + TLS 入站
add_vmess_ws_tls(){
  local port domain path uuid sec tag obj ip j link
  port="$(ask_port "VMess WS TLS TCP 端口" 8447)"; require_port "$port" tcp
  domain="$(ask_domain "VMess TLS 域名" "example.com")"
  path="$(ask_ws_path)"
  ask_tls "$domain"
  uuid="$(uuid_gen)"
  sec="$(ask_vmess_security)"
  tag="vmess-ws-${port}"
  ip="$(public_ip)"
  obj="$(jq -n --arg tag "$tag" --arg uuid "$uuid" --arg path "$path" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" --arg domain "$domain" --argjson port "$port" '
    {type:"vmess",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{uuid:$uuid,alterId:0}],
     transport:{type:"ws",path:$path},
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  j="$(jq -n --arg address "$domain" --arg uuid "$uuid" --arg path "$path" --arg sec "$sec" --argjson port "$port" '
    {v:"2",ps:"VMess-WS-TLS",add:$address,port:($port|tostring),id:$uuid,aid:"0",
     scy:$sec,net:"ws",type:"none",host:$address,path:$path,tls:"tls",sni:$address,alpn:""}')"
  link="vmess://$(printf '%s' "$j" | base64 -w 0)"
  add_inbound "$obj" "$tag" "$port" tcp "协议：VMess + WebSocket + TLS
域名：${domain}
端口：${port}
UUID：${uuid}
Alter ID：0
WS Path：${path}
TLS SNI：${domain}
连接链接：
${link}"
  echo "$link"
  success "VMess WS TLS 部署完成"
}

# 13. WireGuard Endpoint（服务端）
wg_keys(){
  local output
  output="$("$BIN" generate wg-keypair 2>&1)" || die "WireGuard 密钥生成失败"
  WG_PRIVATE_KEY="$(printf '%s\n' "$output" | sed -nE 's/^[[:space:]]*PrivateKey:[[:space:]]*//p' | head -n 1)"
  WG_PUBLIC_KEY="$(printf '%s\n' "$output" | sed -nE 's/^[[:space:]]*PublicKey:[[:space:]]*//p' | head -n 1)"
  [[ -n $WG_PRIVATE_KEY && -n $WG_PUBLIC_KEY ]] || die "无法解析 WireGuard 密钥"
  valid_wg_key "$WG_PRIVATE_KEY" || die "WireGuard 私钥格式错误"
  valid_wg_key "$WG_PUBLIC_KEY" || die "WireGuard 公钥格式错误"
}

add_wireguard(){
  local port mtu address server_key client_pub peer_ip allowed peer_endpoint keepalive
  local obj tag ip peers_json peer_obj server_config peer_config count i
  port="$(ask_port "WireGuard UDP 端口" 51820)"; require_port "$port" udp
  mtu="$(ask_mtu)"
  address="$(ask_cidr_list "服务端地址段（空格分隔，如 10.0.0.1/24）" "10.0.0.1/24")"
  wg_keys
  if ip link show "$WG_IF" >/dev/null 2>&1; then
    die "系统接口 ${WG_IF} 已存在，请先删除该接口或更换接口名"
  fi
  tag="$WG_TAG"
  ip="$(public_ip)"
  peers_json="[]"
  count=0
  echo "添加 WireGuard 对端（peer），至少添加 1 个。"
  while true; do
    echo "--- 对端 $((count + 1)) ---"
    client_pub="$(ask_peer_pubkey)"
    peer_ip="$(ask_cidr_list "对端 AllowedIPs（空格分隔，如 10.0.0.2/32）" "10.0.0.2/32")"
    peer_endpoint="$(ask_endpoint)"
    keepalive="$(ask_keepalive)"
    peer_obj="$(jq -n --arg public_key "$client_pub" --arg endpoint "$peer_endpoint" --argjson keepalive "$keepalive" --arg address "$peer_ip" '
      {public_key:$public_key,
       address:($address | split(" ") | map(select(. != ""))),
       allowed_ips:($address | split(" ") | map(select(. != ""))),
       endpoint:$endpoint,
       persistent_keepalive_interval:$keepalive}')"
    peers_json="$(jq --argjson peer "$peer_obj" '. + [$peer]' <<<"$peers_json")"
    count=$((count + 1))
    read -r -p "是否继续添加对端？[y/N]：" answer
    [[ $answer =~ ^[Yy]$ ]] || break
  done
  obj="$(jq -n --arg tag "$tag" --arg iface "$WG_IF" --arg private "$WG_PRIVATE_KEY" --arg address "$address" --argjson port "$port" --argjson mtu "$mtu" --argjson peers "$peers_json" '
    {type:"wireguard",tag:$tag,system:true,name:$iface,
     address:($address | split(" ") | map(select(. != ""))),
     private_key:$private,listen_port:$port,mtu:$mtu,peers:$peers}')"
  server_config="[Interface]
PrivateKey = ${WG_PRIVATE_KEY}
Address = ${address}
ListenPort = ${port}
MTU = ${mtu}

[Peer]
PublicKey = ${client_pub}
AllowedIPs = ${peer_ip}
Endpoint = ${peer_endpoint}
PersistentKeepalive = ${keepalive}"
  peer_config="[Interface]
PrivateKey = <客户端私钥>
Address = ${peer_ip}
DNS = 1.1.1.1
MTU = ${mtu}

[Peer]
PublicKey = ${WG_PUBLIC_KEY}
Endpoint = ${ip}:${port}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = ${keepalive}"
  add_endpoint "$obj" "$tag" "$port" "协议：WireGuard Endpoint
接口：${WG_IF}
服务端地址：${address}
UDP 端口：${port}
MTU：${mtu}
服务端公钥：${WG_PUBLIC_KEY}
服务端私钥：保存在服务器配置文件（不在客户端信息中展示）
对端数量：${count}

服务端配置：
${server_config}

客户端 peer 配置模板：
${peer_config}

注意：客户端私钥需在客户端生成，不能使用服务端私钥代替。"
  echo "WireGuard Endpoint 部署完成，接口：${WG_IF}，端口：${port}"
}

# 14. NaiveProxy 入站
add_naive(){
  local port domain username password network tag obj ip
  port="$(ask_port "NaiveProxy 端口" 443)"
  read -r -p "传输网络 tcp/udp [默认 tcp]：" network; network="${network:-tcp}"
  [[ $network == tcp || $network == udp ]] || die "网络类型只能是 tcp 或 udp"
  require_port "$port" "$network"
  domain="$(ask_domain "Naive 域名" example.com)"; ask_tls "$domain"
  username="$(ask_user_required "用户名：")"
  password="$(rand_password)"; tag="naive-${port}-${network}"
  obj="$(jq -n --arg tag "$tag" --arg username "$username" --arg password "$password" \
    --arg network "$network" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" \
    --arg domain "$domain" --argjson port "$port" '
    {type:"naive",tag:$tag,listen:"0.0.0.0",listen_port:$port,network:$network,
     users:[{username:$username,password:$password}],
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  ip="$(public_ip)"
  add_inbound "$obj" "$tag" "$port" "$network" "协议：NaiveProxy
域名：${domain}
端口：${port}/${network}
用户名：${username}
密码：${password}
TLS SNI：${domain}
客户端 URL：https://$(uri_encode "$username"):$(uri_encode "$password")@${domain}:${port}"
  echo "NaiveProxy ${domain}:${port}/${network} 用户名=${username} 密码=${password}"
}

# 15. ShadowTLS 入站
add_shadowtls(){
  local port domain version password tag obj ip
  port="$(ask_port "ShadowTLS TCP 端口" 8448)"; require_port "$port" tcp
  domain="$(ask_domain "Handshake 目标域名" www.apple.com)"
  echo "1. v1（无密码）"; echo "2. v2（password）"; echo "3. v3（users）"
  read -r -p "版本 [默认 3]：" version; version="${version:-3}"
  case "$version" in
    1) obj="$(jq -n --arg domain "$domain" --argjson port "$port" '
      {type:"shadowtls",tag:("shadowtls-"+($port|tostring)),listen:"0.0.0.0",
       listen_port:$port,version:1,handshake:{server:$domain,server_port:443}}')"; password="（v1 无密码）";;
    2) password="$(rand_password)"; obj="$(jq -n --arg domain "$domain" --arg password "$password" --argjson port "$port" '
      {type:"shadowtls",tag:("shadowtls-"+($port|tostring)),listen:"0.0.0.0",
       listen_port:$port,version:2,password:$password,
       handshake:{server:$domain,server_port:443}}')";;
    3) password="$(rand_password)"; obj="$(jq -n --arg domain "$domain" --arg password "$password" --argjson port "$port" '
      {type:"shadowtls",tag:("shadowtls-"+($port|tostring)),listen:"0.0.0.0",
       listen_port:$port,version:3,users:[{name:"user",password:$password}],
       handshake:{server:$domain,server_port:443},strict_mode:false}')";;
    *) die "ShadowTLS 版本无效";;
  esac
  tag="shadowtls-${port}"; ip="$(public_ip)"
  add_inbound "$obj" "$tag" "$port" tcp "协议：ShadowTLS v${version}
服务器：${ip}
端口：${port}
Handshake：${domain}:443
密码：${password}
说明：ShadowTLS 通常需与实际代理协议配合，单独信息不足以构成通用代理客户端配置。"
  echo "ShadowTLS v${version} ${ip}:${port} Handshake=${domain}:443 密码=${password}"
}

# 16. Snell 入站
add_snell(){
  local port version psk mode tag obj ip
  port="$(ask_port "Snell TCP 端口" 6160)"; require_port "$port" tcp
  echo "1. v5（支持 none/http 混淆）"; echo "2. v6（流量整形）"
  read -r -p "版本 [默认 1]：" version; version="${version:-1}"
  psk="$(rand_password)"
  case "$version" in
    1)
      read -r -p "obfs_mode none/http [默认 none]：" mode; mode="${mode:-none}"
      [[ $mode == none || $mode == http ]] || die "obfs_mode 无效"
      obj="$(jq -n --arg psk "$psk" --arg mode "$mode" --argjson port "$port" '
        {type:"snell",tag:("snell-"+($port|tostring)),listen:"0.0.0.0",
         listen_port:$port,version:5,psk:$psk,obfs_mode:$mode}')";;
    2)
      [[ ${#psk} -ge 12 && ${#psk} -le 255 ]] || die "PSK 长度必须为 12-255 字节"
      echo "1. default"; echo "2. unshaped"; echo "3. unsafe-raw"
      read -r -p "mode [默认 1]：" mode; mode="${mode:-1}"
      case "$mode" in 1) mode=default;; 2) mode=unshaped;; 3) mode=unsafe-raw;; *) die "mode 无效";; esac
      obj="$(jq -n --arg psk "$psk" --arg mode "$mode" --argjson port "$port" '
        {type:"snell",tag:("snell-"+($port|tostring)),listen:"0.0.0.0",
         listen_port:$port,version:6,psk:$psk,mode:$mode}')";;
    *) die "Snell 版本无效";;
  esac
  tag="snell-${port}"; ip="$(public_ip)"
  add_inbound "$obj" "$tag" "$port" tcp "协议：Snell v${version}
服务器：${ip}
端口：${port}
PSK：${psk}
模式：${mode}
客户端版本需与服务端兼容。"
  echo "Snell v${version} ${ip}:${port} PSK=${psk} mode=${mode}"
}

# 17. 中转出站：交互式输入
ask_host(){
  local value raw
  while true; do
    read -r -p "服务器地址/落地节点地址（域名或 IP；IPv6 可用裸地址）: " value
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
    read -r -p "$prompt" value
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

ask_insecure(){
  local answer
  read -r -p "是否跳过上游证书验证？强烈建议 N [y/N]：" answer
  [[ $answer =~ ^[Yy]$ ]] && INSECURE=true || INSECURE=false
}

# 18. 中转出站：VLESS
add_relay_vless(){
  local host port uuid mode sni flow tag obj name public_key shortid path host_header
  name="$(ask_relay_name)"
  host="$(ask_host)"
  port="$(ask_port_no_default "VLESS 端口：")"
  uuid="$(ask_uuid_required)"
  echo "模式：1) Reality 2) WS+TLS 3) TCP"
  read -r -p "请选择 [默认 1]：" mode
  mode="${mode:-1}"
  case "$mode" in
    1)
      sni="$(ask_sni)"
      flow="$(ask_flow)"
      read -r -p "Reality 公钥（43 字符 base64url）：" public_key
      [[ $public_key =~ ^[A-Za-z0-9_-]{43}$ ]] || die "Reality 公钥格式错误"
      read -r -p "short_id（2–16 位偶数长度十六进制）：" shortid
      [[ $shortid =~ ^([0-9a-fA-F]{2}){1,8}$ ]] || die "short_id 格式错误"
      if [[ -n $flow ]]; then
        obj="$(jq -n --arg tag "$name" --arg host "$host" --arg uuid "$uuid" --arg sni "$sni" --arg flow "$flow" --arg public_key "$public_key" --arg shortid "$shortid" --argjson port "$port" '
          {type:"vless",tag:$tag,server:$host,server_port:$port,uuid:$uuid,flow:$flow,
           tls:{enabled:true,server_name:$sni,
                reality:{enabled:true,public_key:$public_key,short_id:[$shortid]},
                utls:{enabled:true,fingerprint:"chrome"}}}')"
      else
        obj="$(jq -n --arg tag "$name" --arg host "$host" --arg uuid "$uuid" --arg sni "$sni" --arg public_key "$public_key" --arg shortid "$shortid" --argjson port "$port" '
          {type:"vless",tag:$tag,server:$host,server_port:$port,uuid:$uuid,
           tls:{enabled:true,server_name:$sni,
                reality:{enabled:true,public_key:$public_key,short_id:[$shortid]},
                utls:{enabled:true,fingerprint:"chrome"}}}')"
      fi
      ;;
    2)
      sni="$(ask_sni)"
      path="$(ask_ws_path)"
      read -r -p "Host（留空则使用 SNI）：" host_header
      host_header="${host_header:-$sni}"
      obj="$(jq -n --arg tag "$name" --arg host "$host" --arg uuid "$uuid" --arg sni "$sni" --arg path "$path" --arg host_header "$host_header" --argjson port "$port" '
        {type:"vless",tag:$tag,server:$host,server_port:$port,uuid:$uuid,
         transport:{type:"ws",path:$path,headers:{Host:$host_header}},
         tls:{enabled:true,server_name:$sni}}')"
      ;;
    3)
      obj="$(jq -n --arg tag "$name" --arg host "$host" --arg uuid "$uuid" --argjson port "$port" '
        {type:"vless",tag:$tag,server:$host,server_port:$port,uuid:$uuid}')"
      ;;
    *) die "模式无效" ;;
  esac
  relay_add_outbound "$obj" "$name" "VLESS" "$host" "$port"
}

# 19. 中转出站：VMess
add_relay_vmess(){
  local host port uuid sec tag obj name
  name="$(ask_relay_name)"
  host="$(ask_host)"
  port="$(ask_port_no_default "VMess 端口：")"
  uuid="$(ask_uuid_required)"
  sec="$(ask_vmess_security)"
  obj="$(jq -n --arg tag "$name" --arg host "$host" --arg uuid "$uuid" --arg sec "$sec" --argjson port "$port" '
    {type:"vmess",tag:$tag,server:$host,server_port:$port,uuid:$uuid,
     security:$sec,alter_id:0}')"
  relay_add_outbound "$obj" "$name" "VMess" "$host" "$port"
}

# 20. 中转出站：Trojan
add_relay_trojan(){
  local host port password sni tag obj name
  name="$(ask_relay_name)"
  host="$(ask_host)"
  port="$(ask_port_no_default "Trojan 端口：")"
  password="$(ask_password_required)"
  sni="$(ask_tls_sni "$host")"
  ask_insecure
  obj="$(jq -n --arg tag "$name" --arg host "$host" --arg password "$password" --arg sni "$sni" --argjson port "$port" --argjson insecure "$INSECURE" '
    {type:"trojan",tag:$tag,server:$host,server_port:$port,password:$password,
     tls:{enabled:true,server_name:$sni,insecure:$insecure}}')"
  relay_add_outbound "$obj" "$name" "Trojan" "$host" "$port"
}

# 21. 中转出站：Shadowsocks
add_relay_ss(){
  local host port method password tag obj name
  name="$(ask_relay_name)"
  host="$(ask_host)"
  port="$(ask_port_no_default "Shadowsocks 端口：")"
  method="$(ask_ss_method)"
  password="$(ask_password_required)"
  if [[ $method == 2022-* ]]; then
    local expected
    case "$method" in
      2022-blake3-aes-128-gcm) expected=16 ;;
      2022-blake3-aes-256-gcm) expected=32 ;;
    esac
    valid_base64_bytes "$expected" "$password" || die "2022 密钥 base64 解码后必须为 ${expected} 字节"
  fi
  obj="$(jq -n --arg tag "$name" --arg host "$host" --arg method "$method" --arg password "$password" --argjson port "$port" '
    {type:"shadowsocks",tag:$tag,server:$host,server_port:$port,
     method:$method,password:$password}')"
  relay_add_outbound "$obj" "$name" "Shadowsocks" "$host" "$port"
}

# 22. 中转出站：Hysteria2
add_relay_hysteria2(){
  local host port password sni tag obj name
  name="$(ask_relay_name)"
  host="$(ask_host)"
  port="$(ask_port_no_default "Hysteria2 端口：")"
  password="$(ask_password_required)"
  sni="$(ask_tls_sni "$host")"
  ask_insecure
  obj="$(jq -n --arg tag "$name" --arg host "$host" --arg password "$password" --arg sni "$sni" --argjson port "$port" --argjson insecure "$INSECURE" '
    {type:"hysteria2",tag:$tag,server:$host,server_port:$port,password:$password,
     tls:{enabled:true,server_name:$sni,insecure:$insecure}}')"
  relay_add_outbound "$obj" "$name" "Hysteria2" "$host" "$port"
}

# 23. 中转出站：SOCKS5
add_relay_socks(){
  local host port username password tag obj name
  name="$(ask_relay_name)"
  host="$(ask_host)"
  port="$(ask_port_no_default "SOCKS5 端口：")"
  read -r -p "用户名（留空则无认证）：" username
  if [[ -n $username ]]; then
    password="$(ask_password_required)"
    obj="$(jq -n --arg tag "$name" --arg host "$host" --arg username "$username" --arg password "$password" --argjson port "$port" '
      {type:"socks",tag:$tag,server:$host,server_port:$port,
       username:$username,password:$password}')"
  else
    obj="$(jq -n --arg tag "$name" --arg host "$host" --argjson port "$port" '
      {type:"socks",tag:$tag,server:$host,server_port:$port}')"
  fi
  relay_add_outbound "$obj" "$name" "SOCKS5" "$host" "$port"
}

# 24. 中转出站：WireGuard Endpoint
add_relay_wireguard(){
  local name tag obj server_key peer_key address mtu endpoint keepalive
  name="$(ask_relay_name)"
  tag="relay-wg-${name}"
  server_key="$(ask_peer_pubkey)"
  read -r -p "本地私钥（留空自动生成）：" peer_key
  if [[ -z $peer_key ]]; then
    peer_key="$("$BIN" generate wg-keypair 2>&1 | sed -nE 's/^[[:space:]]*PrivateKey:[[:space:]]*//p' | head -n 1)"
    [[ -n $peer_key ]] || die "WireGuard 私钥生成失败"
  fi
  address="$(ask_cidr_list "本地地址段" "10.0.0.2/32")"
  mtu="$(ask_mtu)"
  endpoint="$(ask_endpoint)"
  keepalive="$(ask_keepalive)"
  obj="$(jq -n --arg tag "$tag" --arg server_key "$server_key" --arg peer_key "$peer_key" --arg address "$address" --arg endpoint "$endpoint" --argjson mtu "$mtu" --argjson keepalive "$keepalive" '
    {type:"wireguard",tag:$tag,system:false,
     address:($address | split(" ") | map(select(. != ""))),
     private_key:$peer_key,mtu:$mtu,
     peers:[{public_key:$server_key,
             allowed_ips:["0.0.0.0/0","::/0"],
             endpoint:$endpoint,
             persistent_keepalive_interval:$keepalive}]}')"
  relay_add_endpoint "$obj" "$tag" "WireGuard" "$endpoint"
}

# 25. 中转出站：写入配置
relay_add_outbound(){
  local obj="$1" name="$2" proto="$3" host="$4" port="$5"
  local tmp
  backup_config
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --argjson new "$obj" --arg tag "$name" '
    .outbounds = (.outbounds // []) |
    if any(.outbounds[]?; .tag == $tag) then
      error("出站 tag 已存在")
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
  save_client_info "中转出站：${name}
协议：${proto}
落地节点：${host}:${port}
添加时间：$(date '+%F %T')"
  echo "已添加中转出站：${name}（${proto} ${host}:${port}）"
  success "中转出站已写入配置"
}

relay_add_endpoint(){
  local obj="$1" tag="$2" proto="$3" endpoint="$4"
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
  save_client_info "中转出站：${tag}
协议：${proto}
落地节点：${endpoint}
添加时间：$(date '+%F %T')"
  echo "已添加 WireGuard 中转 Endpoint：${tag}"
  success "中转 Endpoint 已写入配置"
}

# 26. 中转管理菜单
relay_menu(){
  require_installed || return
  while true; do
    echo
    echo "========== 中转 / 落地管理 =========="
    echo "1. 添加中转出站"
    echo "2. 查看中转列表"
    echo "3. 删除中转出站"
    echo "4. 路由切换（全部中转 / 指定入站中转 / 切回直连）"
    echo "5. 落地节点模式"
    echo "0. 返回主菜单"
    echo
    local choice
    read -r -p "请选择：" choice
    case "$choice" in
      1)
        echo
        echo "中转协议："
        echo "1. VLESS"
        echo "2. VMess"
        echo "3. Trojan"
        echo "4. Shadowsocks"
        echo "5. Hysteria2"
        echo "6. SOCKS5"
        echo "7. WireGuard"
        read -r -p "请选择：" proto
        case "$proto" in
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
        ;;
      2)
        relay_list
        pause
        ;;
      3)
        relay_delete
        pause
        ;;
      4)
        relay_set_policy
        pause
        ;;
      5)
        relay_landing
        pause
        ;;
      0)
        return
        ;;
      *)
        warn "无效选项"
        sleep 1
        ;;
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
  jq -r '.outbounds[]? | select(.tag != "direct") | "\(.tag) \(.type) \(.server // ""):\(.server_port // "")"' "$CONFIG_FILE" || true
  echo
  echo "WireGuard 中转 Endpoint："
  jq -r '.endpoints[]? | select(.tag | startswith("relay-wg-")) | "\(.tag) \(.type)"' "$CONFIG_FILE" || true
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
  local name target mode current_target current_mode
  relay_list
  read -r -p "请输入要删除的中转出站名称（tag）：" name
  [[ -n $name ]] || { warn "名称不能为空"; return; }
  if [[ $name == direct ]]; then
    die "不能删除 direct 出站"
  fi
  read -r -p "确认删除 ${name}？[y/N]：" answer
  [[ $answer =~ ^[Yy]$ ]] || { info "已取消删除"; return; }
  if [[ -f $RELAY_STATE_FILE ]]; then
    current_target="$(jq -r '.outbound // ""' "$RELAY_STATE_FILE")"
    current_mode="$(jq -r '.mode // ""' "$RELAY_STATE_FILE")"
    if [[ $current_target == "$name" ]]; then
      target="$current_target"
      mode="$current_mode"
    fi
  fi
  backup_config
  local tmp
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --arg tag "$name" '
    .outbounds = [.outbounds[]? | select(.tag != $tag)] |
    .endpoints = [.endpoints[]? | select(.tag != $tag)]
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp"
    die "生成配置失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp"
    die "sing-box 校验失败，原配置未修改"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  if [[ -n ${target:-} ]]; then
    relay_commit_policy "direct" "" "[]"
    echo "已删除中转出站 ${name}，路由已恢复直连。"
  else
    echo "已删除中转出站 ${name}。"
  fi
  restart_service
  success "中转出站已删除"
}

# 29. 路由策略提交
relay_commit_policy(){
  local mode="$1" outbound="$2" selected="$3"
  local tmp
  backup_config
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --arg mode "$mode" --arg outbound "$outbound" --argjson selected "$selected" '
    .route.rules = (
      if $mode == "all" then
        [{inbound:($selected | map(.) | if length == 0 then [] else . end),
          action:"route",outbound:$outbound}]
      elif $mode == "selective" then
        [{inbound:$selected,action:"route",outbound:$outbound}]
      else
        []
      end
    ) |
    .route.final = "direct"
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp"
    die "生成路由失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp"
    die "sing-box 校验失败，原配置未修改"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  echo "{\"active\":true,\"mode\":\"$mode\",\"outbound\":\"$outbound\",\"selected_inbounds\":$selected}" > "$RELAY_STATE_FILE"
  chmod 600 "$RELAY_STATE_FILE"
  save_client_info "中转路由策略：
模式：${mode}
目标出站：${outbound}
选中入站：${selected}
更新时间：$(date '+%F %T')"
  restart_service
  success "路由策略已更新"
}

# 30. 路由切换
relay_set_policy(){
  local mode outbound selected tags tag
  echo
  echo "路由模式："
  echo "1. 全部入站走中转"
  echo "2. 指定入站走中转（其余直连）"
  echo "3. 切回直连"
  read -r -p "请选择：" mode
  case "$mode" in
    1)
      read -r -p "请输入中转出站名称（tag）：" outbound
      [[ -n $outbound ]] || die "出站名称不能为空"
      relay_commit_policy "all" "$outbound" "[]"
      ;;
    2)
      read -r -p "请输入中转出站名称（tag）：" outbound
      [[ -n $outbound ]] || die "出站名称不能为空"
      echo "当前入站 tag 列表："
      jq -r '.inbounds[]?.tag' "$CONFIG_FILE" || true
      read -r -p "请输入要走中转的入站 tag（空格分隔）：" tags
      selected="$(printf '%s' "$tags" | jq -R 'split(" ") | map(select(. != ""))')"
      relay_commit_policy "selective" "$outbound" "$selected"
      ;;
    3)
      relay_commit_policy "direct" "" "[]"
      echo "已切回直连。"
      ;;
    *)
      die "选项无效"
      ;;
  esac
}

# 31. 新增入站自动跟随当前中转策略
relay_on_new_inbound(){
  local new_tag="$1"
  [[ -f $RELAY_STATE_FILE ]] || return 0
  [[ $(jq -r '.active // false' "$RELAY_STATE_FILE") == true ]] || return 0
  local mode outbound selected
  mode="$(jq -r '.mode' "$RELAY_STATE_FILE")"
  outbound="$(jq -r '.outbound' "$RELAY_STATE_FILE")"
  selected="$(jq -c '.selected_inbounds // []' "$RELAY_STATE_FILE")"
  if [[ $mode == selective ]]; then
    read -r -p "当前为选择性中转模式，是否让新入站 ${new_tag} 也走中转？[y/N]：" answer
    if [[ $answer =~ ^[Yy]$ ]]; then
      selected="$(jq --arg tag "$new_tag" '. + [$tag]' <<<"$selected")"
    fi
  fi
  relay_commit_policy "$mode" "$outbound" "$selected"
}

# 32. 删除入站时同步清理选择列表
relay_on_deleted_inbound(){
  local deleted_tag="$1"
  [[ -f $RELAY_STATE_FILE ]] || return 0
  local mode outbound selected new_selected
  mode="$(jq -r '.mode // "direct"' "$RELAY_STATE_FILE")"
  outbound="$(jq -r '.outbound // ""' "$RELAY_STATE_FILE")"
  selected="$(jq -c '.selected_inbounds // []' "$RELAY_STATE_FILE")"
  new_selected="$(jq --arg tag "$deleted_tag" 'map(select(. != $tag))' <<<"$selected")"
  if [[ $new_selected != "$selected" ]]; then
    if [[ $mode == selective ]] && [[ $new_selected == "[]" ]]; then
      relay_commit_policy "direct" "" "[]"
    else
      relay_commit_policy "$mode" "$outbound" "$new_selected"
    fi
  fi
}

# 33. 落地节点模式
relay_landing(){
  require_installed || return
  echo
  echo "========== 落地节点模式 =========="
  read -r -p "确认将本机切换为落地节点模式（全部直连）？[y/N]：" answer
  [[ $answer =~ ^[Yy]$ ]] || { info "已取消"; return; }
  relay_commit_policy "direct" "" "[]"
  echo "本机已切换为落地节点模式（全部直连）。"
  echo
  echo "出口 IP 检测："
  local egress
  egress="$(curl -4 -fsS --max-time 8 https://api.ipify.org || true)"
  if [[ -n $egress ]]; then
    echo "出口 IPv4：${egress}"
  else
    warn "无法检测出口 IPv4"
  fi
  egress="$(curl -6 -fsS --max-time 8 https://api64.ipify.org || true)"
  if [[ -n $egress ]]; then
    echo "出口 IPv6：${egress}"
  fi
  echo
  echo "本机已部署的入站（中转节点需要填写的参数）："
  jq -r '.inbounds[]? | "\(.type) \(.tag) 端口 \(.listen_port)"' "$CONFIG_FILE" || true
  echo
  echo "提示：中转节点添加中转出站时，请按上面列出的协议、端口、UUID/密码/密钥填写。"
  echo "客户端信息请在主菜单查看（需二次确认）。"
  pause
}

# 34. 运行状态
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
}

# 35. 服务管理
manage_service(){
  echo
  echo "========== 服务管理 =========="
  echo "1. 启动"
  echo "2. 停止"
  echo "3. 重启"
  echo "4. 设置开机自启动"
  echo "5. 取消开机自启动"
  echo "0. 返回"
  local choice
  read -r -p "请选择：" choice
  case "$choice" in
    1)
      systemctl start "$SERVICE"
      success "启动命令已执行"
      ;;
    2)
      systemctl stop "$SERVICE"
      success "服务已停止"
      ;;
    3)
      systemctl restart "$SERVICE"
      success "重启命令已执行"
      ;;
    4)
      systemctl enable "$SERVICE"
      success "开机自启动已启用"
      ;;
    5)
      systemctl disable "$SERVICE"
      success "开机自启动已取消"
      ;;
    0)
      return
      ;;
    *)
      warn "无效选项"
      ;;
  esac
}

# 36. 客户端配置（二次确认）
show_client_info(){
  echo
  echo "========== 客户端配置 =========="
  read -r -p "客户端配置包含敏感信息，确认查看？[y/N]：" answer
  [[ $answer =~ ^[Yy]$ ]] || { info "已取消查看"; return; }
  if [[ -f $CLIENT_FILE ]]; then
    less "$CLIENT_FILE"
  else
    warn "尚无客户端配置"
  fi
  echo
  echo "主配置：${CONFIG_FILE}"
  echo "客户端配置：${CLIENT_FILE}"
  echo "备份目录：${BACKUP_DIR}"
  pause
}

# 37. 配置文件检查菜单
check_config_menu(){
  require_installed || return
  validate_config
  pause
}

# 38. 卸载
uninstall_singbox(){
  echo
  warn "即将卸载 sing-box"
  echo "配置文件、客户端信息、备份目录默认保留。"
  read -r -p "确认卸载？请输入 YES：" answer
  [[ $answer == "YES" ]] || {
    info "已取消卸载"
    return
  }
  backup_config
  systemctl disable --now "$SERVICE" 2>/dev/null || true
  rm -f "$SERVICE_FILE"
  systemctl daemon-reload
  if dpkg-query -W sing-box >/dev/null 2>&1; then
    apt-get remove -y sing-box
  fi
  rm -f /etc/apt/sources.list.d/sagernet.sources
  rm -f /etc/apt/keyrings/sagernet.asc
  success "sing-box 已卸载"
  echo "保留配置：${CONFIG_FILE}"
  echo "客户端信息：${CLIENT_FILE}"
  echo "备份目录：${BACKUP_DIR}"
  warn "防火墙规则不会自动删除"
}

# 39. 删除入站
delete_inbound(){
  require_installed || return
  echo
  echo "========== 删除入站 =========="
  echo "当前入站："
  jq -r '.inbounds[]? | "\(.type) \(.tag) 端口 \(.listen_port)"' "$CONFIG_FILE" || true
  echo
  echo "WireGuard Endpoint："
  jq -r '.endpoints[]? | select(.tag == "wireguard-server") | "\(.type) \(.tag) 端口 \(.listen_port)"' "$CONFIG_FILE" || true
  read -r -p "请输入要删除的入站 tag：" tag
  [[ -n $tag ]] || { warn "tag 不能为空"; return; }
  read -r -p "确认删除 ${tag}？[y/N]：" answer
  [[ $answer =~ ^[Yy]$ ]] || { info "已取消删除"; return; }
  backup_config
  local tmp
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --arg tag "$tag" '
    .inbounds = [.inbounds[]? | select(.tag != $tag)] |
    .endpoints = [.endpoints[]? | select(.tag != $tag)]
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp"
    die "生成配置失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp"
    die "sing-box 校验失败，原配置未修改"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  relay_on_deleted_inbound "$tag"
  restart_service
  success "入站 ${tag} 已删除"
}

# 40. 操作隔离
run_action(){
  local fn="$1"
  shift
  ( "$fn" "$@" )
}

# 41. 添加入站协议菜单（16 项）
add_protocol_menu(){
  require_installed || return
  echo
  echo "=========================================="
  echo "             添加入站协议"
  echo "=========================================="
  echo " 1. VLESS + Reality"
  echo " 2. VLESS + WebSocket + TLS"
  echo " 3. VMess TCP"
  echo " 4. Trojan + TLS"
  echo " 5. Shadowsocks"
  echo " 6. Hysteria2"
  echo " 7. SOCKS5"
  echo " 8. HTTP 代理"
  echo " 9. Mixed（SOCKS5 + HTTP）"
  echo "10. AnyTLS"
  echo "11. TUIC"
  echo "12. VMess + WebSocket + TLS"
  echo "13. WireGuard Endpoint"
  echo "14. NaiveProxy"
  echo "15. ShadowTLS"
  echo "16. Snell"
  echo
  echo "可以同时选择多个协议"
  echo "例如：1 7 8 10 11"
  echo "输入 0 返回"
  echo

  local selections item
  local -A seen=()

  read -r -p "请输入协议编号：" selections

  [[ "$selections" == "0" ]] && return

  for item in $selections; do
    [[ "$item" =~ ^([1-9]|1[0-6])$ ]] ||
      die "无效协议编号：${item}"

    seen["$item"]=1
  done

  for item in $(seq 1 16); do
    [[ -n "${seen[$item]:-}" ]] || continue

    case "$item" in
      1)  run_action add_vless_reality ;;
      2)  run_action add_vless_ws_tls ;;
      3)  run_action add_vmess ;;
      4)  run_action add_trojan ;;
      5)  run_action add_shadowsocks ;;
      6)  run_action add_hysteria2 ;;
      7)  run_action add_socks ;;
      8)  run_action add_http ;;
      9)  run_action add_mixed ;;
      10) run_action add_anytls ;;
      11) run_action add_tuic ;;
      12) run_action add_vmess_ws_tls ;;
      13) run_action add_wireguard ;;
      14) run_action add_naive ;;
      15) run_action add_shadowtls ;;
      16) run_action add_snell ;;
    esac
  done

  success "所选协议部署流程结束"
}

# 42. 主菜单
main_menu(){
  require_root
  require_system
  while true; do
    clear || true

    echo -e "${CYAN}"
    echo "=================================================="
    echo "       sing-box 多协议交互式管理工具 v${VERSION}"
    echo "=================================================="
    echo -e "${NC}"

    echo "系统：${PRETTY_NAME}"
    echo "架构：${ARCH}"

    if [[ -x $BIN ]]; then
      echo "版本：$("$BIN" version 2>/dev/null | head -n 1)"
    else
      echo "版本：尚未安装"
    fi

    echo
    echo "1. 安装 / 更新 sing-box"
    echo "2. 添加入站协议（16 种协议，可多选）"
    echo "3. 查看运行状态"
    echo "4. 服务管理（启动 / 停止 / 重启）"
    echo "5. 查看客户端配置"
    echo "6. 卸载 sing-box"
    echo "7. 检查配置文件"
    echo "8. 中转 / 落地管理"
    echo "9. 删除入站"
    echo "0. 退出"
    echo

    local choice

    read -r -p "请输入选项：" choice

    case "$choice" in
      1)
        run_action install_singbox; pause
        ;;
      2)
        run_action add_protocol_menu; pause
        ;;
      3)
        run_action show_status; pause
        ;;
      4)
        run_action manage_service; pause
        ;;
      5)
        run_action show_client_info
        ;;
      6)
        run_action uninstall_singbox; pause
        ;;
      7)
        run_action check_config_menu
        ;;
      8)
        run_action relay_menu
        ;;
      9)
        run_action delete_inbound; pause
        ;;
      0)
        exit 0
        ;;
      *)
        warn "无效选项"
        sleep 1
        ;;
    esac
  done
}

# 43. 程序入口
main(){
  main_menu "$@"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
