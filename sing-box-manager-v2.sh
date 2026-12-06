#!/usr/bin/env bash
#
# ==============================================================
# sing-box-manager.sh v2
#
# Debian / Ubuntu
# x86_64 / ARM64
#
# 12 种入站部署选项：
#  1. VLESS + Reality
#  2. VLESS + WebSocket + TLS
#  3. VMess TCP
#  4. Trojan + TLS
#  5. Shadowsocks
#  6. Hysteria2
#  7. SOCKS5
#  8. HTTP 代理
#  9. Mixed（SOCKS5 + HTTP）
# 10. AnyTLS
# 11. TUIC
# 12. VMess + WebSocket + TLS
#
# 配置目录：/etc/sing-box
# 主配置：/etc/sing-box/config.json
# 客户端信息：/etc/sing-box/client-info.txt
# 备份目录：/etc/sing-box/backups
#
# 配置安全：
#  - 修改前自动备份
#  - jq 生成 JSON
#  - 临时文件校验
#  - sing-box check
#  - 原子替换
#
# ==============================================================

set -Eeuo pipefail
umask 077

VERSION="2.0.0"

CONFIG_DIR="/etc/sing-box"
CONFIG_FILE="${CONFIG_DIR}/config.json"
CLIENT_FILE="${CONFIG_DIR}/client-info.txt"
BACKUP_DIR="${CONFIG_DIR}/backups"

SERVICE="sing-box"
SERVICE_FILE="/etc/systemd/system/sing-box.service"
BIN="/usr/bin/sing-box"

PUBLIC_IP=""
TMP_DIR=""

RED='\033[31m'
GREEN='\033[32m'
YELLOW='\033[33m'
BLUE='\033[34m'
CYAN='\033[36m'
NC='\033[0m'

info()    { echo -e "${BLUE}[信息]${NC} $*"; }
success() { echo -e "${GREEN}[成功]${NC} $*"; }
warn()    { echo -e "${YELLOW}[警告]${NC} $*"; }
error()   { echo -e "${RED}[错误]${NC} $*" >&2; }

pause() {
    echo
    read -r -p "按 Enter 键继续..." _ || true
}

die() {
    error "$*"
    return 1
}

cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}

trap cleanup EXIT

# ==============================================================
# 1. 基础检查
# ==============================================================

check_root() {
    [[ "$EUID" -eq 0 ]] || {
        error "请使用 root 权限运行"
        exit 1
    }
}

check_system() {
    [[ -f /etc/os-release ]] || die "无法识别系统"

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

    command -v systemctl >/dev/null 2>&1 ||
        die "当前系统不支持 systemd"
}

check_installed() {
    [[ -x "$BIN" ]] || {
        warn "请先安装 sing-box"
        return 1
    }

    [[ -f "$CONFIG_FILE" ]] || {
        warn "配置文件不存在，请先安装 sing-box"
        return 1
    }
}

install_dependencies() {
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
        coreutils \
        uuid-runtime
}

# ==============================================================
# 2. 配置备份
# ==============================================================

backup_config() {
    local timestamp
    timestamp="$(date +%Y%m%d_%H%M%S)"

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    if [[ -f "$CONFIG_FILE" ]]; then
        cp -a "$CONFIG_FILE" \
            "${BACKUP_DIR}/config_${timestamp}.json"

        success "配置备份完成"
    fi

    if [[ -f "$CLIENT_FILE" ]]; then
        cp -a "$CLIENT_FILE" \
            "${BACKUP_DIR}/client-info_${timestamp}.txt"
    fi
}

# ==============================================================
# 3. 安装 sing-box
# ==============================================================

install_singbox() {
    check_system
    install_dependencies

    mkdir -p "$CONFIG_DIR"
    chmod 700 "$CONFIG_DIR"

    if [[ -f "$CONFIG_FILE" ]]; then
        warn "发现已有配置文件"

        read -r -p "安装前是否备份现有配置？[Y/n]：" answer

        if [[ "$answer" =~ ^[Nn]$ ]]; then
            warn "已取消安装"
            return
        fi

        backup_config
    fi

    info "配置 sing-box 官方软件源"

    install -d -m 0755 /etc/apt/keyrings

    curl -fsSL https://sing-box.app/gpg.key \
        -o /etc/apt/keyrings/sagernet.asc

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

    [[ -x "$BIN" ]] || die "sing-box 安装失败"

    "$BIN" version

    mkdir -p "$CONFIG_DIR"

    if [[ ! -f "$CONFIG_FILE" ]]; then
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
    fi

    chmod 600 "$CONFIG_FILE"

    create_service
    validate_config
    systemctl enable "$SERVICE"

    success "sing-box 安装完成"
}

# ==============================================================
# 4. systemd
# ==============================================================

create_service() {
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

[Install]
WantedBy=multi-user.target
EOF

    chmod 644 "$SERVICE_FILE"

    systemctl daemon-reload
    systemctl enable "$SERVICE"

    success "systemd 服务创建完成"
}

# ==============================================================
# 5. 配置检查
# ==============================================================

validate_config() {
    [[ -f "$CONFIG_FILE" ]] || die "配置文件不存在"

    jq empty "$CONFIG_FILE" ||
        die "JSON 格式错误"

    "$BIN" check -c "$CONFIG_FILE" ||
        die "sing-box 配置检查失败"

    success "配置检查通过"
}

# ==============================================================
# 6. 公网 IP
# ==============================================================

get_public_ip() {
    if [[ -n "$PUBLIC_IP" ]]; then
        echo "$PUBLIC_IP"
        return
    fi

    PUBLIC_IP="$(curl -4 -fsS --max-time 8 https://api.ipify.org || true)"

    if [[ -z "$PUBLIC_IP" ]]; then
        PUBLIC_IP="$(curl -6 -fsS --max-time 8 https://api64.ipify.org || true)"
    fi

    PUBLIC_IP="${PUBLIC_IP:-YOUR_SERVER_IP}"

    echo "$PUBLIC_IP"
}

# ==============================================================
# 7. 随机数据生成
# ==============================================================

random_uuid() {
    uuidgen | tr 'A-F' 'a-f'
}

random_password() {
    openssl rand -base64 24 | tr -d '\n'
}

random_shortid() {
    openssl rand -hex 8
}

# ==============================================================
# 8. 输入验证
# ==============================================================

valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] &&
        (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

ask_port() {
    local prompt="$1"
    local default="$2"
    local value

    while true; do
        read -r -p "${prompt} [默认 ${default}]：" value
        value="${value:-$default}"

        if valid_port "$value"; then
            echo "$((10#$value))"
            return
        fi

        warn "请输入 1-65535 的有效端口"
    done
}

valid_domain() {
    local d="$1"

    [[ ${#d} -le 253 ]] || return 1
    [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] ||
        return 1
    [[ "$d" != *..* ]] || return 1

    return 0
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

        warn "域名格式无效"
    done
}

valid_username() {
    [[ "$1" =~ ^[A-Za-z0-9_.@-]{1,64}$ ]]
}

valid_path() {
    [[ "$1" =~ ^/[A-Za-z0-9/_-]+$ ]]
}

ask_ws_path() {
    local path

    read -r -p "请输入 WebSocket 路径 [默认 /ws]：" path
    path="${path:-/ws}"

    valid_path "$path" || die "WebSocket 路径无效"

    echo "$path"
}

# ==============================================================
# 9. 端口占用检查
# ==============================================================

check_port_available() {
    local port="$1"
    local proto="${2:-tcp}"

    if [[ "$proto" == "udp" ]]; then
        if ss -H -lun |
            awk '{print $5}' |
            grep -Eq "(:|\\])${port}$"; then
            return 1
        fi
    else
        if ss -H -lnt |
            awk '{print $4}' |
            grep -Eq "(:|\\])${port}$"; then
            return 1
        fi
    fi

    return 0
}

# ==============================================================
# 10. 防火墙管理
# ==============================================================

open_firewall_port() {
    local port="$1"
    local proto="${2:-tcp}"

    info "尝试放行 ${port}/${proto}"

    # UFW
    if command -v ufw >/dev/null 2>&1 &&
        ufw status 2>/dev/null | grep -q "Status: active"; then

        ufw allow "${port}/${proto}" || true
        success "UFW 规则已提交"
        return
    fi

    # firewalld
    if command -v firewall-cmd >/dev/null 2>&1 &&
        firewall-cmd --state >/dev/null 2>&1; then

        firewall-cmd --permanent \
            --add-port="${port}/${proto}" || true

        firewall-cmd --reload || true

        success "firewalld 规则已提交"
        return
    fi

    # iptables
    if command -v iptables >/dev/null 2>&1; then
        if ! iptables -C INPUT -p "$proto" \
            --dport "$port" -j ACCEPT 2>/dev/null; then

            iptables -I INPUT -p "$proto" \
                --dport "$port" -j ACCEPT || true
        fi

        success "iptables 规则已提交"
        return
    fi

    warn "未发现可用防火墙，请检查云服务器安全组"
}

# ==============================================================
# 11. 客户端信息保存
# ==============================================================

save_client_info() {
    local content="$1"

    mkdir -p "$CONFIG_DIR"
    touch "$CLIENT_FILE"
    chmod 600 "$CLIENT_FILE"

    {
        echo
        echo "================================================"
        echo "部署时间：$(date '+%F %T')"
        echo "服务器 IP：$(get_public_ip)"
        echo "================================================"
        echo "$content"
        echo
    } >> "$CLIENT_FILE"

    chmod 600 "$CLIENT_FILE"
}

# ==============================================================
# 12. 安全添加入站
# ==============================================================

append_inbound() {
    local inbound="$1"
    local tag="$2"
    local tmp

    backup_config

    tmp="$(mktemp "${CONFIG_DIR}/.config.XXXXXX")"

    if ! jq --argjson new "$inbound" \
        --arg tag "$tag" '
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

    jq empty "$tmp" || {
        rm -f "$tmp"
        die "JSON 校验失败"
    }

    if ! "$BIN" check -c "$tmp"; then
        rm -f "$tmp"
        die "sing-box 校验失败，原配置未修改"
    fi

    # 原子替换
    mv -f "$tmp" "$CONFIG_FILE"

    success "配置安全写入完成"
}

# ==============================================================
# 13. 重启服务
# ==============================================================

restart_service() {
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

# ==============================================================
# 14. TLS 证书输入和校验
# ==============================================================

ask_tls_cert() {
    local cert key
    local cert_pub key_pub

    while true; do
        read -r -p "TLS 证书绝对路径：" cert

        if [[ -f "$cert" && "$cert" == /* ]] &&
            openssl x509 -in "$cert" -noout >/dev/null 2>&1; then
            break
        fi

        warn "证书文件无效，请重新输入"
    done

    while true; do
        read -r -p "TLS 私钥绝对路径：" key

        if [[ -f "$key" && "$key" == /* ]] &&
            openssl pkey -in "$key" -noout >/dev/null 2>&1; then
            break
        fi

        warn "私钥文件无效，请重新输入"
    done

    cert_pub="$(
        openssl x509 -in "$cert" -pubkey -noout |
        openssl pkey -pubin -outform DER 2>/dev/null |
        sha256sum | awk '{print $1}'
    )"

    key_pub="$(
        openssl pkey -in "$key" -pubout -outform DER 2>/dev/null |
        sha256sum | awk '{print $1}'
    )"

    [[ "$cert_pub" == "$key_pub" ]] ||
        die "TLS 证书与私钥不匹配"

    TLS_CERT="$cert"
    TLS_KEY="$key"

    success "TLS 证书与私钥校验通过"
}

# ==============================================================
# 15. Reality 密钥生成
# ==============================================================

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

    [[ -n "$REALITY_PRIVATE_KEY" &&
       -n "$REALITY_PUBLIC_KEY" ]] ||
        die "无法解析 Reality 密钥"
}

# ==============================================================
# 16. VLESS + Reality
# ==============================================================

add_vless_reality() {
    info "部署 VLESS + Reality"

    local port sni uuid shortid flow tag ip inbound link

    port="$(ask_port 'Reality TCP 端口' 443)"

    check_port_available "$port" tcp ||
        die "TCP 端口已占用"

    sni="$(ask_domain 'Reality SNI' 'www.apple.com')"

    shortid="$(random_shortid)"

    read -r -p "自定义 Short ID？[y/N]：" answer

    if [[ "$answer" =~ ^[Yy]$ ]]; then
        while true; do
            read -r -p "输入 Short ID（2-16 位偶数十六进制）：" shortid

            [[ "$shortid" =~ ^([0-9a-fA-F]{2}){1,8}$ ]] &&
                break

            warn "Short ID 格式无效"
        done
    fi

    read -r -p "Flow [默认 xtls-rprx-vision]：" flow
    flow="${flow:-xtls-rprx-vision}"

    [[ "$flow" == "xtls-rprx-vision" ]] ||
        die "仅支持 xtls-rprx-vision"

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
          users: [{
            uuid: $uuid,
            flow: $flow
          }],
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
PrivateKey：保存在服务器配置文件
连接链接：
${link}
"

    echo
    echo "========== Reality 客户端 =========="
    echo "地址：${ip}"
    echo "端口：${port}"
    echo "UUID：${uuid}"
    echo "Flow：${flow}"
    echo "SNI：${sni}"
    echo "PublicKey：${REALITY_PUBLIC_KEY}"
    echo "ShortID：${shortid}"
    echo "链接："
    echo "$link"

    success "Reality 部署完成"
}

# ==============================================================
# 17. VLESS + WS + TLS
# ==============================================================

add_vless_ws_tls() {
    info "部署 VLESS + WS + TLS"

    local port domain path uuid tag ip inbound link

    port="$(ask_port 'VLESS WS TLS TCP 端口' 8443)"

    check_port_available "$port" tcp ||
        die "TCP 端口已占用"

    domain="$(ask_domain 'TLS 域名' 'example.com')"
    path="$(ask_ws_path)"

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
          users: [{uuid: $uuid}],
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
协议：VLESS + WS + TLS
域名：${domain}
端口：${port}
UUID：${uuid}
WS Path：${path}
连接链接：
${link}
"

    echo "$link"
    success "VLESS WS TLS 部署完成"
}

# ==============================================================
# 18. VMess TCP
# ==============================================================

add_vmess() {
    info "部署 VMess TCP"

    local port uuid tag ip inbound

    port="$(ask_port 'VMess TCP 端口' 10086)"

    check_port_available "$port" tcp ||
        die "TCP 端口已占用"

    uuid="$(random_uuid)"
    tag="vmess-tcp-${port}"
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
          users: [{
            uuid: $uuid,
            alter_id: 0
          }]
        }'
    )"

    append_inbound "$inbound" "$tag"

    open_firewall_port "$port" tcp
    restart_service

    local vmess_json vmess_link

    vmess_json="$(
        jq -n \
        --arg address "$ip" \
        --arg uuid "$uuid" \
        --argjson port "$port" '
        {
          v: "2",
          ps: "VMess-TCP",
          add: $address,
          port: ($port|tostring),
          id: $uuid,
          aid: "0",
          scy: "auto",
          net: "tcp",
          type: "none",
          host: "",
          path: "",
          tls: ""
        }'
    )"

    vmess_link="vmess://$(printf '%s' "$vmess_json" | base64 -w 0)"

    save_client_info "
协议：VMess TCP
地址：${ip}
端口：${port}
UUID：${uuid}
Alter ID：0
连接链接：
${vmess_link}
注意：此模式未启用 TLS。
"

    echo "$vmess_link"
    success "VMess TCP 部署完成"
}

# ==============================================================
# 19. Trojan + TLS
# ==============================================================

add_trojan() {
    info "部署 Trojan + TLS"

    local port domain password tag inbound link

    port="$(ask_port 'Trojan TCP 端口' 8444)"

    check_port_available "$port" tcp ||
        die "TCP 端口已占用"

    domain="$(ask_domain 'Trojan 域名' 'example.com')"

    ask_tls_cert

    password="$(random_password)"
    tag="trojan-${port}"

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
          users: [{password: $password}],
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

    link="trojan://${password}@${domain}:${port}?security=tls&sni=${domain}#Trojan"

    save_client_info "
协议：Trojan + TLS
域名：${domain}
端口：${port}
密码：${password}
连接链接：
${link}
"

    echo "$link"
    success "Trojan 部署完成"
}

# ==============================================================
# 20. Shadowsocks
# ==============================================================

add_shadowsocks() {
    info "部署 Shadowsocks"

    local port method password tag inbound ip link

    port="$(ask_port 'Shadowsocks TCP 端口' 8388)"

    check_port_available "$port" tcp ||
        die "TCP 端口已占用"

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
            die "无效选项"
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

    link="ss://$(printf '%s' "${method}:${password}" | base64 -w 0)@${ip}:${port}#Shadowsocks"

    save_client_info "
协议：Shadowsocks
地址：${ip}
端口：${port}
加密方式：${method}
密码：${password}
连接链接：
${link}
"

    echo "$link"
    success "Shadowsocks 部署完成"
}

# ==============================================================
# 21. Hysteria2
# ==============================================================

add_hysteria2() {
    info "部署 Hysteria2"

    local port domain password tag inbound link

    port="$(ask_port 'Hysteria2 UDP 端口' 8445)"

    check_port_available "$port" udp ||
        die "UDP 端口已占用"

    domain="$(ask_domain 'Hysteria2 域名' 'example.com')"

    ask_tls_cert

    password="$(random_password)"
    tag="hysteria2-${port}"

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
          users: [{password: $password}],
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

    link="hysteria2://${password}@${domain}:${port}/?sni=${domain}#Hysteria2"

    save_client_info "
协议：Hysteria2
域名：${domain}
UDP 端口：${port}
密码：${password}
连接链接：
${link}
"

    echo "$link"
    success "Hysteria2 部署完成"
}

# ==============================================================
# 22. SOCKS5
# ==============================================================

add_socks() {
    info "部署 SOCKS5"

    local port tag inbound auth username password ip

    port="$(ask_port 'SOCKS5 TCP 端口' 1080)"

    check_port_available "$port" tcp ||
        die "TCP 端口已占用"

    echo "认证模式："
    echo "1. 无认证"
    echo "2. 用户名 + 密码"

    read -r -p "请选择 [默认 1]：" auth
    auth="${auth:-1}"

    case "$auth" in
        1)
            inbound="$(
                jq -n --argjson port "$port" '
                {
                  type: "socks",
                  tag: ("socks-" + ($port|tostring)),
                  listen: "::",
                  listen_port: $port,
                  users: []
                }'
            )"
            username=""
            password=""
            ;;
        2)
            read -r -p "请输入用户名：" username

            valid_username "$username" ||
                die "用户名格式无效"

            password="$(random_password)"

            inbound="$(
                jq -n \
                --arg username "$username" \
                --arg password "$password" \
                --argjson port "$port" '
                {
                  type: "socks",
                  tag: ("socks-" + ($port|tostring)),
                  listen: "::",
                  listen_port: $port,
                  users: [{
                    username: $username,
                    password: $password
                  }]
                }'
            )"
            ;;
        *)
            die "认证模式无效"
            ;;
    esac

    tag="socks-${port}"

    append_inbound "$inbound" "$tag"

    open_firewall_port "$port" tcp
    restart_service

    ip="$(get_public_ip)"

    save_client_info "
协议：SOCKS5
地址：${ip}
端口：${port}
认证模式：$([[ -n "$username" ]] && echo "用户名密码" || echo "无认证")
用户名：${username:-无}
密码：${password:-无}
客户端类型：SOCKS5
"

    echo
    echo "========== SOCKS5 客户端 =========="
    echo "服务器：${ip}"
    echo "端口：${port}"
    echo "用户名：${username:-无认证}"
    echo "密码：${password:-无认证}"

    success "SOCKS5 部署完成"
}

# ==============================================================
# 23. HTTP 代理
# ==============================================================

add_http() {
    info "部署 HTTP 代理"

    local port auth username password tag inbound ip

    port="$(ask_port 'HTTP TCP 端口' 8080)"

    check_port_available "$port" tcp ||
        die "TCP 端口已占用"

    echo "认证模式："
    echo "1. 无认证"
    echo "2. 用户名 + 密码"

    read -r -p "请选择 [默认 1]：" auth
    auth="${auth:-1}"

    case "$auth" in
        1)
            username=""
            password=""

            inbound="$(
                jq -n --argjson port "$port" '
                {
                  type: "http",
                  tag: ("http-" + ($port|tostring)),
                  listen: "::",
                  listen_port: $port,
                  users: []
                }'
            )"
            ;;
        2)
            read -r -p "请输入用户名：" username

            valid_username "$username" ||
                die "用户名格式无效"

            password="$(random_password)"

            inbound="$(
                jq -n \
                --arg username "$username" \
                --arg password "$password" \
                --argjson port "$port" '
                {
                  type: "http",
                  tag: ("http-" + ($port|tostring)),
                  listen: "::",
                  listen_port: $port,
                  users: [{
                    username: $username,
                    password: $password
                  }]
                }'
            )"
            ;;
        *)
            die "认证模式无效"
            ;;
    esac

    tag="http-${port}"

    append_inbound "$inbound" "$tag"

    open_firewall_port "$port" tcp
    restart_service

    ip="$(get_public_ip)"

    save_client_info "
协议：HTTP 代理
地址：${ip}
端口：${port}
认证模式：$([[ -n "$username" ]] && echo "用户名密码" || echo "无认证")
用户名：${username:-无}
密码：${password:-无}
"

    echo
    echo "========== HTTP 代理客户端 =========="
    echo "服务器：${ip}"
    echo "端口：${port}"
    echo "用户名：${username:-无认证}"
    echo "密码：${password:-无认证}"

    success "HTTP 代理部署完成"
}

# ==============================================================
# 24. Mixed 混合入站
# ==============================================================

add_mixed() {
    info "部署 Mixed 混合代理"

    local port auth username password tag inbound ip

    port="$(ask_port 'Mixed TCP 端口' 2080)"

    check_port_available "$port" tcp ||
        die "TCP 端口已占用"

    echo "认证模式："
    echo "1. 无认证"
    echo "2. 用户名 + 密码"

    read -r -p "请选择 [默认 1]：" auth
    auth="${auth:-1}"

    case "$auth" in
        1)
            username=""
            password=""

            inbound="$(
                jq -n --argjson port "$port" '
                {
                  type: "mixed",
                  tag: ("mixed-" + ($port|tostring)),
                  listen: "::",
                  listen_port: $port,
                  users: []
                }'
            )"
            ;;
        2)
            read -r -p "请输入用户名：" username

            valid_username "$username" ||
                die "用户名格式无效"

            password="$(random_password)"

            inbound="$(
                jq -n \
                --arg username "$username" \
                --arg password "$password" \
                --argjson port "$port" '
                {
                  type: "mixed",
                  tag: ("mixed-" + ($port|tostring)),
                  listen: "::",
                  listen_port: $port,
                  users: [{
                    username: $username,
                    password: $password
                  }]
                }'
            )"
            ;;
        *)
            die "认证模式无效"
            ;;
    esac

    tag="mixed-${port}"

    append_inbound "$inbound" "$tag"

    open_firewall_port "$port" tcp
    restart_service

    ip="$(get_public_ip)"

    save_client_info "
协议：Mixed
地址：${ip}
端口：${port}
支持：SOCKS4 / SOCKS4a / SOCKS5 / HTTP
认证模式：$([[ -n "$username" ]] && echo "用户名密码" || echo "无认证")
用户名：${username:-无}
密码：${password:-无}
"

    echo
    echo "========== Mixed 客户端 =========="
    echo "服务器：${ip}"
    echo "端口：${port}"
    echo "支持协议：SOCKS5 / HTTP"
    echo "用户名：${username:-无认证}"
    echo "密码：${password:-无认证}"

    success "Mixed 部署完成"
}

# ==============================================================
# 25. AnyTLS
# ==============================================================

add_anytls() {
    info "部署 AnyTLS"

    local port domain password tag inbound ip link

    # AnyTLS 从 sing-box 1.12.0 开始支持
    local version_output
    version_output="$("$BIN" version 2>/dev/null | head -n 1)"

    if ! [[ "$version_output" =~ 1\.(1[2-9]|[2-9][0-9])\. ]]; then
        die "AnyTLS 要求 sing-box 1.12.0 或更高版本"
    fi

    port="$(ask_port 'AnyTLS TCP 端口' 9443)"

    check_port_available "$port" tcp ||
        die "TCP 端口已占用"

    domain="$(ask_domain 'AnyTLS TLS 域名' 'example.com')"

    ask_tls_cert

    password="$(random_password)"
    tag="anytls-${port}"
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
          type: "anytls",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          users: [{
            name: "user",
            password: $password
          }],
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

    link="anytls://${password}@${domain}:${port}?sni=${domain}#AnyTLS"

    save_client_info "
协议：AnyTLS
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
tls.server_name: ${domain}
"

    echo
    echo "========== AnyTLS 客户端 =========="
    echo "服务器：${domain}"
    echo "端口：${port}"
    echo "密码：${password}"
    echo "TLS SNI：${domain}"
    echo "连接链接："
    echo "$link"

    success "AnyTLS 部署完成"
}

# ==============================================================
# 26. TUIC
# ==============================================================

add_tuic() {
    info "部署 TUIC"

    local port domain uuid password congestion tag inbound ip link

    port="$(ask_port 'TUIC UDP 端口' 8446)"

    check_port_available "$port" udp ||
        die "UDP 端口已占用"

    domain="$(ask_domain 'TUIC TLS 域名' 'example.com')"

    ask_tls_cert

    echo
    echo "TUIC 拥塞控制算法："
    echo "1. bbr（推荐）"
    echo "2. cubic"
    echo "3. new_reno"

    read -r -p "请选择 [默认 1]：" choice
    choice="${choice:-1}"

    case "$choice" in
        1) congestion="bbr" ;;
        2) congestion="cubic" ;;
        3) congestion="new_reno" ;;
        *) die "无效的拥塞控制算法" ;;
    esac

    uuid="$(random_uuid)"
    password="$(random_password)"
    tag="tuic-${port}"
    ip="$(get_public_ip)"

    inbound="$(
        jq -n \
        --arg tag "$tag" \
        --arg uuid "$uuid" \
        --arg password "$password" \
        --arg congestion "$congestion" \
        --arg cert "$TLS_CERT" \
        --arg key "$TLS_KEY" \
        --arg domain "$domain" \
        --argjson port "$port" '
        {
          type: "tuic",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          users: [{
            uuid: $uuid,
            password: $password
          }],
          congestion_control: $congestion,
          zero_rtt_handshake: false,
          tls: {
            enabled: true,
            server_name: $domain,
            alpn: ["h3"],
            certificate_path: $cert,
            key_path: $key
          }
        }'
    )"

    append_inbound "$inbound" "$tag"

    open_firewall_port "$port" udp
    restart_service

    link="tuic://${uuid}:${password}@${domain}:${port}?congestion_control=${congestion}&udp_relay_mode=native&alpn=h3&sni=${domain}#TUIC"

    save_client_info "
协议：TUIC
服务器：${domain}
IP：${ip}
UDP 端口：${port}
UUID：${uuid}
密码：${password}
拥塞控制：${congestion}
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
congestion_control: ${congestion}
udp_relay_mode: native
tls.server_name: ${domain}
tls.alpn: h3
zero_rtt_handshake: false
"

    echo
    echo "========== TUIC 客户端 =========="
    echo "服务器：${domain}"
    echo "UDP 端口：${port}"
    echo "UUID：${uuid}"
    echo "密码：${password}"
    echo "拥塞控制：${congestion}"
    echo "UDP Relay：native"
    echo "ALPN：h3"
    echo "TLS SNI：${domain}"
    echo "连接链接："
    echo "$link"

    success "TUIC 部署完成"
}

# ==============================================================
# 27. VMess + WebSocket + TLS
# ==============================================================

add_vmess_ws_tls() {
    info "部署 VMess + WS + TLS"

    local port domain path uuid tag inbound ip
    local vmess_json vmess_link

    port="$(ask_port 'VMess WS TLS TCP 端口' 8447)"

    check_port_available "$port" tcp ||
        die "TCP 端口已占用"

    domain="$(ask_domain 'VMess TLS 域名' 'example.com')"
    path="$(ask_ws_path)"

    ask_tls_cert

    uuid="$(random_uuid)"
    tag="vmess-ws-${port}"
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
          type: "vmess",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          users: [{
            uuid: $uuid,
            alter_id: 0
          }],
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

    vmess_json="$(
        jq -n \
        --arg address "$domain" \
        --arg uuid "$uuid" \
        --arg path "$path" \
        --argjson port "$port" '
        {
          v: "2",
          ps: "VMess-WS-TLS",
          add: $address,
          port: ($port|tostring),
          id: $uuid,
          aid: "0",
          scy: "auto",
          net: "ws",
          type: "none",
          host: $address,
          path: $path,
          tls: "tls",
          sni: $address,
          alpn: ""
        }'
    )"

    vmess_link="vmess://$(printf '%s' "$vmess_json" | base64 -w 0)"

    save_client_info "
协议：VMess + WebSocket + TLS
域名：${domain}
端口：${port}
UUID：${uuid}
Alter ID：0
WS Path：${path}
TLS SNI：${domain}
连接链接：
${vmess_link}
"

    echo
    echo "========== VMess WS TLS =========="
    echo "域名：${domain}"
    echo "端口：${port}"
    echo "UUID：${uuid}"
    echo "WS Path：${path}"
    echo "TLS SNI：${domain}"
    echo "连接链接："
    echo "$vmess_link"

    success "VMess WS TLS 部署完成"
}

# ==============================================================
# 28. 多协议菜单
# ==============================================================

add_protocol_menu() {
    check_installed || return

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
        [[ "$item" =~ ^([1-9]|1[0-2])$ ]] ||
            die "无效协议编号：${item}"

        seen["$item"]=1
    done

    for item in $(seq 1 12); do
        [[ -n "${seen[$item]:-}" ]] || continue

        case "$item" in
            1)  add_vless_reality ;;
            2)  add_vless_ws_tls ;;
            3)  add_vmess ;;
            4)  add_trojan ;;
            5)  add_shadowsocks ;;
            6)  add_hysteria2 ;;
            7)  add_socks ;;
            8)  add_http ;;
            9)  add_mixed ;;
            10) add_anytls ;;
            11) add_tuic ;;
            12) add_vmess_ws_tls ;;
        esac
    done

    success "所选协议部署流程结束"
}

# ==============================================================
# 29. 运行状态
# ==============================================================

show_status() {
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

    if [[ -x "$BIN" ]]; then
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

# ==============================================================
# 30. 服务管理
# ==============================================================

manage_service() {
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

# ==============================================================
# 31. 客户端配置
# ==============================================================

show_client_info() {
    echo
    echo "========== 客户端配置 =========="

    if [[ -f "$CLIENT_FILE" ]]; then
        cat "$CLIENT_FILE"
    else
        warn "尚无客户端配置"
    fi

    echo
    echo "主配置：${CONFIG_FILE}"
    echo "客户端配置：${CLIENT_FILE}"
    echo "备份目录：${BACKUP_DIR}"

    pause
}

# ==============================================================
# 32. 配置文件检查菜单
# ==============================================================

check_config_menu() {
    check_installed || return

    validate_config
    pause
}

# ==============================================================
# 33. 卸载
# ==============================================================

uninstall_singbox() {
    echo
    warn "即将卸载 sing-box"
    echo "配置文件、客户端信息、备份目录默认保留。"

    read -r -p "确认卸载？请输入 YES：" answer

    [[ "$answer" == "YES" ]] || {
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

# ==============================================================
# 34. 主菜单
# ==============================================================

main_menu() {
    check_root
    check_system

    while true; do
        clear || true

        echo -e "${CYAN}"
        echo "=================================================="
        echo "       sing-box 多协议交互式管理工具 v${VERSION}"
        echo "=================================================="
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
        echo "2. 添加入站协议（12 种协议，可多选）"
        echo "3. 查看运行状态"
        echo "4. 服务管理（启动 / 停止 / 重启）"
        echo "5. 查看客户端配置"
        echo "6. 卸载 sing-box"
        echo "7. 检查配置文件"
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
            7)
                check_config_menu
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

# ==============================================================
# 35. 程序入口
# ==============================================================

main_menu
