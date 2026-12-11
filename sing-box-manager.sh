#!/usr/bin/env bash
# sing-box-manager.sh v7.1.0
# Debian / Ubuntu；x86_64 / arm64；sing-box 1.14+
# 15 种代理入站 + WireGuard Endpoint
# 7 种中转出站；中转路由；落地模式
# 备份 / 临时文件 / 原子替换 / sing-box check / 防火墙 / systemd / client-info.txt

set -Euo pipefail
umask 077

VERSION="7.1.0"
MIN_VERSION="1.14.0"

CONFIG_DIR="/etc/sing-box"
CONFIG_FILE="$CONFIG_DIR/config.json"
CLIENT_FILE="$CONFIG_DIR/client-info.txt"
BACKUP_DIR="$CONFIG_DIR/backups"
STATE_DIR="/var/lib/sing-box-manager"
RELAY_STATE_FILE="$STATE_DIR/relay-state.json"
SERVICE_FILE="/etc/systemd/system/sing-box.service"
PUBLIC_IP_CACHE="$STATE_DIR/public_ip.cache"
FIREWALL_STATE_FILE="$STATE_DIR/firewall-rules.tsv"

BIN="/usr/bin/sing-box"
SERVICE="sing-box"

WG_IF="sbwg0"
WG_TAG="wireguard-server"
WG_PORT=51820

TMP_DIR=""
PUBLIC_IP=""
INSECURE=false
TLS_CERT=""
TLS_KEY=""
TLS_COMMITTED=false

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
  if [[ ${TLS_COMMITTED:-false} != true ]]; then
    [[ -z ${TLS_CERT:-} ]] || rm -f -- "$TLS_CERT"
    [[ -z ${TLS_KEY:-} ]] || rm -f -- "$TLS_KEY"
  fi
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
  local VERSION
  # 仅 VERSION 使用局部变量；ID/PRETTY_NAME 供主菜单全局显示。
  source /etc/os-release
  case "${ID:-}" in
    debian|ubuntu)
      PRETTY_NAME="${PRETTY_NAME:-${NAME:-Linux} ${VERSION_ID:-}}"
      info "操作系统：${PRETTY_NAME}"
      ;;
    *)
      die "仅支持 Debian / Ubuntu"
      ;;
  esac

  ARCH="$(dpkg --print-architecture)"
  case "$ARCH" in
    amd64) info "系统架构：x86_64" ;;
    arm64) info "系统架构：ARM64" ;;
    *) die "不支持的架构：$ARCH" ;;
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
  local content="$1" size server_ip
  mkdir -p "$CONFIG_DIR" "$STATE_DIR" || return 1
  server_ip="$(public_ip)" || return 1
  touch "$CLIENT_FILE" || return 1
  chmod 600 "$CLIENT_FILE" || return 1
  {
    echo
    echo "================================================"
    echo "部署时间：$(date '+%F %T')"
    echo "服务器 IP：${server_ip}"
    echo "================================================"
    echo "$content"
    echo
  } >> "$CLIENT_FILE" || return 1
  chmod 600 "$CLIENT_FILE" || return 1
  size="$(stat -c %s "$CLIENT_FILE" 2>/dev/null || echo 0)"
  if (( size > 1048576 )); then
    tail -n 5000 "$CLIENT_FILE" > "${CLIENT_FILE}.tmp" || return 1
    mv -f "${CLIENT_FILE}.tmp" "$CLIENT_FILE" || return 1
    chmod 600 "$CLIENT_FILE" || return 1
  fi
}

firewall_open(){
  local port="$1" proto="${2:-tcp}" item status=0
  if [[ $proto == *,* ]]; then
    local -a protocols=(); IFS=',' read -r -a protocols <<< "$proto"
    for item in "${protocols[@]}"; do
      [[ $item == tcp || $item == udp ]] || continue
      firewall_open "$port" "$item" || status=1
    done
    return "$status"
  fi
  [[ $proto == tcp || $proto == udp ]] || { warn "不支持的防火墙协议：$proto"; return 1; }
  mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    if ufw status 2>/dev/null | grep -Fq "${port}/${proto}"; then
      printf '%s\t%s\tkeep_ufw\n' "$port" "$proto" >> "$FIREWALL_STATE_FILE"
    else
      if ! ufw allow "${port}/${proto}"; then warn "UFW 放行失败：${port}/${proto}"; return 1; fi
      printf '%s\t%s\tufw\n' "$port" "$proto" >> "$FIREWALL_STATE_FILE"
    fi
    return 0
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    if firewall-cmd --query-port="${port}/${proto}" >/dev/null 2>&1; then
      printf '%s\t%s\tkeep_firewalld\n' "$port" "$proto" >> "$FIREWALL_STATE_FILE"
    else
      if ! firewall-cmd --permanent --add-port="${port}/${proto}" || ! firewall-cmd --reload; then
        warn "firewalld 放行失败：${port}/${proto}"; return 1
      fi
      printf '%s\t%s\tfirewalld\n' "$port" "$proto" >> "$FIREWALL_STATE_FILE"
    fi
    return 0
  fi
  if command -v iptables >/dev/null 2>&1; then
    if iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; then
      printf '%s\t%s\tkeep_ipv4\n' "$port" "$proto" >> "$FIREWALL_STATE_FILE"
    else
      if ! iptables -I INPUT -p "$proto" --dport "$port" -j ACCEPT; then warn "iptables 放行失败：${port}/${proto}"; return 1; fi
      printf '%s\t%s\tipv4\n' "$port" "$proto" >> "$FIREWALL_STATE_FILE"
    fi
    if command -v ip6tables >/dev/null 2>&1; then
      if ip6tables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; then
        printf '%s\t%s\tkeep_ipv6\n' "$port" "$proto" >> "$FIREWALL_STATE_FILE"
      elif ip6tables -I INPUT -p "$proto" --dport "$port" -j ACCEPT; then
        printf '%s\t%s\tipv6\n' "$port" "$proto" >> "$FIREWALL_STATE_FILE"
      else
        warn "ip6tables 放行失败：${port}/${proto}"
      fi
    fi
    if command -v netfilter-persistent >/dev/null 2>&1; then
      netfilter-persistent save || warn "netfilter-persistent 保存失败"
    else
      install -d -m 0755 /etc/iptables
      command -v iptables-save >/dev/null 2>&1 && iptables-save > /etc/iptables/rules.v4 || true
      command -v ip6tables-save >/dev/null 2>&1 && ip6tables-save > /etc/iptables/rules.v6 || true
      warn "iptables 规则已写入持久化文件；请确认 iptables-persistent 已启用"
    fi
    return 0
  fi
  if command -v nft >/dev/null 2>&1 && nft list chain inet filter input >/dev/null 2>&1; then
    if nft -a list chain inet filter input 2>/dev/null | grep -Fq "$proto dport $port accept"; then
      printf '%s\t%s\tkeep_nft\n' "$port" "$proto" >> "$FIREWALL_STATE_FILE"
    else
      if ! nft add rule inet filter input "$proto" dport "$port" accept; then warn "nftables 放行失败：${port}/${proto}"; return 1; fi
      printf '%s\t%s\tnft\n' "$port" "$proto" >> "$FIREWALL_STATE_FILE"
    fi
    return 0
  fi
  warn "未发现可用的活动防火墙管理器或可写规则链。请手动放行 ${port}/${proto}（含云安全组）。"
  return 0
}

firewall_close(){
  local port="$1" proto="${2:-tcp}" item row_port row_proto backend
  if [[ $proto == *,* ]]; then
    local -a protocols=(); IFS=',' read -r -a protocols <<< "$proto"
    for item in "${protocols[@]}"; do [[ $item == tcp || $item == udp ]] && firewall_close "$port" "$item"; done
    return 0
  fi
  [[ -f $FIREWALL_STATE_FILE ]] || return 0
  while IFS=$'\t' read -r row_port row_proto backend; do
    [[ $row_port == "$port" && $row_proto == "$proto" ]] || continue
    case "$backend" in
      keep_ufw|keep_firewalld|keep_ipv4|keep_ipv6|keep_nft) : ;;
      ufw) ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true ;;
      firewalld) firewall-cmd --permanent --remove-port="${port}/${proto}" >/dev/null 2>&1 || true; firewall-cmd --reload >/dev/null 2>&1 || true ;;
      ipv4) iptables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true ;;
      ipv6) ip6tables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true ;;
      nft)
        if command -v nft >/dev/null 2>&1 && nft list chain inet filter input >/dev/null 2>&1; then
          local handle
          handle="$(nft -a list chain inet filter input 2>/dev/null | awk -v p="$port" -v pr="$proto" '$0 ~ pr" dport "p" accept" && /# handle/ {print $NF; exit}')"
          [[ -z $handle ]] || nft delete rule inet filter input handle "$handle" 2>/dev/null || true
        fi
        ;;
    esac
    awk -F '\t' -v p="$port" -v pr="$proto" -v b="$backend" '!($1==p && $2==pr && $3==b)' "$FIREWALL_STATE_FILE" > "${FIREWALL_STATE_FILE}.tmp" &&
      mv -f "${FIREWALL_STATE_FILE}.tmp" "$FIREWALL_STATE_FILE"
  done < <(awk -F '\t' -v p="$port" -v pr="$proto" '$1==p && $2==pr' "$FIREWALL_STATE_FILE" 2>/dev/null)
  if command -v netfilter-persistent >/dev/null 2>&1; then
    netfilter-persistent save >/dev/null 2>&1 || true
  else
    command -v iptables-save >/dev/null 2>&1 && iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
    command -v ip6tables-save >/dev/null 2>&1 && ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true
  fi
}

public_ip(){
  if [[ -n ${PUBLIC_IP:-} ]]; then printf '%s\n' "$PUBLIC_IP"; return 0; fi
  local now cached ts ip
  now="$(date +%s)"
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
  if [[ -f $PUBLIC_IP_CACHE ]]; then
    cached="$(cat "$PUBLIC_IP_CACHE" 2>/dev/null || true)"
    ts="${cached%% *}"
    ip="${cached#* }"
    if [[ $ts =~ ^[0-9]+$ && -n $ip ]] && (( now >= ts && now - ts < 600 )); then
      PUBLIC_IP="$ip"
      printf '%s\n' "$PUBLIC_IP"
      return 0
    fi
  fi

  ip="$(curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  if [[ -n $ip ]] && ! python3 -c "import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])" "$ip" 2>/dev/null; then ip=""; fi
  if [[ -z $ip ]]; then
    ip="$(curl -6 -fsS --max-time 8 https://api64.ipify.org 2>/dev/null || true)"
    if [[ -n $ip ]] && ! python3 -c "import ipaddress,sys; ipaddress.IPv6Address(sys.argv[1])" "$ip" 2>/dev/null; then ip=""; fi
  fi
  if [[ -z $ip ]]; then
    warn "无法自动获取公网 IP"
    read -r -p "请手动输入服务器公网 IP（留空则使用 YOUR_SERVER_IP）: " ip || die "读取公网 IP 失败（stdin 已结束）"
    ip="${ip:-YOUR_SERVER_IP}"
    if [[ $ip != YOUR_SERVER_IP ]]; then
      python3 -c "import ipaddress,sys; ipaddress.ip_address(sys.argv[1])" "$ip" >/dev/null 2>&1 || die "输入的公网 IP 格式无效"
    fi
  fi
  PUBLIC_IP="$ip"
  printf '%s %s\n' "$(date +%s)" "$PUBLIC_IP" > "${PUBLIC_IP_CACHE}.tmp"
  chmod 600 "${PUBLIC_IP_CACHE}.tmp"
  mv -f "${PUBLIC_IP_CACHE}.tmp" "$PUBLIC_IP_CACHE"
  printf '%s\n' "$PUBLIC_IP"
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
  TLS_COMMITTED=false
  local expected_domain="$1"
  local cert key cert_pub key_pub expires cert_dir cert_dest key_dest stamp nonce
  while true; do
    read -r -p "TLS 证书绝对路径：" cert || die "读取证书路径失败（stdin 已结束）"
    if [[ -f $cert && $cert == /* ]] &&
       openssl x509 -in "$cert" -noout -checkend 604800 >/dev/null 2>&1; then
      break
    fi
    if [[ -f $cert ]]; then
      expires="$(openssl x509 -in "$cert" -enddate -noout 2>/dev/null | cut -d= -f2)"
      [[ -z $expires ]] || warn "证书将于 ${expires} 到期，请先续期"
    fi
    warn "证书文件无效、已过期或 7 天内到期，请重新输入"
  done

  while true; do
    read -r -p "TLS 私钥绝对路径：" key || die "读取私钥路径失败（stdin 已结束）"
    if [[ -f $key && $key == /* ]] &&
       openssl pkey -in "$key" -noout >/dev/null 2>&1; then
      break
    fi
    warn "私钥文件无效，请重新输入"
  done

  openssl x509 -in "$cert" -noout -checkhost "$expected_domain" >/dev/null 2>&1 ||
    die "证书域名与 ${expected_domain} 不匹配"
  cert_pub="$(openssl x509 -in "$cert" -pubkey -noout |
              openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
  key_pub="$(openssl pkey -in "$key" -pubout -outform DER 2>/dev/null |
             sha256sum | awk '{print $1}')"
  [[ -n $cert_pub && $cert_pub == "$key_pub" ]] || die "TLS 证书与私钥不匹配"

  # 不使用 cp -a，防止继承上传用户的属主/权限；随机后缀避免同秒同域名覆盖。
  cert_dir="${CONFIG_DIR}/certs"
  install -d -o root -g root -m 0750 "$cert_dir"
  stamp="$(date +%Y%m%d%H%M%S%N)"
  nonce="$(openssl rand -hex 6)" || die "生成证书文件随机后缀失败"
  cert_dest="${cert_dir}/${stamp}_${nonce}.crt"
  key_dest="${cert_dir}/${stamp}_${nonce}.key"
  install -o root -g root -m 0644 "$cert" "$cert_dest" || die "复制 TLS 证书失败"
  install -o root -g root -m 0600 "$key" "$key_dest" || { rm -f "$cert_dest"; die "复制 TLS 私钥失败"; }
  TLS_CERT="$cert_dest"
  TLS_KEY="$key_dest"
  success "TLS 证书与私钥校验通过，已以 root:root 权限复制到 ${cert_dir}"
}

valid_port(){
  [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

ask_port(){
  local prompt="$1" default="$2" value
  while true; do
    read -r -p "${prompt} [默认 ${default}]：" value || die "读取输入失败（stdin 已结束）"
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
    read -r -p "${prompt} [默认 ${default}]：" value || die "读取输入失败（stdin 已结束）"
    value="${value:-$default}"
    if valid_domain "$value"; then echo "$value"; return; fi
    warn "域名格式无效" >&2
  done
}

valid_user(){ [[ $1 =~ ^[A-Za-z0-9_.@-]{1,64}$ ]]; }

ask_user_required(){
  local prompt="$1" value
  read -r -p "$prompt" value || die "读取用户名失败（stdin 已结束）"
  valid_user "$value" || die "用户名格式错误"
  echo "$value"
}

public_server_address(){
  local ip
  ip="$(public_ip)" || die "获取公网 IP 失败"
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
  read -r -p "中转名称（仅限字母、数字、下划线、连字符）：" value || die "读取中转名称失败（stdin 已结束）"
  if [[ ! $value =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then
    warn "中转名称格式错误；请使用 1–64 位字母、数字、下划线或连字符"
    return 1
  fi
  echo "$value"
}

ask_relay_target(){
  local value
  read -r -p "落地节点地址（域名或 IP；IPv6 可用裸地址）：" value || die "读取落地节点地址失败（stdin 已结束）"
  if valid_domain "$value"; then echo "$value"; return; fi
  if python3 -c "import ipaddress,sys; ipaddress.ip_address(sys.argv[1])" "$value" 2>/dev/null; then echo "$value"; return; fi
  die "落地节点地址格式错误"
}

ask_mtu(){
  local value
  while true; do
    read -r -p "MTU [默认 1280]：" value || die "读取 MTU 失败（stdin 已结束）"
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
    read -r -p "${prompt} [默认 ${default}]：" value || die "读取输入失败（stdin 已结束）"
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
    read -r -p "对端公钥（WireGuard 44 字符 base64）：" value || die "读取 WireGuard 对端公钥失败（stdin 已结束）"
    valid_wg_key "$value" && { echo "$value"; return; }
    warn "公钥格式不正确"
  done
}

ask_endpoint(){
  local value host port
  while true; do
    read -r -p "对端 Endpoint（主机:端口；IPv6 用 [地址]:端口）：" value || die "读取 Endpoint 失败（stdin 已结束）"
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
  read -r -p "PersistentKeepalive 秒 [默认 25，0 表示关闭]：" value || die "读取 Keepalive 失败（stdin 已结束）"
  value="${value:-25}"
  [[ $value =~ ^[0-9]+$ ]] || die "Keepalive 必须为数字"
  [[ $value -le 65535 ]] || die "Keepalive 不能超过 65535"
  echo "$((10#$value))"
}

ask_sni(){
  local value
  while true; do
    read -r -p "SNI / TLS 域名：" value || die "读取 SNI 失败（stdin 已结束）"
    valid_domain "$value" && { echo "$value"; return; }
    warn "域名格式不正确"
  done
}

ask_flow(){
  local value
  read -r -p "flow [默认 xtls-rprx-vision，留空表示不启用]：" value || die "读取 flow 失败（stdin 已结束）"
  value="${value:-xtls-rprx-vision}"
  [[ $value == xtls-rprx-vision || -z $value ]] || die "仅支持 xtls-rprx-vision"
  echo "$value"
}

ask_short_id(){
  local value
  while true; do
    read -r -p "shortId [默认随机生成]：" value || die "读取 shortId 失败（stdin 已结束）"
    if [[ -z $value ]]; then echo "$(rand_hex 8)"; return; fi
    [[ $value =~ ^([0-9a-fA-F]{2}){1,8}$ ]] && { echo "$value"; return; }
    warn "shortId 必须为 2–16 位偶数长度十六进制"
  done
}

ask_ws_path(){
  local value
  read -r -p "WebSocket 路径 [默认 /ws]：" value || die "读取 WebSocket 路径失败（stdin 已结束）"
  value="${value:-/ws}"
  [[ $value =~ ^/[A-Za-z0-9/_-]+$ ]] || die "WebSocket 路径无效"
  echo "$value"
}

ask_password_required(){
  local value
  if ! IFS= read -r -s -p "密码（必填，不能包含反斜杠）：" value; then
    echo >&2
    die "读取密码失败（stdin 已结束）"
  fi
  echo >&2
  [[ -n $value ]] || die "密码不能为空"
  [[ $value != *\\* ]] || die "密码不能包含反斜杠"
  printf '%s\n' "$value"
}

ask_uuid_required(){
  local value
  read -r -p "UUID：" value || die "读取 UUID 失败（stdin 已结束）"
  [[ $value =~ ^[0-9a-fA-F-]{36}$ ]] || die "UUID 格式错误"
  echo "$value"
}

ask_uuid_or_gen(){
  local value
  read -r -p "UUID [默认随机生成]：" value || die "读取 UUID 失败（stdin 已结束）"
  if [[ -z $value ]]; then
    uuid_gen
  else
    [[ $value =~ ^[0-9a-fA-F-]{36}$ ]] || die "UUID 格式错误"
    echo "$value"
  fi
}

ask_password_or_gen(){
  local value
  read -r -p "密码 [默认随机生成]：" value || die "读取密码失败（stdin 已结束）"
  if [[ -z $value ]]; then rand_password; else echo "$value"; fi
}

ask_vmess_security(){
  local value
  read -r -p "VMess 加密方式 [auto/aes-128-gcm/chacha20-poly1305，默认 auto]：" value || die "读取 VMess 加密方式失败（stdin 已结束）"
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
  read -r -p "请选择 [默认 1]：" value || die "读取选项失败（stdin 已结束）"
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
  read -r -p "请选择 [默认 1]：" value || die "读取选项失败（stdin 已结束）"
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
  install_deps || die "依赖安装失败"
  mkdir -p "$CONFIG_DIR" "$STATE_DIR"
  chmod 700 "$CONFIG_DIR" "$STATE_DIR"

  if [[ -f $CONFIG_FILE ]]; then
    warn "发现已有配置文件；安装初始化会用 v6 模板替换当前配置"
    backup_config
  fi

  info "配置 sing-box 官方 Sagernet APT 软件源"
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://sing-box.app/gpg.key -o /etc/apt/keyrings/sagernet.asc ||
    die "下载 Sagernet APT 签名密钥失败"
  chmod 0644 /etc/apt/keyrings/sagernet.asc
  cat > /etc/apt/sources.list.d/sagernet.sources <<'EOF'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF
  chmod 0644 /etc/apt/sources.list.d/sagernet.sources
  apt-get update || die "更新 APT 软件源失败（Sagernet 源不可用或签名校验失败）"
  info "从 Sagernet 官方 APT 源安装 sing-box"
  apt-get install -y sing-box || die "apt 安装 sing-box 失败"

  [[ -x $BIN ]] || die "安装包未在预期路径 ${BIN} 安装可执行文件"
  command -v "$BIN" >/dev/null 2>&1 || die "无法执行 ${BIN}"
  "$BIN" version || die "sing-box 二进制无法运行"
  check_min_version
  create_service
  init_config
  systemctl enable "$SERVICE" || die "启用 sing-box systemd 服务失败"
  systemctl reset-failed "$SERVICE" >/dev/null 2>&1 || true
  restart_service || die "sing-box 安装后未能稳定运行；安装不视为成功"
  [[ $(systemctl show -p ActiveState --value "$SERVICE" 2>/dev/null) == active ]] ||
    die "sing-box 安装后 systemd ActiveState 不是 active"
  success "sing-box 安装完成，服务已稳定启动"
}

create_service(){
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=sing-box Service
Documentation=https://sing-box.sagernet.org/
After=network-online.target
Wants=network-online.target

[Service]
User=root
Type=simple
ExecStart=${BIN} run -c ${CONFIG_FILE}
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
  local tmp
  ensure_tmp_dir
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  cat > "$tmp" <<'EOF'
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
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp"; die "v6 模板 JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp"
    die "v6 默认模板未通过 sing-box check；现有配置保持不变"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  chmod 600 "$CONFIG_FILE"
  success "已写入并校验 sing-box 1.14+ 默认配置模板"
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
        [.dns.servers[] | if .tag == "manager-local-dns" then {tag:"manager-local-dns",type:"local"} else . end]
      else
        ((.dns.servers // []) + [{tag:"manager-local-dns",type:"local"}])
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
  local before after active pid stable=0 i
  systemctl reset-failed "$SERVICE" >/dev/null 2>&1 || true
  before="$(systemctl show -p NRestarts --value "$SERVICE" 2>/dev/null || echo 0)"
  [[ $before =~ ^[0-9]+$ ]] || before=0
  if ! systemctl restart "$SERVICE"; then
    error "systemctl restart 执行失败"
    systemctl status "$SERVICE" --no-pager || true
    journalctl -u "$SERVICE" -n 40 --no-pager || true
    return 1
  fi
  for ((i=0; i<8; i++)); do
    sleep 1
    active="$(systemctl show -p ActiveState --value "$SERVICE" 2>/dev/null || true)"
    pid="$(systemctl show -p MainPID --value "$SERVICE" 2>/dev/null || echo 0)"
    after="$(systemctl show -p NRestarts --value "$SERVICE" 2>/dev/null || echo 0)"
    [[ $after =~ ^[0-9]+$ ]] || after=0
    if (( i >= 6 )) && [[ $active == active && $pid =~ ^[1-9][0-9]*$ && $after -eq $before ]]; then
      stable=$((stable + 1))
      if (( stable >= 2 )); then
        success "sing-box 已稳定运行（ActiveState=active，MainPID=${pid}，NRestarts=${after}）"
        return 0
      fi
    else
      stable=0
    fi
  done
  error "服务未能稳定运行（要求 ActiveState=active、MainPID 非零且 NRestarts 不增长）"
  systemctl status "$SERVICE" --no-pager || true
  journalctl -u "$SERVICE" -n 40 --no-pager || true
  return 1
}

add_inbound(){
  local obj="$1" tag="$2" port="$3" proto="${4:-tcp}" info_text="$5"
  local tmp config_backup client_backup="" had_client=false
  backup_config
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  config_backup="$(mktemp "${TMP_DIR}/config-rollback.XXXXXX")"
  cp -a "$CONFIG_FILE" "$config_backup"
  if ! jq --argjson new "$obj" --arg tag "$tag" '
    .inbounds = (.inbounds // []) |
    if any(.inbounds[]?; .tag == $tag) then error("tag 已存在") else .inbounds += [$new] end
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp" "$config_backup"
    die "生成配置失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp" "$config_backup"; die "JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp" "$config_backup"
    die "sing-box 校验失败，原配置未修改"
  fi
  if [[ -f $CLIENT_FILE ]]; then
    client_backup="$(mktemp "${TMP_DIR}/client-info.XXXXXX")"
    cp -a "$CLIENT_FILE" "$client_backup"
    had_client=true
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  if ! restart_service; then
    warn "重启失败，正在恢复配置和客户端信息"
    cp -a "$config_backup" "$CONFIG_FILE"
    if [[ $had_client == true ]]; then cp -a "$client_backup" "$CLIENT_FILE"; else rm -f "$CLIENT_FILE"; fi
    restart_service >/dev/null 2>&1 || true
    [[ -z ${TLS_CERT:-} ]] || rm -f -- "$TLS_CERT"
    [[ -z ${TLS_KEY:-} ]] || rm -f -- "$TLS_KEY"
    firewall_close "$port" "$proto"
    die "部署失败，已回滚；未写入客户端信息"
  fi
  if ! firewall_open "$port" "$proto"; then
    cp -a "$config_backup" "$CONFIG_FILE"
    restart_service >/dev/null 2>&1 || true
    firewall_close "$port" "$proto"
    rm -f "$config_backup" "$client_backup"
    die "防火墙放行失败，入站配置已回滚；未写入客户端信息"
  fi
  if ! save_client_info "$info_text"; then
    cp -a "$config_backup" "$CONFIG_FILE"
    if [[ $had_client == true ]]; then cp -a "$client_backup" "$CLIENT_FILE"; else rm -f "$CLIENT_FILE"; fi
    firewall_close "$port" "$proto"
    restart_service >/dev/null 2>&1 || true
    rm -f "$config_backup" "$client_backup"
    die "客户端信息写入失败，入站配置和防火墙规则已回滚"
  fi
  TLS_COMMITTED=true
  rm -f "$config_backup" "$client_backup"
  relay_on_new_inbound "$tag"
  success "配置安全写入完成"
}

add_endpoint(){
  local obj="$1" tag="$2" port="$3" info_text="$4"
  local tmp config_backup client_backup="" had_client=false
  backup_config
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  config_backup="$(mktemp "${TMP_DIR}/config-rollback.XXXXXX")"
  cp -a "$CONFIG_FILE" "$config_backup"
  if ! jq --argjson new "$obj" --arg tag "$tag" '
    .endpoints = (.endpoints // []) |
    if any(.endpoints[]?; .tag == $tag) then error("tag 已存在") else .endpoints += [$new] end
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp" "$config_backup"
    die "生成配置失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp" "$config_backup"; die "JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp" "$config_backup"
    die "sing-box 校验失败，原配置未修改"
  fi
  if [[ -f $CLIENT_FILE ]]; then
    client_backup="$(mktemp "${TMP_DIR}/client-info.XXXXXX")"
    cp -a "$CLIENT_FILE" "$client_backup"
    had_client=true
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  if ! restart_service; then
    warn "重启失败，正在恢复配置和客户端信息"
    cp -a "$config_backup" "$CONFIG_FILE"
    if [[ $had_client == true ]]; then cp -a "$client_backup" "$CLIENT_FILE"; else rm -f "$CLIENT_FILE"; fi
    restart_service >/dev/null 2>&1 || true
    die "Endpoint 部署失败，已回滚；未写入客户端信息"
  fi
  if ! firewall_open "$port" udp; then
    cp -a "$config_backup" "$CONFIG_FILE"
    restart_service >/dev/null 2>&1 || true
    firewall_close "$port" udp
    rm -f "$config_backup" "$client_backup"
    die "防火墙放行失败，Endpoint 配置已回滚；未写入客户端信息"
  fi
  if ! save_client_info "$info_text"; then
    cp -a "$config_backup" "$CONFIG_FILE"
    firewall_close "$port" udp
    restart_service >/dev/null 2>&1 || true
    rm -f "$config_backup" "$client_backup"
    die "客户端信息写入失败，Endpoint 配置和防火墙规则已回滚"
  fi
  rm -f "$config_backup" "$client_backup"
  relay_on_new_inbound "$tag"
  success "配置安全写入完成"
}

# 1. VLESS + Reality
add_vless_reality(){
  local port sni uuid shortid flow tag ip ip_uri obj link flow_query
  port="$(ask_port "Reality TCP 端口" 443)" || die "输入读取失败：ask_port"; require_port "$port" tcp
  sni="$(ask_domain "Reality SNI" "www.apple.com")" || die "输入读取失败：ask_domain"
  shortid="$(ask_short_id)" || die "输入读取失败：ask_short_id"
  flow="$(ask_flow)" || die "输入读取失败：ask_flow"
  uuid="$(uuid_gen)" || die "生成 UUID 失败"
  reality_keys
  tag="vless-reality-${port}"
  ip="$(public_ip)" || die "获取公网 IP 失败"
  ip_uri="$(uri_host "$ip")"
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
  link="vless://${uuid}@${ip_uri}:${port}?encryption=none${flow_query}&security=reality&sni=${sni}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${shortid}&type=tcp#VLESS-Reality"
  add_inbound "$obj" "$tag" "$port" tcp "协议：VLESS + Reality
地址：${ip}
端口：${port}
UUID：${uuid}
Flow：${flow:-未启用}
Fingerprint：chrome
Type：tcp
Encryption：none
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
  port="$(ask_port "VLESS WS TLS TCP 端口" 8443)" || die "输入读取失败：ask_port"; require_port "$port" tcp
  domain="$(ask_domain "TLS 域名" "example.com")" || die "输入读取失败：ask_domain"
  path="$(ask_ws_path)" || die "输入读取失败：ask_ws_path"
  ask_tls "$domain"
  uuid="$(uuid_gen)" || die "生成 UUID 失败"
  tag="vless-ws-${port}"
  ip="$(public_ip)" || die "获取公网 IP 失败"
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
  local port uuid sec tag ip ip_uri obj j link
  port="$(ask_port "VMess TCP 端口" 10086)" || die "输入读取失败：ask_port"; require_port "$port" tcp
  uuid="$(uuid_gen)" || die "生成 UUID 失败"
  sec="$(ask_vmess_security)" || die "输入读取失败：ask_vmess_security"
  tag="vmess-tcp-${port}"
  ip="$(public_ip)" || die "获取公网 IP 失败"
  ip_uri="$(uri_host "$ip")"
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
  port="$(ask_port "Trojan TCP 端口" 8444)" || die "输入读取失败：ask_port"; require_port "$port" tcp
  domain="$(ask_domain "Trojan 域名" "example.com")" || die "输入读取失败：ask_domain"
  ask_tls "$domain"
  password="$(rand_password)" || die "生成随机密码失败"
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
  local port method password tag ip ip_uri obj link key_bytes
  port="$(ask_port "Shadowsocks TCP/UDP 端口" 8388)" || die "输入读取失败：ask_port"
  require_port "$port" "tcp,udp"
  method="$(ask_ss_method)" || die "输入读取失败：ask_ss_method"
  case "$method" in
    2022-blake3-aes-128-gcm) key_bytes=16; password="$(rand_base64 16)" || die "生成 Shadowsocks 密钥失败" ;;
    2022-blake3-aes-256-gcm) key_bytes=32; password="$(rand_base64 32)" || die "生成 Shadowsocks 密钥失败" ;;
    *) password="$(rand_password)" || die "生成随机密码失败" ;;
  esac
  if [[ $method == 2022-* ]]; then
    valid_base64_bytes "$key_bytes" "$password" || die "Shadowsocks 2022 密钥生成失败（必须为 ${key_bytes} 字节 base64）"
  fi
  tag="ss-${port}"
  ip="$(public_ip)" || die "获取公网 IP 失败"
  ip_uri="$(uri_host "$ip")"
  obj="$(jq -n --arg tag "$tag" --arg method "$method" --arg password "$password" --argjson port "$port" '
    {type:"shadowsocks",tag:$tag,listen:"0.0.0.0",listen_port:$port,network:["tcp","udp"],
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
  port="$(ask_port "Hysteria2 UDP 端口" 8445)" || die "输入读取失败：ask_port"; require_port "$port" udp
  domain="$(ask_domain "Hysteria2 域名" "example.com")" || die "输入读取失败：ask_domain"
  ask_tls "$domain"
  password="$(rand_password)" || die "生成随机密码失败"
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
  port="$(ask_port "SOCKS5 TCP 端口" 1080)" || die "输入读取失败：ask_port"; require_port "$port" tcp
  username="$(ask_user_required "用户名：")" || die "输入读取失败：ask_user_required"
  password="$(rand_password)" || die "生成随机密码失败"
  tag="socks-${port}"
  obj="$(jq -n --arg tag "$tag" --arg username "$username" --arg password "$password" --argjson port "$port" '
    {type:"socks",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{username:$username,password:$password}]}')"
  ip="$(public_ip)" || die "获取公网 IP 失败"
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
  port="$(ask_port "HTTP TCP 端口" 8080)" || die "输入读取失败：ask_port"; require_port "$port" tcp
  username="$(ask_user_required "用户名：")" || die "输入读取失败：ask_user_required"
  password="$(rand_password)" || die "生成随机密码失败"
  tag="http-${port}"
  obj="$(jq -n --arg tag "$tag" --arg username "$username" --arg password "$password" --argjson port "$port" '
    {type:"http",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{username:$username,password:$password}]}')"
  ip="$(public_ip)" || die "获取公网 IP 失败"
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
  port="$(ask_port "Mixed TCP 端口" 2080)" || die "输入读取失败：ask_port"; require_port "$port" tcp
  username="$(ask_user_required "用户名：")" || die "输入读取失败：ask_user_required"
  password="$(rand_password)" || die "生成随机密码失败"
  tag="mixed-${port}"
  obj="$(jq -n --arg tag "$tag" --arg username "$username" --arg password "$password" --argjson port "$port" '
    {type:"mixed",tag:$tag,listen:"0.0.0.0",listen_port:$port,
     users:[{username:$username,password:$password}]}')"
  ip="$(public_ip)" || die "获取公网 IP 失败"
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
  port="$(ask_port "AnyTLS TCP 端口" 9443)" || die "输入读取失败：ask_port"; require_port "$port" tcp
  domain="$(ask_domain "AnyTLS TLS 域名" "example.com")" || die "输入读取失败：ask_domain"
  ask_tls "$domain"
  password="$(rand_password)" || die "生成随机密码失败"
  tag="anytls-${port}"
  ip="$(public_ip)" || die "获取公网 IP 失败"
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
  port="$(ask_port "TUIC UDP 端口" 8446)" || die "输入读取失败：ask_port"; require_port "$port" udp
  domain="$(ask_domain "TUIC TLS 域名" "example.com")" || die "输入读取失败：ask_domain"
  ask_tls "$domain"
  cc="$(ask_tuic_cc)" || die "输入读取失败：ask_tuic_cc"
  uuid="$(uuid_gen)" || die "生成 UUID 失败"
  password="$(rand_password)" || die "生成随机密码失败"
  tag="tuic-${port}"
  ip="$(public_ip)" || die "获取公网 IP 失败"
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
  port="$(ask_port "VMess WS TLS TCP 端口" 8447)" || die "输入读取失败：ask_port"; require_port "$port" tcp
  domain="$(ask_domain "VMess TLS 域名" "example.com")" || die "输入读取失败：ask_domain"
  path="$(ask_ws_path)" || die "输入读取失败：ask_ws_path"
  ask_tls "$domain"
  uuid="$(uuid_gen)" || die "生成 UUID 失败"
  sec="$(ask_vmess_security)" || die "输入读取失败：ask_vmess_security"
  tag="vmess-ws-${port}"
  ip="$(public_ip)" || die "获取公网 IP 失败"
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
  local port mtu address server_key client_pub peer_ip peer_endpoint peer_host peer_port keepalive
  local obj tag ip ip_uri peers_json peer_obj peer_config count
  port="$(ask_port "WireGuard UDP 端口" 51820)" || die "输入读取失败：ask_port"; require_port "$port" udp
  mtu="$(ask_mtu)" || die "输入读取失败：ask_mtu"
  address="$(ask_cidr_list "服务端地址段（空格分隔，如 10.0.0.1/24）" "10.0.0.1/24")" || die "输入读取失败：ask_cidr_list"
  wg_keys
  if ip link show "$WG_IF" >/dev/null 2>&1; then
    die "系统接口 ${WG_IF} 已存在，请先删除该接口或更换接口名"
  fi
  tag="$WG_TAG"
  ip="$(public_ip)" || die "获取公网 IP 失败"
  peers_json="[]"
  count=0
  echo "添加 WireGuard 对端（peer），至少添加 1 个。"
  while true; do
    echo "--- 对端 $((count + 1)) ---"
    client_pub="$(ask_peer_pubkey)" || die "输入读取失败：ask_peer_pubkey"
    peer_ip="$(ask_cidr_list "对端 AllowedIPs（空格分隔，如 10.0.0.2/32）" "10.0.0.2/32")" || die "输入读取失败：ask_cidr_list"
    peer_endpoint="$(ask_endpoint)" || die "输入读取失败：ask_endpoint"
    if [[ $peer_endpoint =~ ^\[([0-9A-Fa-f:]+)\]:([0-9]{1,5})$ ]]; then
      peer_host="${BASH_REMATCH[1]}"; peer_port="${BASH_REMATCH[2]}"
    else
      peer_host="${peer_endpoint%:*}"; peer_port="${peer_endpoint##*:}"
    fi
    valid_port "$peer_port" || die "WireGuard peer 端口无效"
    keepalive="$(ask_keepalive)" || die "输入读取失败：ask_keepalive"
    peer_obj="$(jq -n --arg public_key "$client_pub" --arg address "$peer_host" --argjson port "$peer_port" --argjson keepalive "$keepalive" --arg allowed "$peer_ip" '
      {public_key:$public_key,address:$address,port:$port,
       allowed_ips:($allowed | split(" ") | map(select(. != ""))),
       persistent_keepalive_interval:$keepalive}')"
    peers_json="$(jq --argjson peer "$peer_obj" '. + [$peer]' <<<"$peers_json")"
    count=$((count + 1))
    if ! read -r -p "是否继续添加对端？[y/N]：" answer; then break; fi
    [[ $answer =~ ^[Yy]$ ]] || break
  done
  obj="$(jq -n --arg tag "$tag" --arg iface "$WG_IF" --arg private "$WG_PRIVATE_KEY" --arg address "$address" --argjson port "$port" --argjson mtu "$mtu" --argjson peers "$peers_json" '
    {type:"wireguard",tag:$tag,system:true,name:$iface,
     address:($address | split(" ") | map(select(. != ""))),
     private_key:$private,listen_port:$port,mtu:$mtu,peers:$peers}')"
  ip_uri="$(uri_host "$ip")"
  peer_config="[Interface]
PrivateKey = <客户端私钥>
Address = ${peer_ip}
DNS = 1.1.1.1
MTU = ${mtu}

[Peer]
PublicKey = ${WG_PUBLIC_KEY}
Endpoint = ${ip_uri}:${port}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = ${keepalive}"
  add_endpoint "$obj" "$tag" "$port" "协议：WireGuard Endpoint
接口：${WG_IF}
服务端地址段：${address}
UDP 端口：${port}
MTU：${mtu}
服务端公钥：${WG_PUBLIC_KEY}
对端数量：${count}

客户端配置模板（请在客户端生成并填入客户端私钥）：
${peer_config}

安全说明：服务器私钥仅保存在 /etc/sing-box/config.json，不写入 client-info.txt。"
  echo "WireGuard Endpoint 部署完成，接口：${WG_IF}，端口：${port}"
}

# 14. NaiveProxy 入站
add_naive(){
  local port domain username password network tag obj ip
  port="$(ask_port "NaiveProxy 端口" 443)" || die "输入读取失败：ask_port"
  read -r -p "传输网络 tcp/udp [默认 tcp]：" network || die "读取传输网络失败（stdin 已结束）"; network="${network:-tcp}"
  [[ $network == tcp || $network == udp ]] || die "网络类型只能是 tcp 或 udp"
  require_port "$port" "$network"
  domain="$(ask_domain "Naive 域名" example.com)" || die "输入读取失败：ask_domain"; ask_tls "$domain"
  username="$(ask_user_required "用户名：")" || die "输入读取失败：ask_user_required"
  password="$(rand_password)" || die "生成随机密码失败"; tag="naive-${port}-${network}"
  obj="$(jq -n --arg tag "$tag" --arg username "$username" --arg password "$password" \
    --arg network "$network" --arg cert "$TLS_CERT" --arg key "$TLS_KEY" \
    --arg domain "$domain" --argjson port "$port" '
    {type:"naive",tag:$tag,listen:"0.0.0.0",listen_port:$port,network:$network,
     users:[{username:$username,password:$password}],
     tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}')"
  ip="$(public_ip)" || die "获取公网 IP 失败"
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
  port="$(ask_port "ShadowTLS TCP 端口" 8448)" || die "输入读取失败：ask_port"; require_port "$port" tcp
  domain="$(ask_domain "Handshake 目标域名" www.apple.com)" || die "输入读取失败：ask_domain"
  echo "1. v1（无密码）"; echo "2. v2（password）"; echo "3. v3（users）"
  read -r -p "版本 [默认 3]：" version || die "读取 ShadowTLS 版本失败（stdin 已结束）"; version="${version:-3}"
  case "$version" in
    1) obj="$(jq -n --arg domain "$domain" --argjson port "$port" '
      {type:"shadowtls",tag:("shadowtls-"+($port|tostring)),listen:"0.0.0.0",
       listen_port:$port,version:1,handshake:{server:$domain,server_port:443}}')"; password="（v1 无密码）";;
    2) password="$(rand_password)" || die "生成随机密码失败"; obj="$(jq -n --arg domain "$domain" --arg password "$password" --argjson port "$port" '
      {type:"shadowtls",tag:("shadowtls-"+($port|tostring)),listen:"0.0.0.0",
       listen_port:$port,version:2,password:$password,
       handshake:{server:$domain,server_port:443}}')";;
    3) password="$(rand_password)" || die "生成随机密码失败"; obj="$(jq -n --arg domain "$domain" --arg password "$password" --argjson port "$port" '
      {type:"shadowtls",tag:("shadowtls-"+($port|tostring)),listen:"0.0.0.0",
       listen_port:$port,version:3,users:[{name:"user",password:$password}],
       handshake:{server:$domain,server_port:443},strict_mode:false}')";;
    *) die "ShadowTLS 版本无效";;
  esac
  tag="shadowtls-${port}"; ip="$(public_ip)" || die "获取公网 IP 失败"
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
  local port choice snell_version psk mode tag obj ip
  port="$(ask_port "Snell TCP 端口" 6160)" || die "输入读取失败：ask_port"; require_port "$port" tcp
  echo "1. Snell 协议版本 5（支持 none/http 混淆）"; echo "2. Snell 协议版本 6（流量整形）"
  read -r -p "选择菜单项 [默认 1]：" choice || die "读取 Snell 版本失败"
  choice="${choice:-1}"
  psk="$(rand_password)" || die "生成随机密码失败"
  case "$choice" in
    1)
      snell_version=5
      read -r -p "obfs_mode none/http [默认 none]：" mode || die "读取 Snell 混淆模式失败"
      mode="${mode:-none}"
      [[ $mode == none || $mode == http ]] || die "obfs_mode 无效"
      obj="$(jq -n --arg psk "$psk" --arg mode "$mode" --argjson port "$port" '
        {type:"snell",tag:("snell-"+($port|tostring)),listen:"0.0.0.0",
         listen_port:$port,version:5,psk:$psk,obfs_mode:$mode}')"
      ;;
    2)
      snell_version=6
      [[ ${#psk} -ge 12 && ${#psk} -le 255 ]] || die "PSK 长度必须为 12-255 字节"
      echo "1. default"; echo "2. unshaped"; echo "3. unsafe-raw"
      read -r -p "mode [默认 1]：" mode || die "读取 Snell mode 失败"
      mode="${mode:-1}"
      case "$mode" in 1) mode=default;; 2) mode=unshaped;; 3) mode=unsafe-raw;; *) die "mode 无效";; esac
      obj="$(jq -n --arg psk "$psk" --arg mode "$mode" --argjson port "$port" '
        {type:"snell",tag:("snell-"+($port|tostring)),listen:"0.0.0.0",
         listen_port:$port,version:6,psk:$psk,mode:$mode}')"
      ;;
    *) die "Snell 版本无效" ;;
  esac
  tag="snell-${port}"; ip="$(public_ip)" || die "获取公网 IP 失败"
  add_inbound "$obj" "$tag" "$port" tcp "协议：Snell v${snell_version}
服务器：${ip}
端口：${port}
PSK：${psk}
模式：${mode}
客户端版本需与服务端兼容。"
  echo "Snell v${snell_version} ${ip}:${port} PSK=${psk} mode=${mode}"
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
  read -r -p "TLS SNI（留空则使用落地节点地址）：" value || die "读取 TLS SNI 失败（stdin 已结束）"
  echo "${value:-$default}"
}

ask_insecure(){
  local answer
  read -r -p "是否跳过上游证书验证？强烈建议 N [y/N]：" answer || die "读取证书验证选项失败（stdin 已结束）"
  [[ $answer =~ ^[Yy]$ ]] && INSECURE=true || INSECURE=false
}

# 18. 中转出站：VLESS
add_relay_vless(){
  local host port uuid mode sni flow tag obj name public_key shortid path host_header
  name="$(ask_relay_name)" || return 0
  host="$(ask_host)" || die "输入读取失败：ask_host"
  port="$(ask_port_no_default "VLESS 端口：")" || die "输入读取失败：ask_port_no_default"
  uuid="$(ask_uuid_required)" || die "输入读取失败：ask_uuid_required"
  echo "模式：1) Reality 2) WS+TLS 3) TCP"
  read -r -p "请选择 [默认 1]：" mode || die "读取 VLESS 模式失败（stdin 已结束）"
  mode="${mode:-1}"
  case "$mode" in
    1)
      sni="$(ask_sni)" || die "输入读取失败：ask_sni"
      flow="$(ask_flow)" || die "输入读取失败：ask_flow"
      read -r -p "Reality 公钥（43 字符 base64url）：" public_key || die "读取 Reality 公钥失败（stdin 已结束）"
      [[ $public_key =~ ^[A-Za-z0-9_-]{43}$ ]] || die "Reality 公钥格式错误"
      read -r -p "short_id（2–16 位偶数长度十六进制）：" shortid || die "读取 short_id 失败（stdin 已结束）"
      [[ $shortid =~ ^([0-9a-fA-F]{2}){1,8}$ ]] || die "short_id 格式错误"
      if [[ -n $flow ]]; then
        obj="$(jq -n --arg tag "$name" --arg host "$host" --arg uuid "$uuid" --arg sni "$sni" --arg flow "$flow" --arg public_key "$public_key" --arg shortid "$shortid" --argjson port "$port" '
          {type:"vless",tag:$tag,server:$host,server_port:$port,uuid:$uuid,flow:$flow,
           tls:{enabled:true,server_name:$sni,
                reality:{enabled:true,public_key:$public_key,short_id:$shortid},
                utls:{enabled:true,fingerprint:"chrome"}}}')"
      else
        obj="$(jq -n --arg tag "$name" --arg host "$host" --arg uuid "$uuid" --arg sni "$sni" --arg public_key "$public_key" --arg shortid "$shortid" --argjson port "$port" '
          {type:"vless",tag:$tag,server:$host,server_port:$port,uuid:$uuid,
           tls:{enabled:true,server_name:$sni,
                reality:{enabled:true,public_key:$public_key,short_id:$shortid},
                utls:{enabled:true,fingerprint:"chrome"}}}')"
      fi
      ;;
    2)
      sni="$(ask_sni)" || die "输入读取失败：ask_sni"
      path="$(ask_ws_path)" || die "输入读取失败：ask_ws_path"
      read -r -p "Host（留空则使用 SNI）：" host_header || die "读取 Host 失败（stdin 已结束）"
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
    *)
      warn "VLESS 中转模式无效；请选择 1、2 或 3"
      return 0
      ;;
  esac
  relay_add_outbound "$obj" "$name" "VLESS" "$host" "$port"
}

# 19. 中转出站：VMess
add_relay_vmess(){
  local host port uuid sec tag obj name
  name="$(ask_relay_name)" || return 0
  host="$(ask_host)" || die "输入读取失败：ask_host"
  port="$(ask_port_no_default "VMess 端口：")" || die "输入读取失败：ask_port_no_default"
  uuid="$(ask_uuid_required)" || die "输入读取失败：ask_uuid_required"
  sec="$(ask_vmess_security)" || die "输入读取失败：ask_vmess_security"
  obj="$(jq -n --arg tag "$name" --arg host "$host" --arg uuid "$uuid" --arg sec "$sec" --argjson port "$port" '
    {type:"vmess",tag:$tag,server:$host,server_port:$port,uuid:$uuid,
     security:$sec,alter_id:0}')"
  relay_add_outbound "$obj" "$name" "VMess" "$host" "$port"
}

# 20. 中转出站：Trojan
add_relay_trojan(){
  local host port password sni tag obj name
  name="$(ask_relay_name)" || return 0
  host="$(ask_host)" || die "输入读取失败：ask_host"
  port="$(ask_port_no_default "Trojan 端口：")" || die "输入读取失败：ask_port_no_default"
  password="$(ask_password_required)" || die "输入读取失败：ask_password_required"
  sni="$(ask_tls_sni "$host")" || die "输入读取失败：ask_tls_sni"
  ask_insecure
  obj="$(jq -n --arg tag "$name" --arg host "$host" --arg password "$password" --arg sni "$sni" --argjson port "$port" --argjson insecure "$INSECURE" '
    {type:"trojan",tag:$tag,server:$host,server_port:$port,password:$password,
     tls:{enabled:true,server_name:$sni,insecure:$insecure}}')"
  relay_add_outbound "$obj" "$name" "Trojan" "$host" "$port"
}

# 21. 中转出站：Shadowsocks
add_relay_ss(){
  local host port method password tag obj name
  name="$(ask_relay_name)" || return 0
  host="$(ask_host)" || die "输入读取失败：ask_host"
  port="$(ask_port_no_default "Shadowsocks 端口：")" || die "输入读取失败：ask_port_no_default"
  method="$(ask_ss_method)" || die "输入读取失败：ask_ss_method"
  password="$(ask_password_required)" || die "输入读取失败：ask_password_required"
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
  name="$(ask_relay_name)" || return 0
  host="$(ask_host)" || die "输入读取失败：ask_host"
  port="$(ask_port_no_default "Hysteria2 端口：")" || die "输入读取失败：ask_port_no_default"
  password="$(ask_password_required)" || die "输入读取失败：ask_password_required"
  sni="$(ask_tls_sni "$host")" || die "输入读取失败：ask_tls_sni"
  ask_insecure
  obj="$(jq -n --arg tag "$name" --arg host "$host" --arg password "$password" --arg sni "$sni" --argjson port "$port" --argjson insecure "$INSECURE" '
    {type:"hysteria2",tag:$tag,server:$host,server_port:$port,password:$password,
     tls:{enabled:true,server_name:$sni,insecure:$insecure}}')"
  relay_add_outbound "$obj" "$name" "Hysteria2" "$host" "$port"
}

# 23. 中转出站：SOCKS5
add_relay_socks(){
  local host port username password tag obj name
  name="$(ask_relay_name)" || return 0
  host="$(ask_host)" || die "输入读取失败：ask_host"
  port="$(ask_port_no_default "SOCKS5 端口：")" || die "输入读取失败：ask_port_no_default"
  read -r -p "用户名（留空则无认证）：" username || die "读取 SOCKS 用户名失败（stdin 已结束）"
  if [[ -n $username ]]; then
    password="$(ask_password_required)" || die "输入读取失败：ask_password_required"
    obj="$(jq -n --arg tag "$name" --arg host "$host" --arg username "$username" --arg password "$password" --argjson port "$port" '
      {type:"socks",tag:$tag,server:$host,server_port:$port,
       username:$username,password:$password}')"
  else
    obj="$(jq -n --arg tag "$name" --arg host "$host" --argjson port "$port" '
      {type:"socks",tag:$tag,server:$host,server_port:$port}')"
  fi
  relay_add_outbound "$obj" "$name" "SOCKS5" "$host" "$port"
}

# WireGuard 中转不能把本机服务端目标写成环回地址；优先取默认路由的主接口源地址。
main_interface_ipv4(){
  local address
  address="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')"
  if [[ -z $address ]]; then
    address="$(ip -o -4 addr show scope global 2>/dev/null | awk '{split($4,a,"/"); if (a[1] !~ /^127\./ && a[1] !~ /^169\.254\./) {print a[1]; exit}}')"
  fi
  if [[ -n $address ]] && python3 -c "import ipaddress,sys; a=ipaddress.ip_address(sys.argv[1]); sys.exit(0 if a.version==4 and not a.is_loopback else 1)" "$address" 2>/dev/null; then
    printf '%s\n' "$address"
    return 0
  fi
  return 1
}

is_loopback_host(){
  local host="${1#[}"; host="${host%]}"
  [[ ${host,,} == localhost ]] && return 0
  python3 -c "import ipaddress,sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]).is_loopback else 1)" "$host" 2>/dev/null
}

# 24. 中转出站：WireGuard Endpoint
add_relay_wireguard(){
  local name tag obj server_key peer_key address mtu endpoint keepalive peer_host peer_port
  name="$(ask_relay_name)" || return 0
  tag="relay-wg-${name}"
  server_key="$(ask_peer_pubkey)" || die "输入读取失败：ask_peer_pubkey"
  read -r -p "本地私钥（留空自动生成）：" peer_key || die "读取 WireGuard 私钥失败"
  if [[ -z $peer_key ]]; then
    peer_key="$("$BIN" generate wg-keypair 2>&1 | sed -nE 's/^[[:space:]]*PrivateKey:[[:space:]]*//p' | head -n 1)"
    [[ -n $peer_key ]] || die "WireGuard 私钥生成失败"
  fi
  valid_wg_key "$peer_key" || die "本地 WireGuard 私钥格式错误"
  address="$(ask_cidr_list "本地地址段" "10.0.0.2/32")" || die "输入读取失败：ask_cidr_list"
  mtu="$(ask_mtu)" || die "输入读取失败：ask_mtu"
  endpoint="$(ask_endpoint)" || die "输入读取失败：ask_endpoint"
  if [[ $endpoint =~ ^\[([0-9A-Fa-f:]+)\]:([0-9]{1,5})$ ]]; then
    peer_host="${BASH_REMATCH[1]}"; peer_port="${BASH_REMATCH[2]}"
  else
    peer_host="${endpoint%:*}"; peer_port="${endpoint##*:}"
  fi
  valid_port "$peer_port" || die "WireGuard Endpoint 端口无效"
  if is_loopback_host "$peer_host"; then
    local main_ip replace_loopback
    main_ip="$(main_interface_ipv4 || true)"
    if [[ -n $main_ip ]]; then
      warn "WireGuard 中转目标 ${peer_host}:${peer_port} 是环回地址；服务端 WireGuard UDP 套接字可能未绑定 lo，使用环回地址会导致握手失败。建议改用本机主接口 IP ${main_ip}:${peer_port}。"
      read -r -p "是否自动替换为主接口 IP ${main_ip}:${peer_port}？[Y/n]：" replace_loopback || die "读取 WireGuard 目标替换确认失败（stdin 已结束）"
      if [[ -z $replace_loopback || $replace_loopback =~ ^[Yy]$ ]]; then
        peer_host="$main_ip"
        endpoint="${main_ip}:${peer_port}"
        info "WireGuard 中转目标已改为主接口 IP：${endpoint}"
      else
        warn "已取消 WireGuard 中转创建；请重新填写本机主接口 IP 或公网 IP"
        return 0
      fi
    else
      warn "WireGuard 中转目标 ${peer_host}:${peer_port} 是环回地址，可能无法与本机服务端 WireGuard 握手；未能自动获取主接口 IPv4。请重新运行并填写本机主接口 IP 或公网 IP。"
      return 0
    fi
  fi
  keepalive="$(ask_keepalive)" || die "输入读取失败：ask_keepalive"
  obj="$(jq -n --arg tag "$tag" --arg server_key "$server_key" --arg peer_key "$peer_key" --arg address "$address" --arg peer_host "$peer_host" --argjson peer_port "$peer_port" --argjson mtu "$mtu" --argjson keepalive "$keepalive" '
    {type:"wireguard",tag:$tag,system:false,
     address:($address | split(" ") | map(select(. != ""))),
     private_key:$peer_key,mtu:$mtu,
     peers:[{public_key:$server_key,
             allowed_ips:["0.0.0.0/0","::/0"],
             address:$peer_host,port:$peer_port,
             persistent_keepalive_interval:$keepalive}]}')"
  relay_add_endpoint "$obj" "$tag" "WireGuard" "$endpoint"
}

# 25. 中转出站：写入配置
relay_add_outbound(){
  local obj="$1" name="$2" proto="$3" host="$4" port="$5"
  local tag="relay-${name}" tmp config_backup client_backup="" had_client=false
  warn_if_local_target "$host" "$port" "$tag"
  backup_config
  config_backup="$(mktemp "${TMP_DIR}/config-rollback.XXXXXX")"
  cp -a "$CONFIG_FILE" "$config_backup"
  if [[ -f $CLIENT_FILE ]]; then client_backup="$(mktemp "${TMP_DIR}/client-info.XXXXXX")"; cp -a "$CLIENT_FILE" "$client_backup"; had_client=true; fi
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --argjson new "$obj" --arg tag "$tag" '
    .outbounds = (.outbounds // []) |
    if any(.outbounds[]?; .tag == $tag) then error("出站 tag 已存在") else .outbounds += [($new | .tag = $tag)] end
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp" "$config_backup" "$client_backup"
    die "生成配置失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp" "$config_backup" "$client_backup"; die "JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp" "$config_backup" "$client_backup"
    die "sing-box 校验失败，原配置未修改"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  if ! restart_service; then
    cp -a "$config_backup" "$CONFIG_FILE"
    restart_service >/dev/null 2>&1 || true
    rm -f "$config_backup" "$client_backup"
    die "中转添加失败，配置已回滚；未写入客户端信息"
  fi
  if ! save_client_info "中转出站：${tag}
协议：${proto}
落地节点：${host}:${port}
添加时间：$(date '+%F %T')"; then
    cp -a "$config_backup" "$CONFIG_FILE"
    if [[ $had_client == true ]]; then cp -a "$client_backup" "$CLIENT_FILE"; else rm -f "$CLIENT_FILE"; fi
    restart_service >/dev/null 2>&1 || true
    rm -f "$config_backup" "$client_backup"
    die "客户端信息写入失败，中转出站已回滚"
  fi
  rm -f "$config_backup" "$client_backup"
  echo "已添加中转出站：${tag}（${proto} ${host}:${port}）"
  success "中转出站已添加并重启验证"
}

relay_add_endpoint(){
  local obj="$1" tag="$2" proto="$3" endpoint="$4"
  local host port tmp config_backup client_backup="" had_client=false
  if [[ $endpoint =~ ^\[([0-9A-Fa-f:]+)\]:([0-9]{1,5})$ ]]; then host="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"; else host="${endpoint%:*}"; port="${endpoint##*:}"; fi
  warn_if_local_target "$host" "$port" "$tag"
  backup_config
  config_backup="$(mktemp "${TMP_DIR}/config-rollback.XXXXXX")"; cp -a "$CONFIG_FILE" "$config_backup"
  if [[ -f $CLIENT_FILE ]]; then client_backup="$(mktemp "${TMP_DIR}/client-info.XXXXXX")"; cp -a "$CLIENT_FILE" "$client_backup"; had_client=true; fi
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --argjson new "$obj" --arg tag "$tag" '
    .endpoints = (.endpoints // []) |
    if any(.endpoints[]?; .tag == $tag) then error("tag 已存在") else .endpoints += [$new] end
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp" "$config_backup" "$client_backup"
    die "生成配置失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  jq empty "$tmp" || { rm -f "$tmp" "$config_backup" "$client_backup"; die "JSON 校验失败"; }
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp" "$config_backup" "$client_backup"
    die "sing-box 校验失败，原配置未修改"
  fi
  mv -f "$tmp" "$CONFIG_FILE"
  if ! restart_service; then
    cp -a "$config_backup" "$CONFIG_FILE"
    restart_service >/dev/null 2>&1 || true
    rm -f "$config_backup" "$client_backup"
    die "WireGuard 中转 Endpoint 添加失败，配置已回滚；未写入客户端信息"
  fi
  if ! save_client_info "中转 Endpoint：${tag}
协议：${proto}
落地节点：${endpoint}
添加时间：$(date '+%F %T')"; then
    cp -a "$config_backup" "$CONFIG_FILE"
    if [[ $had_client == true ]]; then cp -a "$client_backup" "$CLIENT_FILE"; else rm -f "$CLIENT_FILE"; fi
    restart_service >/dev/null 2>&1 || true
    rm -f "$config_backup" "$client_backup"
    die "客户端信息写入失败，WireGuard Endpoint 已回滚"
  fi
  rm -f "$config_backup" "$client_backup"
  echo "已添加 WireGuard 中转 Endpoint：${tag}"
  success "中转 Endpoint 已添加并重启验证"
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
    local choice proto
    if ! read -r -p "请选择：" choice; then
      info "检测到 stdin EOF，退出中转菜单"
      return 0
    fi
    case "$choice" in
      1)
        echo
        echo "中转协议："
        echo "1. VLESS"; echo "2. VMess"; echo "3. Trojan"
        echo "4. Shadowsocks"; echo "5. Hysteria2"
        echo "6. SOCKS5"; echo "7. WireGuard"
        if ! read -r -p "请选择：" proto; then
          info "检测到 stdin EOF，退出中转菜单"
          return 0
        fi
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
  local name current_target current_mode current_bypass='[]' tmp state_tmp config_backup was_active=false
  relay_list
  read -r -p "请输入要删除的中转出站名称（tag）:" name || { info "检测到 stdin EOF，取消删除"; return 0; }
  [[ -n $name ]] || { warn "名称不能为空"; return; }
  if [[ $name == relay-wg-* ]]; then
    jq -e --arg tag "$name" 'any(.endpoints[]?; .tag==$tag)' "$CONFIG_FILE" >/dev/null ||
      { warn "未找到受管理的 WireGuard 中转 Endpoint：${name}"; return 1; }
  elif [[ $name == relay-* ]]; then
    jq -e --arg tag "$name" 'any(.outbounds[]?; .tag==$tag)' "$CONFIG_FILE" >/dev/null ||
      { warn "未找到受管理的中转出站：${name}"; return 1; }
  else
    warn "拒绝删除非中转对象：只允许 relay- 前缀出站或 relay-wg- 前缀 Endpoint；direct 和服务端 WireGuard 均受保护。未执行删除，可继续使用菜单。"
    return 0
  fi
  read -r -p "确认删除 ${name}？[y/N]：" answer || { info "检测到 stdin EOF，取消删除"; return 0; }
  [[ $answer =~ ^[Yy]$ ]] || { info "已取消删除"; return; }
  if [[ -f $RELAY_STATE_FILE ]]; then
    current_target="$(jq -r '.outbound // ""' "$RELAY_STATE_FILE")"
    current_mode="$(jq -r '.mode // "direct"' "$RELAY_STATE_FILE")"
    current_bypass="$(jq -c '.local_target_inbounds // []' "$RELAY_STATE_FILE" 2>/dev/null || echo '[]')"
    jq -e 'type=="array"' <<<"$current_bypass" >/dev/null || current_bypass='[]'
    [[ $current_target == "$name" && $current_mode != direct ]] && was_active=true
  fi
  backup_config
  config_backup="$(mktemp "${TMP_DIR}/config-rollback.XXXXXX")"; cp -a "$CONFIG_FILE" "$config_backup"
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --arg tag "$name" --argjson bypass "$current_bypass" --argjson active "$([[ $was_active == true ]] && echo true || echo false)" '
    .outbounds |= ((. // []) | map(select(.tag != $tag))) |
    .endpoints |= ((. // []) | map(select(.tag != $tag))) |
    .route.rules |= ((. // []) | map(select(.outbound != $tag and
      (if $active and (.action == "route") and (.outbound == "direct") and (.inbound|type)=="array" and ($bypass|length)>0
       then .inbound != $bypass else true end))))
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp" "$config_backup"
    die "生成配置失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  if ! "$BIN" check -c "$tmp"; then rm -f "$tmp" "$config_backup"; die "sing-box 校验失败，原配置未修改"; fi
  mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
  state_tmp="$(mktemp "${STATE_DIR}/.relay-state.XXXXXX")"
  if [[ -f $RELAY_STATE_FILE ]]; then
    if ! jq --arg tag "$name" 'if .outbound == $tag then .active=false | .mode="direct" | .outbound="" | .selected_inbounds=[] | .local_target_inbounds=[] else . end' "$RELAY_STATE_FILE" > "$state_tmp"; then
      rm -f "$tmp" "$state_tmp" "$config_backup"; die "中转状态文件无效，已中止删除"
    fi
  else
    jq -n '{active:false,mode:"direct",outbound:"",selected_inbounds:[],local_target_inbounds:[]}' > "$state_tmp"
  fi
  chmod 600 "$state_tmp"
  mv -f "$tmp" "$CONFIG_FILE"
  if ! restart_service; then
    cp -a "$config_backup" "$CONFIG_FILE"; restart_service >/dev/null 2>&1 || true
    rm -f "$state_tmp" "$config_backup"
    die "中转删除后的服务重启失败；配置已回滚，状态文件未改变"
  fi
  mv -f "$state_tmp" "$RELAY_STATE_FILE"; rm -f "$config_backup"
  if [[ $was_active == true ]]; then echo "已删除正在使用的中转 ${name}；引用它的路由规则已同步清理，策略已恢复直连。"; else echo "已删除中转 ${name}；引用它的路由规则已同步清理。"; fi
  success "中转出站已删除"
}

is_local_relay_host(){
  local host="$1" local_ips resolved ip cached_ip
  host="${host#[}"; host="${host%]}"
  case "$host" in
    localhost|127.*|::1|0.0.0.0|::) return 0 ;;
  esac
  local_ips=$'127.0.0.1\n::1\n'
  local_ips+="$(hostname -I 2>/dev/null | tr ' ' '\n' || true)"
  local_ips+=$'\n'
  local_ips+="$(ip -o addr show 2>/dev/null | awk '{split($4,a,"/"); print a[1]}' || true)"
  if [[ -r $PUBLIC_IP_CACHE ]]; then
    cached_ip="$(awk '{print $2}' "$PUBLIC_IP_CACHE" 2>/dev/null || true)"
    cached_ip="${cached_ip#[}"; cached_ip="${cached_ip%]}"
    [[ -z $cached_ip ]] || local_ips+=$'\n'"$cached_ip"
  fi
  resolved="$(getent ahosts "$host" 2>/dev/null | awk '{print $1}' | sort -u || true)"
  while IFS= read -r ip; do
    [[ -n $ip ]] || continue
    grep -Fxq "$ip" <<<"$local_ips" && return 0
  done <<<"$resolved"
  return 1
}

relay_local_target_inbounds(){
  local outbound="$1" host port
  host="$(jq -r --arg tag "$outbound" '
    ((.outbounds[]? | select(.tag==$tag) | .server) //
     (.endpoints[]? | select(.tag==$tag) | .peers[0].address) // "")
  ' "$CONFIG_FILE")"
  port="$(jq -r --arg tag "$outbound" '
    ((.outbounds[]? | select(.tag==$tag) | .server_port) //
     (.endpoints[]? | select(.tag==$tag) | .peers[0].port) // 0)
  ' "$CONFIG_FILE")"
  [[ -n $host && $port =~ ^[0-9]+$ && $port -gt 0 ]] || { echo '[]'; return 0; }
  if is_local_relay_host "$host"; then
    jq -c --argjson port "$port" '[.inbounds[]? | select(.listen_port==$port) | .tag] | map(select(type=="string")) | unique' "$CONFIG_FILE"
  else
    echo '[]'
  fi
}

warn_if_local_target(){
  local host="$1" port="$2" tag="$3" local_tags
  [[ $port =~ ^[0-9]+$ ]] || return 0
  if is_local_relay_host "$host"; then
    local_tags="$(jq -r --argjson port "$port" '[.inbounds[]? | select(.listen_port==$port) | .tag] | map(select(type=="string")) | join(", ")' "$CONFIG_FILE")"
    if [[ -n $local_tags ]]; then
      warn "中转 ${tag} 的目标 ${host}:${port} 指向本机入站：${local_tags}。全部中转时这些入站会被优先规则 route 到 direct，以避免同机落地路由循环。"
    else
      warn "中转 ${tag} 的目标主机 ${host} 是本机；请确认端口 ${port} 是否为本机服务，避免配置成同机回环。"
    fi
  fi
}

# 29. 路由策略提交
relay_commit_policy(){
  local mode="$1" outbound="$2" selected="$3"
  local tmp local_tags route_rules state_tmp old_bypass config_backup
  if [[ $mode != direct ]]; then
    jq -e --arg tag "$outbound" 'any(.outbounds[]?; .tag==$tag) or any(.endpoints[]?; .tag==$tag)' "$CONFIG_FILE" >/dev/null ||
      die "中转目标 ${outbound} 不存在"
    local_tags="$(relay_local_target_inbounds "$outbound")"
  else
    local_tags='[]'
  fi
  if [[ $mode == all ]]; then
    selected="$(jq -c '[.inbounds[]?.tag] | map(select(type=="string"))' "$CONFIG_FILE")"
  elif [[ $mode == selective ]]; then
    jq -e --argjson selected "$selected" '[.inbounds[]?.tag] as $known | all($selected[]; . as $tag | ($known | index($tag)) != null)' "$CONFIG_FILE" >/dev/null ||
      die "选择列表包含不存在的入站 tag"
  elif [[ $mode != direct ]]; then
    die "未知的中转策略模式：${mode}"
  fi
  old_bypass='[]'
  if [[ -f $RELAY_STATE_FILE ]]; then
    old_bypass="$(jq -c '.local_target_inbounds // []' "$RELAY_STATE_FILE" 2>/dev/null || echo '[]')"
    jq -e 'type=="array"' <<<"$old_bypass" >/dev/null || old_bypass='[]'
  fi
  route_rules="$(jq -cn --arg mode "$mode" --arg outbound "$outbound" --argjson selected "$selected" --argjson local_tags "$local_tags" '
    {bypass:(if ($local_tags|length)>0 then [{inbound:$local_tags,action:"route",outbound:"direct"}] else [] end),
     relay:(if $mode == "direct" or ($selected|length)==0 then [] else [{inbound:$selected,action:"route",outbound:$outbound}] end)}
  ')"

  backup_config
  config_backup="$(mktemp "${TMP_DIR}/config-rollback.XXXXXX")"
  cp -a "$CONFIG_FILE" "$config_backup"
  tmp="$(mktemp "${TMP_DIR}/config.XXXXXX")"
  if ! jq --argjson new_rules "$route_rules" --argjson old_bypass "$old_bypass" --argjson local_tags "$local_tags" '
    .route.rules = ($new_rules.bypass +
      ((.route.rules // []) | map(select(
        (((.outbound // "") | startswith("relay-")) | not) and
        (if (.action == "route" and .outbound == "direct" and (.inbound|type)=="array")
         then ((.inbound != $old_bypass) and (.inbound != $local_tags) and ((.inbound|length) != 0))
         else true end)
      ))) + $new_rules.relay) |
    .route.final = "direct"
  ' "$CONFIG_FILE" > "$tmp"; then
    rm -f "$tmp" "$config_backup"
    die "生成路由失败，原配置未修改"
  fi
  chmod 600 "$tmp"
  if ! "$BIN" check -c "$tmp"; then
    rm -f "$tmp" "$config_backup"
    die "sing-box 校验失败，原配置未修改"
  fi
  mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
  state_tmp="$(mktemp "${STATE_DIR}/.relay-state.XXXXXX")"
  if ! jq -n --arg mode "$mode" --arg outbound "$outbound" --argjson selected "$selected" --argjson local_tags "$local_tags" '
    {active:($mode!="direct"),mode:$mode,outbound:$outbound,selected_inbounds:$selected,local_target_inbounds:$local_tags}
  ' > "$state_tmp"; then
    rm -f "$tmp" "$state_tmp" "$config_backup"
    die "生成中转状态失败，原配置未修改"
  fi
  chmod 600 "$state_tmp"
  mv -f "$tmp" "$CONFIG_FILE"
  if ! restart_service; then
    cp -a "$config_backup" "$CONFIG_FILE"
    restart_service >/dev/null 2>&1 || true
    rm -f "$state_tmp" "$config_backup"
    die "路由策略重启失败，配置已回滚；状态文件未更新"
  fi
  mv -f "$state_tmp" "$RELAY_STATE_FILE"
  rm -f "$config_backup"
  save_client_info "中转路由策略：
模式：${mode}
目标出站：${outbound}
选中入站：${selected}
本机目标入站（优先直连）：${local_tags}
更新时间：$(date '+%F %T')"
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
  read -r -p "请选择：" mode || die "读取路由模式失败（stdin 已结束）"
  case "$mode" in
    1)
      read -r -p "请输入中转出站名称（tag）：" outbound || die "读取中转出站名称失败（stdin 已结束）"
      if [[ -z $outbound ]]; then warn "出站名称不能为空；返回中转菜单"; return 0; fi
      if ! jq -e --arg tag "$outbound" 'any(.outbounds[]?; .tag==$tag) or any(.endpoints[]?; .tag==$tag)' "$CONFIG_FILE" >/dev/null; then
        warn "中转目标 ${outbound} 不存在；请先添加中转，再设置路由"
        return 0
      fi
      relay_commit_policy "all" "$outbound" "[]"
      ;;
    2)
      read -r -p "请输入中转出站名称（tag）：" outbound || die "读取中转出站名称失败（stdin 已结束）"
      if [[ -z $outbound ]]; then warn "出站名称不能为空；返回中转菜单"; return 0; fi
      if ! jq -e --arg tag "$outbound" 'any(.outbounds[]?; .tag==$tag) or any(.endpoints[]?; .tag==$tag)' "$CONFIG_FILE" >/dev/null; then
        warn "中转目标 ${outbound} 不存在；请先添加中转，再设置路由"
        return 0
      fi
      echo "当前入站 tag 列表："
      jq -r '.inbounds[]?.tag' "$CONFIG_FILE" || true
      read -r -p "请输入要走中转的入站 tag（空格分隔）：" tags || die "读取入站 tag 列表失败（stdin 已结束）"
      selected="$(printf '%s' "$tags" | jq -R 'split(" ") | map(select(. != ""))')"
      if ! jq -e --argjson selected "$selected" '[.inbounds[]?.tag] as $known | all($selected[]; . as $tag | ($known | index($tag)) != null)' "$CONFIG_FILE" >/dev/null; then
        warn "选择列表包含不存在的入站 tag；未修改路由策略"
        return 0
      fi
      relay_commit_policy "selective" "$outbound" "$selected"
      ;;
    3)
      relay_commit_policy "direct" "" "[]"
      echo "已切回直连。"
      ;;
    *)
      warn "路由模式无效；请选择 1、2 或 3，返回中转菜单"
      return 0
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
    read -r -p "当前为选择性中转模式，是否让新入站 ${new_tag} 也走中转？[y/N]：" answer || die "读取中转确认失败（stdin 已结束）"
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
  read -r -p "确认将本机切换为落地节点模式（全部直连）？[y/N]：" answer || die "读取落地模式确认失败（stdin 已结束）"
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
  read -r -p "请选择：" choice || { info "检测到 stdin EOF，返回上级菜单"; return 0; }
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
      restart_service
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

# 二维码：解析 client-info.txt 里的分享链接（去重，按最后出现顺序，最新在最后）
_qr_trim(){
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

_qr_collect_links(){
  local file="$1"
  local -n _out_links="$2"
  _out_links=()
  [[ -f $file ]] || return 0
  local -a all=() rev=()
  local -A seen=()
  local raw_line trimmed i
  while IFS= read -r raw_line || [[ -n $raw_line ]]; do
    trimmed="$(_qr_trim "$raw_line")"
    [[ $trimmed =~ ^(vless|vmess|trojan|ss|hysteria2|anytls|tuic)://.+ ]] || continue
    all+=("$trimmed")
  done < "$file"
  # 从后往前去重再反转：同一链接重复出现时以最后一次的位置为准
  for (( i=${#all[@]}-1; i>=0; i-- )); do
    [[ -n ${seen["${all[i]}"]:-} ]] && continue
    seen["${all[i]}"]=1
    rev+=("${all[i]}")
  done
  for (( i=${#rev[@]}-1; i>=0; i-- )); do
    _out_links+=("${rev[i]}")
  done
  return 0
}

# 列表标注：[协议] host:port 备注，不打印凭据部分
_qr_label(){
  local link="$1" scheme rest authority hostport frag=""
  scheme="${link%%://*}"
  if [[ $scheme == vmess ]]; then
    local decoded="" fields="" ps="" add="" port=""
    decoded="$(printf '%s' "${link#vmess://}" | base64 -d 2>/dev/null)" || decoded=""
    if [[ -n $decoded ]]; then
      if command -v jq >/dev/null 2>&1; then
        fields="$(printf '%s' "$decoded" | jq -r '[.ps // "", .add // "", (.port // "" | tostring)] | @tsv' 2>/dev/null)" || fields=""
      elif command -v python3 >/dev/null 2>&1; then
        # require_system 强校验 python3，jq 缺失时用它解析 vmess JSON
        fields="$(printf '%s' "$decoded" | python3 -c 'import sys,json; d=json.load(sys.stdin); print("\t".join(str(d.get(k,"")).replace("\t"," ").replace("\n"," ") for k in ("ps","add","port")))' 2>/dev/null)" || fields=""
      fi
      IFS=$'\t' read -r ps add port <<< "$fields" || true
    fi
    if [[ -n $add && -n $port ]]; then
      [[ $add == *:* && $add != \[* ]] && add="[$add]"
      printf '[vmess] %s:%s %s' "$add" "$port" "${ps:-VMess}"
    else
      printf '[vmess] （无法解析地址）'
    fi
    return 0
  fi
  rest="${link#*://}"
  [[ $rest == *'#'* ]] && frag="${rest##*#}"
  rest="${rest%%#*}"
  authority="${rest%%/*}"
  authority="${authority%%\?*}"
  hostport="${authority##*@}"
  if [[ -n $frag ]]; then
    printf '[%s] %s %s' "$scheme" "${hostport:-未知地址}" "$frag"
  else
    printf '[%s] %s' "$scheme" "${hostport:-未知地址}"
  fi
}

_qr_ensure_cmd(){
  if command -v qrencode >/dev/null 2>&1; then
    return 0
  fi
  # 查看流程里不装包：只提示安装命令，由调用方回退打印链接
  warn "未检测到 qrencode，无法生成二维码（不影响查看客户端配置）"
  info "如需二维码，请手动安装：apt-get update && apt-get install -y qrencode"
  return 1
}

_qr_render_one(){
  local link="$1"
  local scheme="${link%%://*}"
  local qr_dir="${CONFIG_DIR}/qrcodes"
  local ts hash png_file cols want_png
  if (( ${#link} > 600 )); then
    warn "链接较长（${#link} 字符），终端二维码可能过密；建议放大终端窗口，或生成 PNG 后扫码"
  fi
  cols="$(tput cols 2>/dev/null || echo 80)"
  if [[ $cols =~ ^[0-9]+$ ]] && (( cols < 60 )); then
    warn "当前终端宽度 ${cols} 列偏窄，二维码可能折行导致扫码失败，建议拉宽终端"
  fi
  if ! qrencode -t ANSIUTF8 -m 2 -l L -- "$link"; then
    warn "终端二维码生成失败（可能链接过长超出容量），回退打印分享链接："
    echo "$link"
  fi
  read -r -p "是否同时生成 PNG 二维码文件？[y/N]：" want_png || { info "检测到 stdin EOF，跳过 PNG"; return 0; }
  [[ $want_png =~ ^[Yy]$ ]] || return 0
  mkdir -p "$qr_dir" || { warn "创建二维码目录失败：${qr_dir}"; return 0; }
  chmod 700 "$qr_dir" || warn "设置二维码目录权限失败：${qr_dir}"
  ts="$(date +%Y%m%d-%H%M%S)"
  hash="$(printf '%s' "$link" | sha256sum | awk '{print substr($1,1,8)}')" || hash="$(date +%s)"
  png_file="${qr_dir}/qr-${scheme}-${ts}-${hash}.png"
  if qrencode -t PNG -l L -m 2 -s 8 -o "$png_file" -- "$link"; then
    chmod 600 "$png_file" || warn "设置 PNG 权限失败：${png_file}"
    success "PNG 二维码已生成：${png_file}（权限 600，请妥善保管，勿外传）"
  else
    warn "PNG 二维码生成失败，已跳过"
  fi
  return 0
}

# 查看客户端配置时先列节点并给最新一条出码；原文输 v 再用 less 看
_qr_maybe_show(){
  local -a links=()
  _qr_collect_links "$CLIENT_FILE" links
  local last_idx=-1 latest="" have_qr=0
  local i marker choice=""
  if (( ${#links[@]} > 0 )); then
    last_idx=$(( ${#links[@]} - 1 ))
    latest="${links[last_idx]}"
    echo
    echo "可生成二维码的节点（已去重；含历史记录，已删除节点的旧链接可能仍在列）："
    for i in "${!links[@]}"; do
      marker=""
      (( i == last_idx )) && marker="  ← 最新"
      printf '  #%d %s%s\n' "$((i + 1))" "$(_qr_label "${links[i]}")" "$marker"
    done
    if _qr_ensure_cmd; then
      have_qr=1
      echo
      info "正在生成最新一条二维码：$(_qr_label "$latest")"
      _qr_render_one "$latest" || warn "二维码生成失败，已跳过，不影响查看功能"
    else
      echo
      info "二维码未生成，最新一条分享链接如下，可复制导入："
      echo "$latest"
    fi
  else
    echo
    info "未找到可生成二维码的分享链接"
  fi
  # 选项循环：编号生成/打印其他节点，v 看原文，回车结束；序号用 10# 防 08/09 八进制报错
  while true; do
    if (( ${#links[@]} > 0 )); then
      read -r -p "输入编号生成其他节点二维码，v 查看客户端配置原文，回车结束：" choice || { info "检测到 stdin EOF，结束查看"; return 0; }
    else
      read -r -p "v 查看客户端配置原文，回车结束：" choice || { info "检测到 stdin EOF，结束查看"; return 0; }
    fi
    if [[ -z $choice || $choice == [Qq] ]]; then
      break
    fi
    if [[ $choice == [Vv] ]]; then
      less "$CLIENT_FILE"
      continue
    fi
    if ! [[ $choice =~ ^[0-9]{1,9}$ ]]; then
      warn "输入无效，请输入编号、v，或回车结束"
      continue
    fi
    choice=$((10#$choice))
    if (( choice < 1 || choice > ${#links[@]} )); then
      warn "编号无效，请输入 1-${#links[@]}、v，或回车结束"
      continue
    fi
    if (( have_qr )); then
      info "正在生成二维码：#${choice} $(_qr_label "${links[$((choice - 1))]}")"
      _qr_render_one "${links[$((choice - 1))]}" || warn "二维码生成失败，已跳过，不影响查看功能"
    else
      info "#${choice} $(_qr_label "${links[$((choice - 1))]}") 分享链接如下，可复制导入："
      echo "${links[$((choice - 1))]}"
    fi
  done
  return 0
}

# 36. 客户端配置（二次确认）
show_client_info(){
  echo
  echo "========== 客户端配置 =========="
  read -r -p "客户端配置包含敏感信息，确认查看？[y/N]：" answer || { info "检测到 stdin EOF，取消查看"; return 0; }
  [[ $answer =~ ^[Yy]$ ]] || { info "已取消查看"; return; }
  if [[ -f $CLIENT_FILE ]]; then
    _qr_maybe_show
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
  read -r -p "确认卸载？请输入 YES：" answer || { info "检测到 stdin EOF，取消卸载"; return 0; }
  [[ $answer == "YES" ]] || { info "已取消卸载"; return; }
  backup_config
  systemctl disable --now "$SERVICE" 2>/dev/null || true
  rm -f "$SERVICE_FILE"
  systemctl daemon-reload

  # 优先清理 v6 自己记录的规则；对升级前没有记录文件的旧版本，按当前配置端口清理遗留放行项。
  if [[ -f $FIREWALL_STATE_FILE ]]; then
    while IFS=$'\t' read -r port proto backend; do
      [[ -n $port && -n $proto ]] || continue
      case "$backend" in
        keep_ufw|keep_firewalld|keep_ipv4|keep_ipv6|keep_nft) : ;;
        ufw) ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true ;;
        firewalld) firewall-cmd --permanent --remove-port="${port}/${proto}" >/dev/null 2>&1 || true ;;
        ipv4) iptables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true ;;
        ipv6) ip6tables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true ;;
        nft)
          handle="$(nft -a list chain inet filter input 2>/dev/null | awk -v p="$port" -v pr="$proto" '$0 ~ pr" dport "p" accept" && /# handle/ {print $NF; exit}')"
          [[ -z ${handle:-} ]] || nft delete rule inet filter input handle "$handle" 2>/dev/null || true
          ;;
      esac
    done < "$FIREWALL_STATE_FILE"
  fi

  if [[ -f $CONFIG_FILE ]]; then
    while IFS=$'\t' read -r port proto; do
      [[ $port =~ ^[0-9]+$ && ( $proto == tcp || $proto == udp ) ]] || continue
      if [[ -f $FIREWALL_STATE_FILE ]] && awk -F '\t' -v p="$port" -v pr="$proto" '$1==p && $2==pr {found=1} END {exit !found}' "$FIREWALL_STATE_FILE"; then
        continue
      fi
      if command -v iptables >/dev/null 2>&1; then iptables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true; fi
      if command -v ip6tables >/dev/null 2>&1; then ip6tables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true; fi
      if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true; fi
      if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then firewall-cmd --permanent --remove-port="${port}/${proto}" >/dev/null 2>&1 || true; fi
      if command -v nft >/dev/null 2>&1 && nft list chain inet filter input >/dev/null 2>&1; then
        handle="$(nft -a list chain inet filter input 2>/dev/null | awk -v p="$port" -v pr="$proto" '$0 ~ pr" dport "p" accept" && /# handle/ {print $NF; exit}')"
        [[ -z ${handle:-} ]] || nft delete rule inet filter input handle "$handle" 2>/dev/null || true
      fi
    done < <(jq -r '
      (.inbounds[]? as $i | ($i.listen_port // empty) as $p |
       (if $i.type == "hysteria2" or $i.type == "tuic" then ["udp"]
        elif ($i.network|type)=="array" then $i.network
        elif ($i.network|type)=="string" then [$i.network]
        else ["tcp"] end)[] | "\($p)	\(.)"),
      (.endpoints[]? | select(.tag == "wireguard-server") | "\(.listen_port)	udp")
    ' "$CONFIG_FILE" 2>/dev/null)
  fi
  command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 || true
  command -v netfilter-persistent >/dev/null 2>&1 && netfilter-persistent save >/dev/null 2>&1 || true
  if command -v iptables-save >/dev/null 2>&1; then iptables-save > /etc/iptables/rules.v4 2>/dev/null || true; fi
  if command -v ip6tables-save >/dev/null 2>&1; then ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true; fi
  rm -f "$FIREWALL_STATE_FILE"
  if dpkg-query -W sing-box >/dev/null 2>&1; then apt-get remove -y sing-box || die "移除 sing-box 软件包失败"; fi
  rm -f /etc/apt/sources.list.d/sagernet.sources /etc/apt/keyrings/sagernet.asc
  success "sing-box 已卸载；已清理本工具记录及配置端口对应的防火墙放行规则"
  echo "保留配置：${CONFIG_FILE}"
  echo "客户端信息：${CLIENT_FILE}"
  echo "备份目录：${BACKUP_DIR}"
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
  read -r -p "请输入要删除的入站 tag：" tag || { info "检测到 stdin EOF，取消删除"; return 0; }
  [[ -n $tag ]] || { warn "tag 不能为空；未执行删除"; return 0; }
  if ! jq -e --arg tag "$tag" 'any(.inbounds[]?; .tag==$tag) or any(.endpoints[]?; .tag==$tag)' "$CONFIG_FILE" >/dev/null; then
    warn "未找到入站或 Endpoint：${tag}；未执行删除"
    return 0
  fi
  read -r -p "确认删除 ${tag}？[y/N]：" answer || { info "检测到 stdin EOF，取消删除"; return 0; }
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
  restart_service || die "删除入站后服务未能稳定运行；请检查配置与 systemd 日志"
  success "入站 ${tag} 已删除"
}

# 40. 操作隔离
run_action(){
  local fn="$1"
  shift
  # 在当前 shell 中执行，避免子 shell 预读管道 stdin 导致菜单输入行丢失。
  "$fn" "$@"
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
  echo "16. Snell v5 / v6"
  echo
  echo "可以同时选择多个协议"
  echo "例如：1 7 8 10 11"
  echo "输入 0 返回"
  echo

  local selections item
  local -A seen=()

  if ! read -r -p "请输入协议编号：" selections; then
    info "检测到 stdin EOF，返回主菜单"
    return 0
  fi

  [[ "$selections" == "0" ]] && return

  for item in $selections; do
    if [[ ! "$item" =~ ^([1-9]|1[0-6])$ ]]; then
      warn "无效协议编号：${item}；请重新选择，返回主菜单"
      return 0
    fi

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

    if ! read -r -p "请输入选项：" choice; then
      info "检测到 stdin EOF，退出主菜单"
      return 0
    fi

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
