#!/usr/bin/env bash
#
# ============================================================
# sing-box 多协议交互式安装管理脚本
# 支持：Debian / Ubuntu
# 架构：x86_64 / ARM64
# 协议：
#   1. VLESS + Reality
#   2. VLESS + WebSocket + TLS
#   3. VMess
#   4. Trojan
#   5. Shadowsocks
#   6. Hysteria2
#
# 配置目录：/etc/sing-box
# 主配置：  /etc/sing-box/config.json
# 客户端：  /etc/sing-box/client-info.txt
# ============================================================

set -Eeuo pipefail
umask 077

# -------------------- 基础变量 --------------------

CONFIG_DIR="/etc/sing-box"
CONFIG_FILE="${CONFIG_DIR}/config.json"
CLIENT_FILE="${CONFIG_DIR}/client-info.txt"
BACKUP_DIR="${CONFIG_DIR}/backups"
SERVICE_FILE="/etc/systemd/system/sing-box.service"

BIN="/usr/bin/sing-box"
SERVICE="sing-box"

TMP_DIR=""
PUBLIC_IP=""

# -------------------- 颜色 --------------------

RED='\033[31m'
GREEN='\033[32m'
YELLOW='\033[33m'
BLUE='\033[34m'
CYAN='\033[36m'
NC='\033[0m'

info() {
    echo -e "${BLUE}[信息]${NC} $*"
}

success() {
    echo -e "${GREEN}[成功]${NC} $*"
}

warn() {
    echo -e "${YELLOW}[警告]${NC} $*"
}

error() {
    echo -e "${RED}[错误]${NC} $*" >&2
}

pause() {
    echo
    read -r -p "按 Enter 键继续..." _ || true
}

cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}

trap cleanup EXIT

die() {
    error "$*"
    exit 1
}

# -------------------- 权限检查 --------------------

check_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "请使用 root 权限运行：sudo bash $0"
    fi
}

# -------------------- 系统检测 --------------------

check_system() {
    [[ -f /etc/os-release ]] || die "无法识别系统"

    source /etc/os-release

    case "${ID:-}" in
        debian|ubuntu)
            info "检测到系统：${PRETTY_NAME}"
            ;;
        *)
            die "仅支持 Debian / Ubuntu"
            ;;
    esac

    ARCH="$(dpkg --print-architecture)"

    case "$ARCH" in
        amd64)
            info "架构：x86_64"
            ;;
        arm64)
            info "架构：ARM64"
            ;;
        *)
            die "不支持的架构：${ARCH}"
            ;;
    esac

    command -v systemctl >/dev/null 2>&1 ||
        die "系统没有 systemd，无法继续"
}

# -------------------- 依赖安装 --------------------

install_dependencies() {
    info "安装必要依赖..."

    export DEBIAN_FRONTEND=noninteractive

    apt-get update

    apt-get install -y \
        curl \
        wget \
        jq \
        openssl \
        ca-certificates \
        gnupg \
        iproute2 \
        dnsutils \
        coreutils

    success "依赖安装完成"
}

# -------------------- sing-box 安装 --------------------

install_singbox() {
    check_system
    install_dependencies

    if [[ -f "$CONFIG_FILE" ]]; then
        warn "检测到已有配置文件：$CONFIG_FILE"

        read -r -p "是否先备份现有配置？[Y/n]：" answer

        if [[ "$answer" =~ ^([nN][oO]?|[nN])$ ]]; then
            die "用户取消安装，未修改现有配置"
        fi

        backup_config
    fi

    info "添加 sing-box 官方软件源..."

    install -d -m 0755 /etc/apt/keyrings

    curl -fsSL https://sing-box.app/gpg.key \
        -o /etc/apt/keyrings/sagernet.asc

    chmod a+r /etc/apt/keyrings/sagernet.asc

    cat > /etc/apt/sources.list.d/sagernet.sources <<'EOF'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF

    apt-get update

    info "安装最新稳定版 sing-box..."

    apt-get install -y sing-box

    [[ -x "$BIN" ]] || die "sing-box 安装失败"

    "$BIN" version

    success "sing-box 安装成功"

    create_service

    if [[ ! -f "$CONFIG_FILE" ]]; then
        mkdir -p "$CONFIG_DIR"

        cat > "$CONFIG_FILE" <<'EOF'
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "inbounds": [],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "final": "direct"
  }
}
EOF
        chmod 600 "$CONFIG_FILE"
    fi

    validate_config
    enable_service
}

# -------------------- 配置备份 --------------------

backup_config() {
    local timestamp

    timestamp="$(date +%Y%m%d_%H%M%S)"

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    if [[ -f "$CONFIG_FILE" ]]; then
        cp -a "$CONFIG_FILE" \
            "${BACKUP_DIR}/config_${timestamp}.json"
        success "配置已备份"
    fi

    if [[ -f "$CLIENT_FILE" ]]; then
        cp -a "$CLIENT_FILE" \
            "${BACKUP_DIR}/client-info_${timestamp}.txt"
    fi
}

# -------------------- 创建 systemd --------------------

create_service() {
    info "创建 systemd 服务..."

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
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable "$SERVICE"

    success "systemd 服务创建完成"
}

enable_service() {
    systemctl enable "$SERVICE"
}

# -------------------- 配置校验 --------------------

validate_config() {
    [[ -f "$CONFIG_FILE" ]] || die "配置文件不存在"

    jq empty "$CONFIG_FILE" ||
        die "JSON 格式错误"

    "$BIN" check -c "$CONFIG_FILE" ||
        die "sing-box 配置检查失败"

    success "配置检查通过"
}

# -------------------- 获取公网 IP --------------------

get_public_ip() {
    if [[ -n "$PUBLIC_IP" ]]; then
        echo "$PUBLIC_IP"
        return
    fi

    PUBLIC_IP="$(curl -4 -fsS --max-time 8 https://api.ipify.org || true)"

    if [[ -z "$PUBLIC_IP" ]]; then
        PUBLIC_IP="$(curl -6 -fsS --max-time 8 https://api64.ipify.org || true)"
    fi

    if [[ -z "$PUBLIC_IP" ]]; then
        PUBLIC_IP="YOUR_SERVER_IP"
        warn "无法自动获取公网 IP，请手动替换"
    fi

    echo "$PUBLIC_IP"
}

# -------------------- 输入验证 --------------------

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] &&
        (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

ask_port() {
    local prompt="$1"
    local default="$2"
    local port

    while true; do
        read -r -p "${prompt} [默认 ${default}]：" port
        port="${port:-$default}"

        if valid_port "$port"; then
            echo "$((10#$port))"
            return
        fi

        warn "端口必须是 1-65535 之间的整数"
    done
}

valid_domain() {
    local domain="$1"

    [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] &&
        [[ "$domain" != *..* ]] &&
        (( ${#domain} <= 253 ))
}

ask_domain() {
    local prompt="$1"
    local default="$2"
    local value

    while true; do
        read -r -p "${prompt} [默认 ${default}]：" value
        value="${value:-$default}"

        if valid_domain "$value"; then
            echo "$value"
            return
        fi

        warn "域名格式不正确"
    done
}

random_uuid() {
    if command -v uuidgen >/dev/null 2>&1; then
        uuidgen | tr 'A-F' 'a-f'
    else
        cat /proc/sys/kernel/random/uuid
    fi
}

random_password() {
    openssl rand -base64 24 | tr -d '\n'
}

random_shortid() {
    openssl rand -hex 8
}

# -------------------- 检查端口占用 --------------------

check_port_available() {
    local port="$1"
    local proto="${2:-tcp}"

    if [[ "$proto" == "udp" ]]; then
        if ss -H -lun | awk '{print $5}' |
            grep -Eq "(:|\\])${port}$"; then
            return 1
        fi
    else
        if ss -H -lnt | awk '{print $4}' |
            grep -Eq "(:|\\])${port}$"; then
            return 1
        fi
    fi

    return 0
}

# -------------------- 防火墙放行 --------------------

open_firewall_port() {
    local port="$1"
    local proto="${2:-tcp}"

    info "尝试放行 ${port}/${proto}..."

    # UFW
    if command -v ufw >/dev/null 2>&1 &&
        ufw status 2>/dev/null | grep -q "Status: active"; then

        ufw allow "${port}/${proto}" || true

        success "已提交 UFW 放行规则"
        return
    fi

    # firewalld
    if command -v firewall-cmd >/dev/null 2>&1 &&
        firewall-cmd --state >/dev/null 2>&1; then

        firewall-cmd --permanent \
            --add-port="${port}/${proto}" || true

        firewall-cmd --reload || true

        success "已提交 firewalld 放行规则"
        return
    fi

    # iptables
    if command -v iptables >/dev/null 2>&1; then

        if ! iptables -C INPUT -p "$proto" \
            --dport "$port" -j ACCEPT 2>/dev/null; then

            iptables -I INPUT -p "$proto" \
                --dport "$port" -j ACCEPT || true
        fi

        success "已尝试添加 iptables 放行规则"
        return
    fi

    warn "没有检测到可用防火墙，请在云服务器安全组中放行端口"
}

# -------------------- 安全修改配置 --------------------

# 所有协议均通过这个函数添加，保留已有入站
# 先备份，再临时文件校验，最后原子替换

append_inbound() {
    local inbound="$1"
    local tag="$2"
    local tmp

    backup_config

    tmp="$(mktemp "${CONFIG_DIR}/.config.XXXXXX")"

    jq --argjson new "$inbound" \
        --arg tag "$tag" '
        .inbounds = (.inbounds // []) |
        if any(.inbounds[]?; .tag == $tag) then
            error("入站 tag 已存在")
        else
            .inbounds += [$new]
        end
    ' "$CONFIG_FILE" > "$tmp" || {
        rm -f "$tmp"
        die "添加入站失败，原配置保持不变"
    }

    chmod 600 "$tmp"

    if ! jq empty "$tmp"; then
        rm -f "$tmp"
        die "生成的 JSON 无效"
    fi

    if ! "$BIN" check -c "$tmp"; then
        rm -f "$tmp"
        die "新配置未通过 sing-box 检查，原配置保持不变"
    fi

    # 原子替换
    mv -f "$tmp" "$CONFIG_FILE"

    success "入站配置已安全写入"
}

# -------------------- 客户端信息保存 --------------------

save_client_info() {
    local content="$1"

    mkdir -p "$CONFIG_DIR"

    touch "$CLIENT_FILE"
    chmod 600 "$CLIENT_FILE"

    {
        echo
        echo "=================================================="
        echo "部署时间：$(date '+%Y-%m-%d %H:%M:%S')"
        echo "服务器：$(get_public_ip)"
        echo "=================================================="
        echo "$content"
        echo
    } >> "$CLIENT_FILE"

    chmod 600 "$CLIENT_FILE"
}

# -------------------- 重启服务 --------------------

restart_service() {
    systemctl restart "$SERVICE"

    sleep 2

    if systemctl is-active --quiet "$SERVICE"; then
        success "sing-box 已成功运行"
    else
        error "sing-box 启动失败"
        systemctl status "$SERVICE" --no-pager || true
        journalctl -u "$SERVICE" -n 40 --no-pager || true
        return 1
    fi
}

# -------------------- Reality 密钥生成 --------------------

generate_reality_keys() {
    local output

    output="$("$BIN" generate reality-keypair 2>&1)" ||
        die "Reality 密钥生成失败"

    REALITY_PRIVATE_KEY="$(
        printf '%s\n' "$output" |
        sed -nE 's/^[[:space:]]*PrivateKey:[[:space:]]*//p' |
        head -n 1
    )"

    REALITY_PUBLIC_KEY="$(
        printf '%s\n' "$output" |
        sed -nE 's/^[[:space:]]*PublicKey:[[:space:]]*//p' |
        head -n 1
    )"

    if [[ -z "$REALITY_PRIVATE_KEY" ||
          -z "$REALITY_PUBLIC_KEY" ]]; then
        error "无法解析 Reality 密钥生成结果："
        echo "$output"
        die "请检查当前 sing-box 版本的密钥生成命令输出"
    fi
}

# -------------------- 1. VLESS + Reality --------------------

add_vless_reality() {
    info "部署 VLESS + Reality"

    local port sni uuid shortid flow tag ip inbound link

    port="$(ask_port 'Reality 监听端口' 443)"

    check_port_available "$port" tcp ||
        die "TCP 端口 ${port} 已被占用"

    sni="$(ask_domain 'Reality SNI' 'www.apple.com')"

    shortid="$(random_shortid)"

    echo "自动生成 shortId：${shortid}"

    read -r -p "是否自定义 shortId？[y/N]：" answer

    if [[ "$answer" =~ ^[yY]$ ]]; then
        while true; do
            read -r -p "请输入 shortId（偶数长度十六进制）：" shortid

            if [[ "$shortid" =~ ^([0-9a-fA-F]{2}){1,8}$ ]]; then
                break
            fi

            warn "shortId 必须是 2-16 位偶数长度十六进制字符串"
        done
    fi

    read -r -p "Flow [默认 xtls-rprx-vision]：" flow
    flow="${flow:-xtls-rprx-vision}"

    if [[ "$flow" != "xtls-rprx-vision" &&
          -n "$flow" ]]; then
        die "目前此脚本的 Reality 部署仅支持 xtls-rprx-vision"
    fi

    uuid="$(random_uuid)"

    generate_reality_keys

    tag="vless-reality-${port}"

    ip="$(get_public_ip)"

    inbound="$(
        jq -n \
        --arg tag "$tag" \
        --arg uuid "$uuid" \
        --arg flow "$flow" \
        --arg sni "$sni" \
        --arg private "$REALITY_PRIVATE_KEY" \
        --arg shortid "$shortid" \
        --argjson port "$port" '
        {
          type: "vless",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          users: [
            {
              uuid: $uuid,
              flow: $flow
            }
          ],
          tls: {
            enabled: true,
            server_name: $sni,
            reality: {
              enabled: true,
              handshake: {
                server: $sni,
                server_port: 443
              },
              private_key: $private,
              short_id: [$shortid]
            }
          }
        }'
    )"

    append_inbound "$inbound" "$tag"

    open_firewall_port "$port" tcp

    restart_service

    link="vless://${uuid}@${ip}:${port}?encryption=none&flow=${flow}&security=reality&sni=${sni}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${shortid}&type=tcp#VLESS-Reality"

    save_client_info "
协议：VLESS + Reality
地址：${ip}
端口：${port}
UUID：${uuid}
Flow：${flow}
SNI：${sni}
PublicKey：${REALITY_PUBLIC_KEY}
ShortID：${shortid}
PrivateKey：已保存在服务器配置中
连接链接：
${link}
"

    success "VLESS + Reality 部署完成"

    echo
    echo -e "${GREEN}========== Reality 客户端信息 ==========${NC}"
    echo "服务器：${ip}"
    echo "端口：${port}"
    echo "UUID：${uuid}"
    echo "SNI：${sni}"
    echo "Flow：${flow}"
    echo "PublicKey：${REALITY_PUBLIC_KEY}"
    echo "ShortID：${shortid}"
    echo
    echo "VLESS 链接："
    echo "$link"
}

# -------------------- TLS 证书输入 --------------------

ask_tls_cert() {
    local cert key

    read -r -p "请输入 TLS 证书绝对路径：" cert
    read -r -p "请输入 TLS 私钥绝对路径：" key

    [[ -f "$cert" ]] || die "证书文件不存在"
    [[ -f "$key" ]] || die "私钥文件不存在"

    [[ "$cert" = /* && "$key" = /* ]] ||
        die "证书和私钥必须使用绝对路径"

    openssl x509 -in "$cert" -noout >/dev/null 2>&1 ||
        die "证书文件格式无效"

    openssl pkey -in "$key" -noout >/dev/null 2>&1 ||
        die "私钥文件格式无效"

    # 确认证书和私钥匹配
    local cert_pub key_pub

    cert_pub="$(openssl x509 -in "$cert" -pubkey -noout |
        openssl pkey -pubin -outform DER 2>/dev/null |
        sha256sum | awk '{print $1}')"

    key_pub="$(openssl pkey -in "$key" -pubout -outform DER 2>/dev/null |
        sha256sum | awk '{print $1}')"

    [[ "$cert_pub" == "$key_pub" ]] ||
        die "TLS 证书与私钥不匹配"

    TLS_CERT="$cert"
    TLS_KEY="$key"
}

# -------------------- 2. VLESS + WS + TLS --------------------

add_vless_ws_tls() {
    info "部署 VLESS + WebSocket + TLS"

    local port uuid path tag ip inbound link domain

    port="$(ask_port 'WS + TLS 端口' 8443)"

    check_port_available "$port" tcp ||
        die "TCP 端口已被占用"

    read -r -p "请输入 WS 域名：" domain

    valid_domain "$domain" ||
        die "域名格式无效"

    read -r -p "WS 路径 [默认 /vless]：" path
    path="${path:-/vless}"

    [[ "$path" =~ ^/[A-Za-z0-9/_-]+$ ]] ||
        die "WS 路径格式不正确"

    ask_tls_cert

    uuid="$(random_uuid)"
    tag="vless-ws-${port}"
    ip="$(get_public_ip)"

    inbound="$(
        jq -n \
        --arg tag "$tag" \
        --arg uuid "$uuid" \
        --arg path "$path" \
        --arg cert "$TLS_CERT" \
        --arg key "$TLS_KEY" \
        --arg domain "$domain" \
        --argjson port "$port" '
        {
          type: "vless",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          users: [
            {
              uuid: $uuid
            }
          ],
          transport: {
            type: "ws",
            path: $path
          },
          tls: {
            enabled: true,
            server_name: $domain,
            certificate_path: $cert,
            key_path: $key
          }
        }'
    )"

    append_inbound "$inbound" "$tag"

    open_firewall_port "$port" tcp

    restart_service

    link="vless://${uuid}@${domain}:${port}?encryption=none&security=tls&sni=${domain}&type=ws&host=${domain}&path=${path//\//%2F}#VLESS-WS-TLS"

    save_client_info "
协议：VLESS + WebSocket + TLS
域名：${domain}
端口：${port}
UUID：${uuid}
WS Path：${path}
TLS 证书：${TLS_CERT}
连接链接：
${link}
"

    success "VLESS + WS + TLS 部署完成"

    echo "客户端链接："
    echo "$link"
}

# -------------------- 3. VMess --------------------

add_vmess() {
    info "部署 VMess"

    local port uuid tag inbound ip

    port="$(ask_port 'VMess 端口' 10086)"

    check_port_available "$port" tcp ||
        die "TCP 端口已被占用"

    uuid="$(random_uuid)"
    tag="vmess-${port}"
    ip="$(get_public_ip)"

    inbound="$(
        jq -n \
        --arg tag "$tag" \
        --arg uuid "$uuid" \
        --argjson port "$port" '
        {
          type: "vmess",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          users: [
            {
              uuid: $uuid,
              alter_id: 0
            }
          ]
        }'
    )"

    append_inbound "$inbound" "$tag"

    open_firewall_port "$port" tcp

    restart_service

    save_client_info "
协议：VMess
地址：${ip}
端口：${port}
UUID：${uuid}
alterId：0
传输：TCP
安全性：无 TLS，请仅用于可信网络或自行增加 TLS 保护
"

    success "VMess 部署完成"

    echo "地址：${ip}"
    echo "端口：${port}"
    echo "UUID：${uuid}"
}

# -------------------- 4. Trojan --------------------

add_trojan() {
    info "部署 Trojan + TLS"

    local port password domain tag inbound ip

    port="$(ask_port 'Trojan 端口' 8444)"

    check_port_available "$port" tcp ||
        die "TCP 端口已被占用"

    read -r -p "请输入 Trojan TLS 域名：" domain

    valid_domain "$domain" ||
        die "域名格式错误"

    ask_tls_cert

    password="$(random_password)"
    tag="trojan-${port}"
    ip="$(get_public_ip)"

    inbound="$(
        jq -n \
        --arg tag "$tag" \
        --arg password "$password" \
        --arg cert "$TLS_CERT" \
        --arg key "$TLS_KEY" \
        --arg domain "$domain" \
        --argjson port "$port" '
        {
          type: "trojan",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          users: [
            {
              password: $password
            }
          ],
          tls: {
            enabled: true,
            server_name: $domain,
            certificate_path: $cert,
            key_path: $key
          }
        }'
    )"

    append_inbound "$inbound" "$tag"

    open_firewall_port "$port" tcp

    restart_service

    save_client_info "
协议：Trojan + TLS
地址：${domain}
端口：${port}
密码：${password}
证书：${TLS_CERT}
"

    success "Trojan 部署完成"

    echo "服务器：${domain}"
    echo "端口：${port}"
    echo "密码：${password}"
}

# -------------------- 5. Shadowsocks --------------------

add_shadowsocks() {
    info "部署 Shadowsocks"

    local port password method tag inbound ip

    port="$(ask_port 'Shadowsocks 端口' 8388)"

    check_port_available "$port" tcp ||
        die "TCP 端口已被占用"

    echo "加密方式："
    echo "1. 2022-blake3-aes-128-gcm"
    echo "2. 2022-blake3-aes-256-gcm"
    echo "3. aes-128-gcm"
    echo "4. aes-256-gcm"

    read -r -p "请选择 [默认 1]：" choice
    choice="${choice:-1}"

    case "$choice" in
        1)
            method="2022-blake3-aes-128-gcm"
            password="$(openssl rand -base64 16)"
            ;;
        2)
            method="2022-blake3-aes-256-gcm"
            password="$(openssl rand -base64 32)"
            ;;
        3)
            method="aes-128-gcm"
            password="$(random_password)"
            ;;
        4)
            method="aes-256-gcm"
            password="$(random_password)"
            ;;
        *)
            die "无效的加密方式"
            ;;
    esac

    tag="ss-${port}"
    ip="$(get_public_ip)"

    inbound="$(
        jq -n \
        --arg tag "$tag" \
        --arg method "$method" \
        --arg password "$password" \
        --argjson port "$port" '
        {
          type: "shadowsocks",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          method: $method,
          password: $password
        }'
    )"

    append_inbound "$inbound" "$tag"

    open_firewall_port "$port" tcp

    restart_service

    save_client_info "
协议：Shadowsocks
地址：${ip}
端口：${port}
加密：${method}
密码：${password}
"

    success "Shadowsocks 部署完成"

    echo "服务器：${ip}"
    echo "端口：${port}"
    echo "加密：${method}"
    echo "密码：${password}"
}

# -------------------- 6. Hysteria2 --------------------

add_hysteria2() {
    info "部署 Hysteria2"

    local port password domain tag inbound ip

    port="$(ask_port 'Hysteria2 UDP 端口' 8445)"

    check_port_available "$port" udp ||
        die "UDP 端口已被占用"

    read -r -p "请输入 Hysteria2 域名：" domain

    valid_domain "$domain" ||
        die "域名格式错误"

    ask_tls_cert

    password="$(random_password)"
    tag="hysteria2-${port}"
    ip="$(get_public_ip)"

    inbound="$(
        jq -n \
        --arg tag "$tag" \
        --arg password "$password" \
        --arg cert "$TLS_CERT" \
        --arg key "$TLS_KEY" \
        --arg domain "$domain" \
        --argjson port "$port" '
        {
          type: "hysteria2",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          users: [
            {
              password: $password
            }
          ],
          tls: {
            enabled: true,
            server_name: $domain,
            certificate_path: $cert,
            key_path: $key
          }
        }'
    )"

    append_inbound "$inbound" "$tag"

    open_firewall_port "$port" udp

    restart_service

    save_client_info "
协议：Hysteria2
地址：${domain}
端口：${port}
UDP 端口：${port}
密码：${password}
TLS 证书：${TLS_CERT}
"

    success "Hysteria2 部署完成"

    echo "服务器：${domain}"
    echo "端口：${port}"
    echo "密码：${password}"
}

# -------------------- 协议多选菜单 --------------------

add_protocol_menu() {
    [[ -x "$BIN" ]] || die "请先安装 sing-box"

    [[ -f "$CONFIG_FILE" ]] || die "配置文件不存在"

    echo
    echo "========================================"
    echo "           添加入站协议"
    echo "========================================"
    echo "1. VLESS + Reality（推荐）"
    echo "2. VLESS + WebSocket + TLS"
    echo "3. VMess"
    echo "4. Trojan + TLS"
    echo "5. Shadowsocks"
    echo "6. Hysteria2"
    echo
    echo "支持多选，例如：1 2 5 6"
    echo "输入 0 返回主菜单"
    echo

    read -r -p "请选择协议：" selections

    [[ "$selections" == "0" ]] && return

    local item
    local -A seen=()

    for item in $selections; do
        [[ "$item" =~ ^[1-6]$ ]] ||
            die "无效选项：${item}"

        [[ -z "${seen[$item]:-}" ]] ||
            continue

        seen[$item]=1
    done

    for item in "${!seen[@]}"; do
        case "$item" in
            1) add_vless_reality ;;
            2) add_vless_ws_tls ;;
            3) add_vmess ;;
            4) add_trojan ;;
            5) add_shadowsocks ;;
            6) add_hysteria2 ;;
        esac
    done

    echo
    success "协议添加流程结束"
}

# -------------------- 运行状态 --------------------

show_status() {
    echo
    echo "========== sing-box 运行状态 =========="

    if systemctl is-active --quiet "$SERVICE"; then
        success "运行中"
    else
        warn "未运行"
    fi

    systemctl status "$SERVICE" --no-pager || true

    echo
    echo "版本信息："

    if [[ -x "$BIN" ]]; then
        "$BIN" version
    else
        warn "尚未安装"
    fi

    echo
    echo "监听端口："
    ss -lntup | grep -E 'sing-box|LISTEN|UNCONN' || true

    echo
    echo "最近日志："

    journalctl -u "$SERVICE" -n 20 --no-pager || true
}

# -------------------- 服务管理 --------------------

manage_service() {
    echo
    echo "========== 服务管理 =========="
    echo "1. 启动"
    echo "2. 停止"
    echo "3. 重启"
    echo "4. 设置开机启动"
    echo "5. 取消开机启动"
    echo "0. 返回"

    local choice

    read -r -p "请选择：" choice

    case "$choice" in
        1)
            systemctl start "$SERVICE"
            success "已发送启动命令"
            ;;
        2)
            systemctl stop "$SERVICE"
            success "已停止"
            ;;
        3)
            systemctl restart "$SERVICE"
            success "已发送重启命令"
            ;;
        4)
            systemctl enable "$SERVICE"
            success "已设置开机启动"
            ;;
        5)
            systemctl disable "$SERVICE"
            success "已取消开机启动"
            ;;
        0)
            return
            ;;
        *)
            warn "无效选项"
            ;;
    esac
}

# -------------------- 查看客户端信息 --------------------

show_client_info() {
    echo
    echo "========== 客户端配置 =========="

    if [[ -f "$CLIENT_FILE" ]]; then
        cat "$CLIENT_FILE"
    else
        warn "尚未生成客户端信息"
    fi

    echo
    echo "配置文件：${CONFIG_FILE}"
    echo "客户端文件：${CLIENT_FILE}"

    pause
}

# -------------------- 卸载 --------------------

uninstall_singbox() {
    echo
    warn "即将卸载 sing-box"

    echo "配置文件、客户端信息和备份默认保留。"
    read -r -p "确认卸载？请输入 YES：" answer

    [[ "$answer" == "YES" ]] ||
        return

    # 卸载前备份
    backup_config

    systemctl disable --now "$SERVICE" 2>/dev/null || true

    rm -f "$SERVICE_FILE"

    systemctl daemon-reload

    if dpkg-query -W sing-box >/dev/null 2>&1; then
        apt-get remove -y sing-box
    fi

    rm -f /etc/apt/sources.list.d/sagernet.sources
    rm -f /etc/apt/keyrings/sagernet.asc

    echo
    success "sing-box 程序已卸载"

    echo "保留的数据目录：${CONFIG_DIR}"
    echo "配置文件：${CONFIG_FILE}"
    echo "客户端信息：${CLIENT_FILE}"
    echo "备份目录：${BACKUP_DIR}"

    echo
    warn "防火墙规则不会自动删除，以免误删其他服务使用的规则。"
}

# -------------------- 主菜单 --------------------

main_menu() {
    check_root
    check_system

    while true; do
        clear || true

        echo -e "${CYAN}"
        echo "=========================================="
        echo "        sing-box 多协议管理工具"
        echo "=========================================="
        echo -e "${NC}"

        echo "系统：${PRETTY_NAME}"
        echo "架构：${ARCH}"

        if [[ -x "$BIN" ]]; then
            echo "版本：$("$BIN" version 2>/dev/null | head -n 1)"
        else
            echo "版本：尚未安装"
        fi

        echo
        echo "1. 安装 / 更新 sing-box"
        echo "2. 添加入站协议（支持多选）"
        echo "3. 查看运行状态"
        echo "4. 服务管理（启动/停止/重启）"
        echo "5. 查看客户端配置"
        echo "6. 卸载 sing-box"
        echo "0. 退出"
        echo

        local choice

        read -r -p "请输入选项：" choice

        case "$choice" in
            1)
                install_singbox
                pause
                ;;
            2)
                add_protocol_menu
                pause
                ;;
            3)
                show_status
                pause
                ;;
            4)
                manage_service
                pause
                ;;
            5)
                show_client_info
                ;;
            6)
                uninstall_singbox
                pause
                ;;
            0)
                exit 0
                ;;
            *)
                warn "无效选项，请重新选择"
                sleep 1
                ;;
        esac
    done
}

# -------------------- 程序入口 --------------------

main_menu
