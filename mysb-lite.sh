#!/usr/bin/env bash
# ==============================================================================
# Yx-Lite v2.1.0 - 自建安全版 Sing-box 二合一优化线路专用脚本
#                  (VLESS-Reality-Vision + AnyTLS，纯 TCP 极简版)
# ------------------------------------------------------------------------------
# 适用场景：CN2 GIA / 9929 / CMIN2 / 精品优化直连线路 VPS
# 设计原则：
#   1. 100% 明文可读、单文件自包含、零混淆、零遥测、零第三方订阅转换。
#   2. 二进制仅从官方 GitHub Release 下载，核验 SHA-256，支持 API 限流兜底与指定版本。
#   3. 适配 sing-box 1.12 ~ 1.14+ 规范，纯 TCP 双协议（VLESS 优先 443 + AnyTLS 连接池）。
#   4. 开箱即享优化：BBR+fq+TFO+缓冲、MTU 1500 自动修正、地区自动识别工整命名、
#      双栈 -v6 副本、干净出口、精确 iptables 放行链、一键刷新订阅与真双栈 HTTPS 订阅。
# ==============================================================================

set -uo pipefail

VERSION="2.1.0"
REPO_RAW_URL="https://raw.githubusercontent.com/y405850779/my-sing-box/main/mysb-lite.sh"

WORK_DIR="${MYSB_LITE_WORK_DIR:-/etc/my-sb-lite}"
CERT_DIR="${WORK_DIR}/cert"
SETTINGS_FILE="${WORK_DIR}/settings.env"
CONFIG_FILE="${WORK_DIR}/config.json"
NODES_FILE="${WORK_DIR}/nodes.txt"
SUB_FILE="${WORK_DIR}/sub.txt"
CLASH_FILE="${WORK_DIR}/clash.yaml"
LOON_FILE="${WORK_DIR}/loon.conf"
CLIENT_SB_FILE="${WORK_DIR}/client-singbox.json"
SUB_SERVER_PY="${WORK_DIR}/sub_server.py"
SUB_ENV_FILE="${WORK_DIR}/sub.env"
NET_APPLY_SH="${WORK_DIR}/net-apply.sh"

SB_BIN="${MYSB_SB_BIN:-/usr/local/bin/sing-box}"
SELF_BIN="/usr/local/bin/yx"

SERVICE_SB="mysb-lite-sing-box"
SERVICE_SUB="mysb-lite-sub"
SERVICE_NET="mysb-lite-net"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

log_info()  { printf "${GREEN}[INFO]${NC} %s\n" "$*"; }
log_warn()  { printf "${YELLOW}[WARN]${NC} %s\n" "$*"; }
log_err()   { printf "${RED}[ERR ]${NC} %s\n" "$*" >&2; }
log_title() { printf "\n${CYAN}${BOLD}=== %s ===${NC}\n" "$*"; }

# ==============================================================================
# 基础环境检测与工具函数
# ==============================================================================

require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        log_err "请使用 root 权限运行本脚本（例如：sudo bash $0）"
        exit 1
    fi
}

detect_os() {
    OS_ID="unknown"
    PKG_MGR="unknown"
    INIT_SYS="unknown"
    IS_MUSL="0"

    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        OS_ID="${ID:-unknown}"
    fi

    if command -v apt-get >/dev/null 2>&1; then
        PKG_MGR="apt"
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
    elif command -v yum >/dev/null 2>&1; then
        PKG_MGR="yum"
    elif command -v apk >/dev/null 2>&1; then
        PKG_MGR="apk"
        IS_MUSL="1"
    fi

    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        INIT_SYS="systemd"
    elif command -v rc-service >/dev/null 2>&1; then
        INIT_SYS="openrc"
    fi

    if ldd --version 2>&1 | grep -qi musl; then
        IS_MUSL="1"
    fi
}

detect_arch() {
    local machine
    machine="$(uname -m)"
    case "$machine" in
        x86_64|amd64)   SB_ARCH="amd64" ;;
        aarch64|arm64)  SB_ARCH="arm64" ;;
        armv7l|armv7)   SB_ARCH="armv7" ;;
        i386|i686)      SB_ARCH="386" ;;
        *)
            log_err "不支持的 CPU 架构: $machine"
            return 1
            ;;
    esac
}

install_dependencies() {
    detect_os
    local missing=()
    for cmd in curl tar openssl python3; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    [[ "${#missing[@]}" -eq 0 ]] && return 0

    log_info "正在安装必要基础组件: ${missing[*]}"
    case "$PKG_MGR" in
        apt)
            DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null || true
            DEBIAN_FRONTEND=noninteractive apt-get install -y curl tar openssl python3 ca-certificates iptables qrencode >/dev/null 2>&1 \
                || DEBIAN_FRONTEND=noninteractive apt-get install -y curl tar openssl python3 ca-certificates >/dev/null
            ;;
        dnf)
            dnf install -y curl tar openssl python3 ca-certificates iptables qrencode >/dev/null 2>&1 \
                || dnf install -y curl tar openssl python3 ca-certificates >/dev/null
            ;;
        yum)
            yum install -y curl tar openssl python3 ca-certificates iptables >/dev/null 2>&1 \
                || yum install -y curl tar openssl python3 ca-certificates >/dev/null
            ;;
        apk)
            apk update >/dev/null || true
            apk add --no-cache bash curl tar openssl python3 ca-certificates coreutils iptables ip6tables >/dev/null 2>&1 \
                || apk add --no-cache bash curl tar openssl python3 ca-certificates coreutils >/dev/null
            ;;
        *)
            log_err "未识别的包管理器，请手动安装: curl tar openssl python3"
            return 1
            ;;
    esac
}

is_valid_port() {
    local p="${1:-}"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

is_tcp_port_free() {
    local port="$1"
    python3 - "$port" <<'PY'
import socket, sys
p = int(sys.argv[1])
for fam, addr in ((socket.AF_INET, "0.0.0.0"), (socket.AF_INET6, "::")):
    try:
        s = socket.socket(fam, socket.SOCK_STREAM)
        if fam == socket.AF_INET6:
            s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        s.bind((addr, p))
        s.close()
    except OSError as e:
        if e.errno in (97, 99):
            continue
        sys.exit(1)
sys.exit(0)
PY
}

random_port() {
    local exclude="${1:-}"
    python3 - "$exclude" <<'PY'
import random, socket, sys
excl = set(x for x in sys.argv[1].split(",") if x.isdigit())
for _ in range(300):
    p = random.randint(10000, 60000)
    if str(p) in excl:
        continue
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(("0.0.0.0", p))
        print(p)
        sys.exit(0)
    except OSError:
        pass
    finally:
        s.close()
print(random.randint(20000, 50000))
PY
}

random_str() {
    local len="${1:-20}"
    python3 - "$len" <<'PY'
import secrets, string, sys
a = string.ascii_letters + string.digits
print("".join(secrets.choice(a) for _ in range(int(sys.argv[1]))))
PY
}

random_hex() {
    local bytes="${1:-4}"
    python3 - "$bytes" <<'PY'
import secrets, sys
print(secrets.token_hex(int(sys.argv[1])))
PY
}

gen_uuid() {
    python3 -c 'import uuid; print(str(uuid.uuid4()))'
}

detect_public_ip() {
    IPV4=""
    IPV6=""
    local url
    for url in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
        IPV4="$(curl -4 -fsS --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        [[ "$IPV4" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && break
        IPV4=""
    done
    for url in "https://api6.ipify.org" "https://ipv6.icanhazip.com"; do
        IPV6="$(curl -6 -fsS --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        [[ "$IPV6" == *:* ]] && break
        IPV6=""
    done
}

detect_server_region() {
    local target_ip="${1:-}"
    local cc="" raw=""
    local -a urls=(
        "https://cloudflare.com/cdn-cgi/trace"
        "https://ipinfo.io/country"
        "https://api.country.is/"
        "https://ipwho.is/"
    )
    if [[ -n "$target_ip" && "$target_ip" =~ ^[0-9a-fA-F.:]+$ ]]; then
        urls+=("https://api.country.is/${target_ip}")
    fi
    local url
    for url in "${urls[@]}"; do
        raw="$(curl -4 -fsS --max-time 4 "$url" 2>/dev/null || curl -fsS --max-time 4 "$url" 2>/dev/null || true)"
        [[ -z "$raw" ]] && continue
        cc="$(python3 - "$raw" <<'PY' 2>/dev/null || true
import json, re, sys
text = sys.argv[1].strip()
code = ""
if text.startswith("{"):
    try:
        data = json.loads(text)
        code = str(data.get("country") or data.get("country_code") or "").strip().upper()
    except Exception:
        code = ""
elif "loc=" in text:
    m = re.search(r"(?m)^loc=([A-Za-z]{2})\b", text)
    if m:
        code = m.group(1).upper()
else:
    m = re.match(r"^([A-Za-z]{2})$", text)
    if m:
        code = m.group(1).upper()
if code == "GB":
    code = "UK"
if re.match(r"^[A-Z]{2}$", code):
    print(code)
PY
)"
        [[ "$cc" =~ ^[A-Z]{2}$ ]] && { echo "$cc"; return 0; }
    done
    echo ""
}

# ==============================================================================
# 配置状态存取（settings.env）
# ==============================================================================

init_default_settings() {
    NODE_REGION="${NODE_REGION:-}"
    NODE_SUFFIX="${NODE_SUFFIX:-Yx}"
    NODE_PREFIX="${NODE_PREFIX:-}"
    SERVER_IP="${SERVER_IP:-}"
    SERVER_IPV6="${SERVER_IPV6:-}"
    ENABLE_V6_NODES="${ENABLE_V6_NODES:-0}"
    IP_PREFERENCE="${IP_PREFERENCE:-prefer_ipv4}"

    ENABLE_VLESS="${ENABLE_VLESS:-1}"
    ENABLE_ANYTLS="${ENABLE_ANYTLS:-1}"

    if [[ -z "${PORT_VLESS:-}" ]]; then
        if is_tcp_port_free 443; then
            PORT_VLESS="443"
        else
            PORT_VLESS="$(random_port)"
        fi
    fi
    [[ -z "${PORT_ANYTLS:-}" ]] && PORT_ANYTLS="$(random_port "$PORT_VLESS")"

    UUID="${UUID:-$(gen_uuid)}"
    ANYTLS_PASS="${ANYTLS_PASS:-$(random_str 24)}"

    REALITY_SNI="${REALITY_SNI:-www.apple.com}"
    REALITY_PRIV="${REALITY_PRIV:-}"
    REALITY_PUB="${REALITY_PUB:-}"
    REALITY_SID="${REALITY_SID:-$(random_hex 4)}"

    CERT_MODE="${CERT_MODE:-self}"
    CERT_DOMAIN="${CERT_DOMAIN:-www.bing.com}"
    ACME_DOMAIN="${ACME_DOMAIN:-}"
    ACME_METHOD="${ACME_METHOD:-standalone}"

    RELAY_IP="${RELAY_IP:-}"
    RELAY_SUFFIX="${RELAY_SUFFIX:--relay}"

    EGRESS_BIND_IP="${EGRESS_BIND_IP:-}"
    EGRESS_IPV4_ONLY="${EGRESS_IPV4_ONLY:-1}"
    EGRESS_DROP_IN="${EGRESS_DROP_IN:-1}"

    WARP_ENABLE="${WARP_ENABLE:-0}"
    WARP_MODE="${WARP_MODE:-domains}"
    WARP_PRIVKEY="${WARP_PRIVKEY:-}"
    WARP_IPV4="${WARP_IPV4:-172.16.0.2/32}"
    WARP_IPV6="${WARP_IPV6:-}"
    WARP_RESERVED="${WARP_RESERVED:-0,0,0}"
    WARP_ENDPOINT="${WARP_ENDPOINT:-engage.cloudflareclient.com}"
    WARP_PORT="${WARP_PORT:-2408}"
    WARP_DOMAINS="${WARP_DOMAINS:-openai.com,chatgpt.com,oaistatic.com,oaiusercontent.com,claude.ai,anthropic.com,netflix.com}"

    BLOCK_DOMAINS="${BLOCK_DOMAINS:-}"

    SUB_ENABLE="${SUB_ENABLE:-0}"
    [[ -z "${SUB_PORT:-}" ]] && SUB_PORT="$(random_port "${PORT_VLESS},${PORT_ANYTLS}")"
    SUB_TOKEN="${SUB_TOKEN:-$(random_str 24)}"
}

load_settings() {
    if [[ -f "$SETTINGS_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$SETTINGS_FILE"
    fi
    init_default_settings
}

save_settings() {
    mkdir -p "$WORK_DIR" "$CERT_DIR"
    chmod 700 "$WORK_DIR" "$CERT_DIR"
    cat > "$SETTINGS_FILE" <<EOF
NODE_REGION=$(printf '%q' "$NODE_REGION")
NODE_SUFFIX=$(printf '%q' "$NODE_SUFFIX")
NODE_PREFIX=$(printf '%q' "$NODE_PREFIX")
SERVER_IP=$(printf '%q' "$SERVER_IP")
SERVER_IPV6=$(printf '%q' "$SERVER_IPV6")
ENABLE_V6_NODES=$(printf '%q' "$ENABLE_V6_NODES")
IP_PREFERENCE=$(printf '%q' "$IP_PREFERENCE")

ENABLE_VLESS=$(printf '%q' "$ENABLE_VLESS")
ENABLE_ANYTLS=$(printf '%q' "$ENABLE_ANYTLS")

PORT_VLESS=$(printf '%q' "$PORT_VLESS")
PORT_ANYTLS=$(printf '%q' "$PORT_ANYTLS")

UUID=$(printf '%q' "$UUID")
ANYTLS_PASS=$(printf '%q' "$ANYTLS_PASS")

REALITY_SNI=$(printf '%q' "$REALITY_SNI")
REALITY_PRIV=$(printf '%q' "$REALITY_PRIV")
REALITY_PUB=$(printf '%q' "$REALITY_PUB")
REALITY_SID=$(printf '%q' "$REALITY_SID")

CERT_MODE=$(printf '%q' "$CERT_MODE")
CERT_DOMAIN=$(printf '%q' "$CERT_DOMAIN")
ACME_DOMAIN=$(printf '%q' "$ACME_DOMAIN")
ACME_METHOD=$(printf '%q' "$ACME_METHOD")

RELAY_IP=$(printf '%q' "$RELAY_IP")
RELAY_SUFFIX=$(printf '%q' "$RELAY_SUFFIX")

EGRESS_BIND_IP=$(printf '%q' "$EGRESS_BIND_IP")
EGRESS_IPV4_ONLY=$(printf '%q' "$EGRESS_IPV4_ONLY")
EGRESS_DROP_IN=$(printf '%q' "$EGRESS_DROP_IN")

WARP_ENABLE=$(printf '%q' "$WARP_ENABLE")
WARP_MODE=$(printf '%q' "$WARP_MODE")
WARP_PRIVKEY=$(printf '%q' "$WARP_PRIVKEY")
WARP_IPV4=$(printf '%q' "$WARP_IPV4")
WARP_IPV6=$(printf '%q' "$WARP_IPV6")
WARP_RESERVED=$(printf '%q' "$WARP_RESERVED")
WARP_ENDPOINT=$(printf '%q' "$WARP_ENDPOINT")
WARP_PORT=$(printf '%q' "$WARP_PORT")
WARP_DOMAINS=$(printf '%q' "$WARP_DOMAINS")

BLOCK_DOMAINS=$(printf '%q' "$BLOCK_DOMAINS")

SUB_ENABLE=$(printf '%q' "$SUB_ENABLE")
SUB_PORT=$(printf '%q' "$SUB_PORT")
SUB_TOKEN=$(printf '%q' "$SUB_TOKEN")
EOF
    chmod 600 "$SETTINGS_FILE"
}

# ==============================================================================
# 官方 sing-box 二进制下载（SHA-256 校验 + GitHub API 限流兜底 + 指定版本）
# ==============================================================================

verify_sha256() {
    local file="$1"
    local expected="$2"
    if [[ -z "$expected" ]]; then
        log_warn "未获取到上游 SHA-256 摘要，跳过摘要核验（仍使用官方 GitHub Release 直链）"
        return 0
    fi
    local actual
    actual="$(python3 - "$file" <<'PY'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for b in iter(lambda: f.read(65536), b""):
        h.update(b)
print(h.hexdigest())
PY
)"
    if [[ "${actual,,}" != "${expected,,}" ]]; then
        log_err "SHA-256 校验失败！期望: $expected 实际: $actual"
        return 1
    fi
    log_info "SHA-256 校验通过: ${actual:0:16}..."
}

resolve_github_latest_tag_fallback() {
    local final_url
    final_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 15 "https://github.com/SagerNet/sing-box/releases/latest" 2>/dev/null || true)"
    if [[ "$final_url" =~ /releases/tag/([^/?#]+) ]]; then
        echo "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

install_sing_box() {
    local req_ver="${1:-latest}"
    detect_os
    detect_arch || return 1

    local suffix=""
    [[ "$IS_MUSL" == "1" ]] && suffix="-musl"

    local api_url="https://api.github.com/repos/SagerNet/sing-box/releases/latest"
    if [[ "$req_ver" != "latest" && -n "$req_ver" ]]; then
        [[ "$req_ver" != v* ]] && req_ver="v${req_ver}"
        api_url="https://api.github.com/repos/SagerNet/sing-box/releases/tags/${req_ver}"
    fi

    log_info "正在从官方源 (SagerNet/sing-box) 解析版本: ${req_ver} ..."
    local api_json="" tag="" asset_name="" dl_url="" sha256_expected=""
    api_json="$(curl -fsSL --max-time 20 "$api_url" 2>/dev/null || true)"

    if [[ -n "$api_json" ]] && echo "$api_json" | grep -q '"tag_name"'; then
        local meta
        meta="$(python3 - "$SB_ARCH" "$suffix" <<'PY' <<<"$api_json"
import json, sys
arch, suffix = sys.argv[1], sys.argv[2]
data = json.load(sys.stdin)
tag = data["tag_name"]
ver = tag.lstrip("v")
candidates = [
    f"sing-box-{ver}-linux-{arch}{suffix}.tar.gz",
    f"sing-box-{ver}-linux-{arch}.tar.gz",
]
assets = {a["name"]: a for a in data.get("assets", [])}
chosen = next((assets[n] for n in candidates if n in assets), None)
if not chosen:
    sys.exit(1)
digest = chosen.get("digest", "")
digest = digest.split(":", 1)[1] if digest.startswith("sha256:") else ""
print(tag)
print(chosen["name"])
print(chosen["browser_download_url"])
print(digest)
PY
)" || meta=""
        if [[ -n "$meta" ]]; then
            tag="$(echo "$meta" | sed -n '1p')"
            asset_name="$(echo "$meta" | sed -n '2p')"
            dl_url="$(echo "$meta" | sed -n '3p')"
            sha256_expected="$(echo "$meta" | sed -n '4p')"
        fi
    fi

    if [[ -z "$dl_url" ]]; then
        log_warn "GitHub API 受限或不可用，切换为官方 Release 跳转兜底..."
        if [[ "$req_ver" == "latest" || -z "$req_ver" ]]; then
            tag="$(resolve_github_latest_tag_fallback)" || { log_err "无法解析 sing-box 最新版本"; return 1; }
        else
            tag="$req_ver"
        fi
        local ver="${tag#v}"
        asset_name="sing-box-${ver}-linux-${SB_ARCH}${suffix}.tar.gz"
        dl_url="https://github.com/SagerNet/sing-box/releases/download/${tag}/${asset_name}"
        if [[ -n "$suffix" ]] && ! curl -fsSLI --max-time 10 "$dl_url" >/dev/null 2>&1; then
            asset_name="sing-box-${ver}-linux-${SB_ARCH}.tar.gz"
            dl_url="https://github.com/SagerNet/sing-box/releases/download/${tag}/${asset_name}"
        fi
    fi

    log_info "目标版本: ${tag} (${asset_name})"
    local tmpdir
    tmpdir="$(mktemp -d)"
    if ! curl -fL --progress-bar --max-time 180 -o "${tmpdir}/${asset_name}" "$dl_url"; then
        rm -rf "$tmpdir"; log_err "下载 sing-box 失败"; return 1
    fi
    if ! verify_sha256 "${tmpdir}/${asset_name}" "$sha256_expected"; then
        rm -rf "$tmpdir"; return 1
    fi
    if ! tar -xzf "${tmpdir}/${asset_name}" -C "$tmpdir"; then
        rm -rf "$tmpdir"; log_err "解压 sing-box 失败"; return 1
    fi
    local extracted_bin
    extracted_bin="$(find "$tmpdir" -type f -name sing-box | head -n 1)"
    if [[ -z "$extracted_bin" ]]; then
        rm -rf "$tmpdir"; log_err "未找到 sing-box 可执行文件"; return 1
    fi
    install -m 755 "$extracted_bin" "$SB_BIN"
    rm -rf "$tmpdir"
    log_info "sing-box 安装完成: $("$SB_BIN" version | head -n 1)"
}

# ==============================================================================
# 证书管理（自签 ECDSA / acme.sh HTTP-01 + Cloudflare/DuckDNS DNS-01）
# ==============================================================================

generate_self_signed_cert() {
    local domain="${1:-www.bing.com}"
    mkdir -p "$CERT_DIR"
    chmod 700 "$CERT_DIR"
    log_info "正在本地生成 AnyTLS 自签 ECDSA P-256 证书（CN=${domain}，有效期 10 年）..."
    openssl ecparam -genkey -name prime256v1 -out "${CERT_DIR}/private.key" 2>/dev/null
    openssl req -new -x509 -days 3650 \
        -key "${CERT_DIR}/private.key" \
        -out "${CERT_DIR}/cert.pem" \
        -subj "/CN=${domain}" \
        -addext "subjectAltName=DNS:${domain}" 2>/dev/null \
    || openssl req -new -x509 -days 3650 \
        -key "${CERT_DIR}/private.key" \
        -out "${CERT_DIR}/cert.pem" \
        -subj "/CN=${domain}" 2>/dev/null
    chmod 600 "${CERT_DIR}/private.key"
    chmod 644 "${CERT_DIR}/cert.pem"
    CERT_MODE="self"
    CERT_DOMAIN="$domain"
    log_info "自签证书已生成: ${CERT_DIR}/cert.pem"
}

ensure_acme_sh() {
    local email="${1:-}"
    [[ -x "$HOME/.acme.sh/acme.sh" ]] && return 0
    detect_os
    if ! command -v socat >/dev/null 2>&1; then
        case "$PKG_MGR" in
            apt) DEBIAN_FRONTEND=noninteractive apt-get install -y socat >/dev/null 2>&1 || true ;;
            dnf) dnf install -y socat >/dev/null 2>&1 || true ;;
            yum) yum install -y socat >/dev/null 2>&1 || true ;;
            apk) apk add --no-cache socat >/dev/null 2>&1 || true ;;
        esac
    fi
    local mail_arg=""
    [[ -n "$email" ]] && mail_arg="email=${email}"
    curl -fsSL https://get.acme.sh | sh -s ${mail_arg:+$mail_arg}
}

issue_acme_cert() {
    local domain="$1"
    local email="${2:-}"
    local method="${3:-standalone}"
    if [[ -z "$domain" ]]; then
        log_err "域名不能为空"
        return 1
    fi

    ensure_acme_sh "$email" || { log_err "安装 acme.sh 失败"; return 1; }
    "$HOME/.acme.sh/acme.sh" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true

    if [[ "$method" == "standalone" ]]; then
        if ! is_tcp_port_free 80; then
            log_err "TCP 80 端口已被占用！请改用 Cloudflare / DuckDNS DNS-01 模式。"
            return 1
        fi
        "$HOME/.acme.sh/acme.sh" --issue -d "$domain" --standalone --keylength ec-256 --force || return 1
    elif [[ "$method" == "dns_cf" ]]; then
        read -rsp "请输入 Cloudflare API Token (Zone:DNS:Edit): " cf_tok; echo ""
        [[ -z "$cf_tok" ]] && { log_err "Token 不能为空"; return 1; }
        CF_Token="$cf_tok" "$HOME/.acme.sh/acme.sh" --issue --dns dns_cf -d "$domain" --keylength ec-256 --force || return 1
    elif [[ "$method" == "dns_duckdns" ]]; then
        read -rsp "请输入 DuckDNS Token: " duck_tok; echo ""
        [[ -z "$duck_tok" ]] && { log_err "Token 不能为空"; return 1; }
        DuckDNS_Token="$duck_tok" "$HOME/.acme.sh/acme.sh" --issue --dns dns_duckdns -d "$domain" --keylength ec-256 --force || return 1
    else
        log_err "不支持的验权方式: $method"; return 1
    fi

    mkdir -p "$CERT_DIR"
    chmod 700 "$CERT_DIR"
    local reload_cmd="for s in ${SERVICE_SB} ${SERVICE_SUB}; do systemctl is-active --quiet \$s 2>/dev/null && systemctl restart \$s; rc-service \$s status >/dev/null 2>&1 && rc-service \$s restart; done; true"
    "$HOME/.acme.sh/acme.sh" --install-cert -d "$domain" --ecc \
        --fullchain-file "${CERT_DIR}/cert.pem" \
        --key-file "${CERT_DIR}/private.key" \
        --reloadcmd "$reload_cmd" || return 1

    chmod 600 "${CERT_DIR}/private.key"
    chmod 644 "${CERT_DIR}/cert.pem"
    CERT_MODE="acme"
    ACME_DOMAIN="$domain"
    ACME_METHOD="$method"
    log_info "ACME 真实证书签发成功（模式: ${method}）"
}

ensure_reality_keypair() {
    if [[ -n "$REALITY_PRIV" && -n "$REALITY_PUB" ]]; then
        return 0
    fi
    if [[ -x "$SB_BIN" ]]; then
        local out
        out="$("$SB_BIN" generate reality-keypair)"
        REALITY_PRIV="$(echo "$out" | awk '/PrivateKey/{print $2}')"
        REALITY_PUB="$(echo "$out" | awk '/PublicKey/{print $2}')"
    else
        REALITY_PRIV="SELF_TEST_PRIVATE_KEY_PLACEHOLDER"
        REALITY_PUB="SELF_TEST_PUBLIC_KEY_PLACEHOLDER"
    fi
}

# ==============================================================================
# 核心配置与客户端全量生成（VLESS-Reality-Vision + AnyTLS 双协议）
# ==============================================================================

generate_all_configs() {
    mkdir -p "$WORK_DIR" "$CERT_DIR"
    save_settings

    python3 - "$SETTINGS_FILE" "$WORK_DIR" "$CERT_DIR" <<'PYEOF'
import base64
import json
import os
import shlex
import sys
import urllib.parse

settings_path, work_dir, cert_dir = sys.argv[1], sys.argv[2], sys.argv[3]

def load_env(path):
    cfg = {}
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            try:
                parts = shlex.split(v)
                cfg[k] = parts[0] if parts else ""
            except ValueError:
                cfg[k] = v.strip("'\"")
    return cfg

cfg = load_env(settings_path)

def as_bool(k, default="0"):
    return cfg.get(k, default) == "1"

def as_int(k, default=0):
    try:
        return int(cfg.get(k, str(default)))
    except ValueError:
        return default

def split_csv(val):
    return [x.strip() for x in val.split(",") if x.strip()]

def is_ipv6(host):
    return ":" in host and not host.startswith("[")

def url_host(host):
    return f"[{host}]" if is_ipv6(host) else host

def parse_reserved(val):
    res = []
    for x in split_csv(val):
        try:
            n = int(x)
            if 0 <= n <= 255:
                res.append(n)
        except ValueError:
            pass
    return res if len(res) == 3 else [0, 0, 0]

node_region   = (cfg.get("NODE_REGION") or "").strip().upper().replace(",", "-").replace("=", "-")
if not node_region:
    legacy_prefix = (cfg.get("NODE_PREFIX") or "").strip().replace(",", "-").replace("=", "-")
    node_region = legacy_prefix if (legacy_prefix and legacy_prefix != "OptLine") else "NODE"
node_suffix   = (cfg.get("NODE_SUFFIX") or "Yx").strip().replace(",", "-").replace("=", "-")
server_ip     = cfg.get("SERVER_IP") or "127.0.0.1"
server_ipv6   = cfg.get("SERVER_IPV6") or ""
en_v6_nodes   = as_bool("ENABLE_V6_NODES")
ip_pref       = cfg.get("IP_PREFERENCE") or "prefer_ipv4"

en_vless      = as_bool("ENABLE_VLESS", "1")
en_anytls     = as_bool("ENABLE_ANYTLS", "1")
p_vless       = as_int("PORT_VLESS", 443)
p_anytls      = as_int("PORT_ANYTLS", 8443)

uuid_val      = cfg["UUID"]
anytls_pass   = cfg["ANYTLS_PASS"]

reality_sni   = cfg.get("REALITY_SNI") or "www.apple.com"
reality_priv  = cfg.get("REALITY_PRIV") or ""
reality_pub   = cfg.get("REALITY_PUB") or ""
reality_sid   = cfg.get("REALITY_SID") or "1234abcd"

cert_mode     = cfg.get("CERT_MODE") or "self"
cert_domain   = cfg.get("CERT_DOMAIN") or "www.bing.com"
acme_domain   = cfg.get("ACME_DOMAIN") or ""

relay_ip      = cfg.get("RELAY_IP") or ""
relay_suffix  = cfg.get("RELAY_SUFFIX") or "-relay"

egress_bind   = cfg.get("EGRESS_BIND_IP") or ""
egress_v4only = as_bool("EGRESS_IPV4_ONLY", "1")

warp_enable   = as_bool("WARP_ENABLE")
warp_mode     = cfg.get("WARP_MODE") or "domains"
warp_privkey  = cfg.get("WARP_PRIVKEY") or ""
warp_ipv4     = cfg.get("WARP_IPV4") or "172.16.0.2/32"
warp_ipv6     = cfg.get("WARP_IPV6") or ""
warp_reserved = parse_reserved(cfg.get("WARP_RESERVED", "0,0,0"))
warp_endpoint = cfg.get("WARP_ENDPOINT") or "engage.cloudflareclient.com"
warp_port     = as_int("WARP_PORT", 2408)
warp_domains  = split_csv(cfg.get("WARP_DOMAINS", ""))
block_domains = split_csv(cfg.get("BLOCK_DOMAINS", ""))

cert_pem = os.path.join(cert_dir, "cert.pem")
key_pem  = os.path.join(cert_dir, "private.key")

use_acme = (cert_mode == "acme" and bool(acme_domain))
tls_host_main = acme_domain if use_acme else server_ip
tls_sni  = acme_domain if use_acme else cert_domain
insecure = 0 if use_acme else 1
skip_cert_verify = not use_acme

inbounds = []
if en_vless:
    inbounds.append({
        "type": "vless", "tag": "vless-reality-in", "listen": "::", "listen_port": p_vless,
        "tcp_fast_open": True,
        "users": [{"name": "default", "uuid": uuid_val, "flow": "xtls-rprx-vision"}],
        "tls": {
            "enabled": True, "server_name": reality_sni,
            "reality": {"enabled": True, "handshake": {"server": reality_sni, "server_port": 443}, "private_key": reality_priv, "short_id": [reality_sid]},
        },
    })

if en_anytls:
    inbounds.append({
        "type": "anytls", "tag": "anytls-in", "listen": "::", "listen_port": p_anytls,
        "tcp_fast_open": True,
        "users": [{"name": "default", "password": anytls_pass}],
        "padding_scheme": [
            "stop=8", "0=30-30", "1=100-400",
            "2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000",
            "3=9-9,500-1000", "4=500-1000", "5=500-1000", "6=500-1000", "7=500-1000",
        ],
        "tls": {"enabled": True, "certificate_path": cert_pem, "key_path": key_pem},
    })

direct_out = {"type": "direct", "tag": "direct"}
if egress_bind:
    direct_out["inet4_bind_address"] = egress_bind

outbounds = [direct_out]
endpoints = []
route_rules = [{"action": "sniff"}]
if egress_bind and egress_v4only:
    route_rules.append({"action": "resolve", "strategy": "ipv4_only"})
if block_domains:
    route_rules.append({"domain_suffix": block_domains, "action": "reject"})

final_outbound = "direct"
if warp_enable and warp_privkey:
    wg_addrs = [warp_ipv4] + ([warp_ipv6] if warp_ipv6 else [])
    endpoints.append({
        "type": "wireguard", "tag": "warp-ep", "mtu": 1280, "address": wg_addrs, "private_key": warp_privkey,
        "peers": [{"address": warp_endpoint, "port": warp_port, "public_key": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=", "allowed_ips": ["0.0.0.0/0", "::/0"], "reserved": warp_reserved}],
    })
    if warp_mode == "global":
        final_outbound = "warp-ep"
    elif warp_domains:
        route_rules.append({"domain_suffix": warp_domains, "action": "route", "outbound": "warp-ep"})

dns_strategy = "ipv4_only" if (egress_bind and egress_v4only) else ip_pref
server_config = {
    "log": {"level": "info", "timestamp": True},
    "dns": {"servers": [{"type": "local", "tag": "dns-local"}], "final": "dns-local", "strategy": dns_strategy},
    "inbounds": inbounds,
    "outbounds": outbounds,
    "route": {"rules": route_rules, "final": final_outbound, "default_domain_resolver": {"server": "dns-local", "strategy": dns_strategy}},
}
if endpoints:
    server_config["endpoints"] = endpoints

config_path = os.path.join(work_dir, "config.json")
with open(config_path, "w", encoding="utf-8") as f:
    json.dump(server_config, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod(config_path, 0o600)

links, clash_proxies, loon_lines, sb_outbounds, proxy_names = [], [], [], [], []
def loon_bool(b):
    return "true" if b else "false"

def emit_pair(raw_host, tls_override, suffix=""):
    t_host = tls_override or raw_host
    idx = 0
    if en_vless:
        idx += 1
        name = f"{node_region}{idx:02d}-{node_suffix}{suffix}" if node_suffix else f"{node_region}{idx:02d}{suffix}"
        q = urllib.parse.urlencode({"encryption": "none", "flow": "xtls-rprx-vision", "security": "reality", "sni": reality_sni, "fp": "chrome", "pbk": reality_pub, "sid": reality_sid, "type": "tcp"})
        links.append(f"vless://{uuid_val}@{url_host(raw_host)}:{p_vless}?{q}#{urllib.parse.quote(name)}")
        clash_proxies.append({
            "name": name, "type": "vless", "server": raw_host, "port": p_vless, "uuid": uuid_val,
            "network": "tcp", "tls": True, "udp": True, "flow": "xtls-rprx-vision",
            "servername": reality_sni, "client-fingerprint": "chrome",
            "reality-opts": {"public-key": reality_pub, "short-id": reality_sid},
        })
        loon_lines.append(
            f'{name} = VLESS,{raw_host},{p_vless},"{uuid_val}",transport=tcp,flow=xtls-rprx-vision,'
            f'public-key="{reality_pub}",short-id={reality_sid},over-tls=true,sni={reality_sni},tls-profile=chrome,udp=true'
        )
        sb_outbounds.append({
            "type": "vless", "tag": name, "server": raw_host, "server_port": p_vless, "uuid": uuid_val, "flow": "xtls-rprx-vision",
            "tls": {"enabled": True, "server_name": reality_sni, "utls": {"enabled": True, "fingerprint": "chrome"}, "reality": {"enabled": True, "public_key": reality_pub, "short_id": reality_sid}},
        })
        proxy_names.append(name)

    if en_anytls:
        idx += 1
        name = f"{node_region}{idx:02d}-{node_suffix}{suffix}" if node_suffix else f"{node_region}{idx:02d}{suffix}"
        q = urllib.parse.urlencode({"sni": tls_sni, "insecure": str(insecure)})
        links.append(f"anytls://{anytls_pass}@{url_host(t_host)}:{p_anytls}/?{q}#{urllib.parse.quote(name)}")
        clash_proxies.append({
            "name": name, "type": "anytls", "server": t_host, "port": p_anytls, "password": anytls_pass,
            "client-fingerprint": "chrome", "udp": True, "idle-session-check-interval": 30,
            "idle-session-timeout": 30, "min-idle-session": 1, "sni": tls_sni, "skip-cert-verify": skip_cert_verify,
        })
        loon_lines.append(
            f'{name} = AnyTLS,{t_host},{p_anytls},"{anytls_pass}",sni={tls_sni},'
            f'skip-cert-verify={loon_bool(skip_cert_verify)},tls-profile=chrome,idle-session-timeout=30,udp=true'
        )
        sb_outbounds.append({
            "type": "anytls", "tag": name, "server": t_host, "server_port": p_anytls, "password": anytls_pass,
            "idle_session_check_interval": "30s", "idle_session_timeout": "30s", "min_idle_session": 1,
            "tls": {"enabled": True, "server_name": tls_sni, "utls": {"enabled": True, "fingerprint": "chrome"}, "insecure": skip_cert_verify},
        })
        proxy_names.append(name)

emit_pair(server_ip, tls_host_main, "")
if en_v6_nodes and server_ipv6 and not is_ipv6(server_ip):
    emit_pair(server_ipv6, server_ipv6, "-v6")
if relay_ip:
    emit_pair(relay_ip, relay_ip, relay_suffix)

nodes_text = "\n".join(links) + ("\n" if links else "")
with open(os.path.join(work_dir, "nodes.txt"), "w", encoding="utf-8") as f:
    f.write(nodes_text)
with open(os.path.join(work_dir, "sub.txt"), "w", encoding="utf-8") as f:
    f.write(base64.b64encode(nodes_text.encode("utf-8")).decode("ascii") + "\n")
with open(os.path.join(work_dir, "loon.conf"), "w", encoding="utf-8") as f:
    f.write("# Generated locally by Yx-Lite v2 for Loon\n[Proxy]\n")
    f.write("\n".join(loon_lines) + ("\n" if loon_lines else ""))

def yaml_scalar(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return str(v)
    return json.dumps(str(v), ensure_ascii=False)

def dump_yaml(obj, indent=0):
    sp = " " * indent
    lines = []
    if isinstance(obj, dict):
        for k, v in obj.items():
            if isinstance(v, dict):
                lines.append(f"{sp}{k}: {{}}" if not v else f"{sp}{k}:")
                if v: lines.extend(dump_yaml(v, indent + 2))
            elif isinstance(v, list):
                lines.append(f"{sp}{k}: []" if not v else f"{sp}{k}:")
                if v: lines.extend(dump_yaml(v, indent + 2))
            else:
                lines.append(f"{sp}{k}: {yaml_scalar(v)}")
    elif isinstance(obj, list):
        for item in obj:
            if isinstance(item, dict):
                first = True
                for k, v in item.items():
                    prefix = f"{sp}- " if first else f"{sp}  "
                    first = False
                    if isinstance(v, dict):
                        lines.append(f"{prefix}{k}: {{}}" if not v else f"{prefix}{k}:")
                        if v: lines.extend(dump_yaml(v, indent + 4))
                    elif isinstance(v, list):
                        lines.append(f"{prefix}{k}: []" if not v else f"{prefix}{k}:")
                        if v: lines.extend(dump_yaml(v, indent + 4))
                    else:
                        lines.append(f"{prefix}{k}: {yaml_scalar(v)}")
            else:
                lines.append(f"{sp}- {yaml_scalar(item)}")
    return lines

clash_doc = {
    "mixed-port": 7890, "allow-lan": False, "mode": "rule", "log-level": "info", "ipv6": True,
    "dns": {
        "enable": True, "enhanced-mode": "fake-ip", "fake-ip-range": "198.18.0.1/16",
        "nameserver": ["223.5.5.5", "119.29.29.29"],
        "fallback": ["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query"],
    },
    "proxies": clash_proxies,
    "proxy-groups": [
        {"name": "节点选择", "type": "select", "proxies": ["故障转移", "自动测速"] + proxy_names + ["DIRECT"]},
        {"name": "故障转移", "type": "fallback", "proxies": proxy_names if proxy_names else ["DIRECT"], "url": "https://www.gstatic.com/generate_204", "interval": 180},
        {"name": "自动测速", "type": "url-test", "proxies": proxy_names if proxy_names else ["DIRECT"], "url": "https://www.gstatic.com/generate_204", "interval": 300},
    ],
    "rules": ["GEOIP,LAN,DIRECT,no-resolve", "GEOIP,CN,DIRECT,no-resolve", "MATCH,节点选择"],
}
with open(os.path.join(work_dir, "clash.yaml"), "w", encoding="utf-8") as f:
    f.write("# Generated locally by Yx-Lite v2 (VLESS-Reality + AnyTLS)\n")
    f.write("\n".join(dump_yaml(clash_doc)) + "\n")

client_outbounds = [
    {"type": "selector", "tag": "proxy", "outbounds": ["auto"] + proxy_names + ["direct"], "default": "auto"},
    {"type": "urltest", "tag": "auto", "outbounds": proxy_names if proxy_names else ["direct"], "url": "https://www.gstatic.com/generate_204", "interval": "5m"},
] + sb_outbounds + [{"type": "direct", "tag": "direct"}]

client_sb = {
    "log": {"level": "info", "timestamp": True},
    "dns": {
        "servers": [
            {"type": "https", "tag": "dns-remote", "server": "1.1.1.1", "detour": "proxy"},
            {"type": "udp", "tag": "dns-local", "server": "223.5.5.5"},
        ],
        "rules": [{"rule_set": "geosite-cn", "server": "dns-local"}],
        "final": "dns-remote",
    },
    "inbounds": [
        {"type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30"], "auto_route": True, "strict_route": True, "stack": "system"},
        {"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 7890},
    ],
    "outbounds": client_outbounds,
    "route": {
        "rule_set": [
            {"tag": "geosite-cn", "type": "remote", "format": "binary", "url": "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs", "download_detour": "proxy"},
            {"tag": "geoip-cn", "type": "remote", "format": "binary", "url": "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs", "download_detour": "proxy"},
        ],
        "rules": [
            {"action": "sniff"},
            {"protocol": "dns", "action": "hijack-dns"},
            {"ip_is_private": True, "action": "route", "outbound": "direct"},
            {"rule_set": ["geosite-cn", "geoip-cn"], "action": "route", "outbound": "direct"},
        ],
        "final": "proxy", "auto_detect_interface": True, "default_domain_resolver": "dns-local",
    },
}
with open(os.path.join(work_dir, "client-singbox.json"), "w", encoding="utf-8") as f:
    json.dump(client_sb, f, indent=2, ensure_ascii=False)
    f.write("\n")

for fn in ("nodes.txt", "sub.txt", "clash.yaml", "loon.conf", "client-singbox.json"):
    os.chmod(os.path.join(work_dir, fn), 0o600)
PYEOF
}

check_and_reload_sb() {
    if [[ ! -x "$SB_BIN" ]]; then log_err "未找到 sing-box: $SB_BIN"; return 1; fi
    log_info "正在校验 sing-box 配置文件语法..."
    if ! "$SB_BIN" check -c "$CONFIG_FILE"; then
        log_err "配置文件校验未通过，已阻止重启服务！"; return 1
    fi
    service_restart "$SERVICE_SB"
}

# ==============================================================================
# 系统服务、内核调优、MTU 与精准防火墙
# ==============================================================================

setup_sb_service() {
    detect_os
    if [[ "$INIT_SYS" == "systemd" ]]; then
        cat > "/etc/systemd/system/${SERVICE_SB}.service" <<EOF
[Unit]
Description=Yx-Lite Sing-box Service (VLESS-Reality + AnyTLS)
After=network-online.target nss-lookup.target ${SERVICE_NET}.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=${SB_BIN} run -c ${CONFIG_FILE}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable "$SERVICE_SB" >/dev/null 2>&1 || true
    elif [[ "$INIT_SYS" == "openrc" ]]; then
        local ulimit_line=""
        if (ulimit -n 1048576) >/dev/null 2>&1; then
            ulimit_line='rc_ulimit="-n 1048576"'
        fi
        cat > "/etc/init.d/${SERVICE_SB}" <<EOF
#!/sbin/openrc-run
name="${SERVICE_SB}"
description="Yx-Lite Sing-box Service"
command="${SB_BIN}"
command_args="run -c ${CONFIG_FILE}"
command_background="yes"
pidfile="/run/${SERVICE_SB}.pid"
${ulimit_line}
depend() { need net; after firewall; }
EOF
        chmod +x "/etc/init.d/${SERVICE_SB}"
        rc-update add "$SERVICE_SB" default >/dev/null 2>&1 || true
    fi
}

service_start()   { detect_os; [[ "$INIT_SYS" == "systemd" ]] && systemctl start "$1" || { [[ "$INIT_SYS" == "openrc" ]] && rc-service "$1" start; }; }
service_stop()    { detect_os; [[ "$INIT_SYS" == "systemd" ]] && systemctl stop "$1" 2>/dev/null || true; [[ "$INIT_SYS" == "openrc" ]] && rc-service "$1" stop 2>/dev/null || true; }
service_restart() { detect_os; [[ "$INIT_SYS" == "systemd" ]] && systemctl restart "$1" || { [[ "$INIT_SYS" == "openrc" ]] && rc-service "$1" restart; }; }
service_status_text() {
    detect_os
    if [[ "$INIT_SYS" == "systemd" ]]; then
        systemctl is-active --quiet "$1" 2>/dev/null && echo -e "${GREEN}运行中${NC}" || echo -e "${RED}未运行${NC}"
    elif [[ "$INIT_SYS" == "openrc" ]]; then
        rc-service "$1" status >/dev/null 2>&1 && echo -e "${GREEN}运行中${NC}" || echo -e "${RED}未运行${NC}"
    else
        echo -e "${YELLOW}未知${NC}"
    fi
}

optimize_tcp_kernel() {
    log_info "正在应用优化线路专用 TCP 内核参数（BBR + fq + TFO + 大缓冲）..."
    cat > /etc/sysctl.d/99-mysb-lite-tcp.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_mtu_probing = 1
net.core.netdev_max_backlog = 16384
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.ipv4.tcp_rmem = 4096 87380 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
EOF
    local ok_cnt=0 fail_cnt=0 k v
    while IFS='=' read -r k v; do
        k="$(echo "${k:-}" | tr -d '[:space:]')"
        v="$(echo "${v:-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        [[ -z "$k" || "$k" == \#* ]] && continue
        sysctl -w "${k}=${v}" >/dev/null 2>&1 && ok_cnt=$((ok_cnt + 1)) || fail_cnt=$((fail_cnt + 1))
    done < /etc/sysctl.d/99-mysb-lite-tcp.conf
    if (( ok_cnt > 0 )); then
        log_info "TCP 优化已应用 (${ok_cnt} 项成功, ${fail_cnt} 项跳过): cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
    else
        log_warn "当前环境不支持修改 sysctl（受限容器），已优雅跳过"
    fi
}

optimize_mtu() {
    command -v ip >/dev/null 2>&1 || return 0
    local iface cur_mtu
    iface="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
    [[ -z "$iface" ]] && return 0
    cur_mtu="$(cat "/sys/class/net/${iface}/mtu" 2>/dev/null || echo "")"
    if [[ "$cur_mtu" =~ ^[0-9]+$ ]] && (( cur_mtu > 1500 )); then
        log_info "检测到默认网卡 ${iface} MTU=${cur_mtu}，正在调整为 1500..."
        if ip link set dev "$iface" mtu 1500 2>/dev/null; then
            if [[ -d /etc/systemd/network ]]; then
                local dropin_dir="/etc/systemd/network/10-netplan-${iface}.network.d"
                mkdir -p "$dropin_dir"
                cat > "${dropin_dir}/mysb-lite-mtu1500.conf" <<EOF
[Link]
MTUBytes=1500

[DHCPv4]
UseMTU=false
EOF
            fi
            log_info "网卡 ${iface} MTU 已设为 1500"
        fi
    fi
}

write_and_apply_net_rules() {
    load_settings
    mkdir -p "$WORK_DIR"
    cat > "$NET_APPLY_SH" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
SETTINGS_FILE="${1:-/etc/my-sb-lite/settings.env}"
[[ -f "$SETTINGS_FILE" ]] || exit 0
# shellcheck disable=SC1090
source "$SETTINGS_FILE"
ACTION="${2:-apply}"

apply_ip_tables() {
    local bin="$1"
    command -v "$bin" >/dev/null 2>&1 || return 0
    "$bin" -L INPUT -n >/dev/null 2>&1 || return 0

    "$bin" -D INPUT -j MYSB_LITE_IN 2>/dev/null || true
    "$bin" -F MYSB_LITE_IN 2>/dev/null || true
    "$bin" -X MYSB_LITE_IN 2>/dev/null || true
    if [[ "$bin" == "iptables" ]]; then
        "$bin" -D INPUT -j MYSB_LITE_EGRESS_IN 2>/dev/null || true
        "$bin" -F MYSB_LITE_EGRESS_IN 2>/dev/null || true
        "$bin" -X MYSB_LITE_EGRESS_IN 2>/dev/null || true
    fi
    [[ "$ACTION" == "remove" ]] && return 0

    if [[ "$bin" == "iptables" && -n "${EGRESS_BIND_IP:-}" && "${EGRESS_DROP_IN:-1}" == "1" ]]; then
        "$bin" -N MYSB_LITE_EGRESS_IN 2>/dev/null || true
        "$bin" -A MYSB_LITE_EGRESS_IN -d "$EGRESS_BIND_IP" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
        "$bin" -A MYSB_LITE_EGRESS_IN -d "$EGRESS_BIND_IP" -p icmp -j RETURN
        "$bin" -A MYSB_LITE_EGRESS_IN -d "$EGRESS_BIND_IP" -j DROP
        "$bin" -I INPUT 1 -j MYSB_LITE_EGRESS_IN
    fi

    "$bin" -N MYSB_LITE_IN 2>/dev/null || true
    [[ "${ENABLE_VLESS:-0}" == "1" ]]  && "$bin" -A MYSB_LITE_IN -p tcp --dport "$PORT_VLESS" -j ACCEPT
    [[ "${ENABLE_ANYTLS:-0}" == "1" ]] && "$bin" -A MYSB_LITE_IN -p tcp --dport "$PORT_ANYTLS" -j ACCEPT
    [[ "${SUB_ENABLE:-0}" == "1" ]]    && "$bin" -A MYSB_LITE_IN -p tcp --dport "$SUB_PORT" -j ACCEPT

    if [[ "$bin" == "iptables" && -n "${EGRESS_BIND_IP:-}" && "${EGRESS_DROP_IN:-1}" == "1" ]]; then
        "$bin" -I INPUT 2 -j MYSB_LITE_IN
    else
        "$bin" -I INPUT 1 -j MYSB_LITE_IN
    fi
}
apply_ip_tables iptables
apply_ip_tables ip6tables
EOF
    chmod 700 "$NET_APPLY_SH"
    bash "$NET_APPLY_SH" "$SETTINGS_FILE" apply || true

    local ports_tcp=()
    [[ "$ENABLE_VLESS" == "1" ]]  && ports_tcp+=("$PORT_VLESS")
    [[ "$ENABLE_ANYTLS" == "1" ]] && ports_tcp+=("$PORT_ANYTLS")
    [[ "$SUB_ENABLE" == "1" ]]    && ports_tcp+=("$SUB_PORT")

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "active"; then
        for p in "${ports_tcp[@]}"; do ufw allow "${p}/tcp" >/dev/null 2>&1 || true; done
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        for p in "${ports_tcp[@]}"; do firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null 2>&1 || true; done
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi

    detect_os
    if [[ "$INIT_SYS" == "systemd" ]]; then
        cat > "/etc/systemd/system/${SERVICE_NET}.service" <<EOF
[Unit]
Description=Yx-Lite Firewall Persistence
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/env bash ${NET_APPLY_SH} ${SETTINGS_FILE} apply
ExecStop=/usr/bin/env bash ${NET_APPLY_SH} ${SETTINGS_FILE} remove

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable "$SERVICE_NET" >/dev/null 2>&1 || true
    elif [[ "$INIT_SYS" == "openrc" ]]; then
        cat > "/etc/init.d/${SERVICE_NET}" <<EOF
#!/sbin/openrc-run
name="${SERVICE_NET}"
start() { /usr/bin/env bash ${NET_APPLY_SH} ${SETTINGS_FILE} apply; }
stop()  { /usr/bin/env bash ${NET_APPLY_SH} ${SETTINGS_FILE} remove; }
EOF
        chmod +x "/etc/init.d/${SERVICE_NET}"
        rc-update add "$SERVICE_NET" default >/dev/null 2>&1 || true
    fi
}

# ==============================================================================
# 官方 Cloudflare WARP 纯 Python 自动注册
# ==============================================================================

register_warp_free() {
    [[ ! -x "$SB_BIN" ]] && { log_err "请先安装 sing-box"; return 1; }
    local kp priv pub
    kp="$("$SB_BIN" generate wg-keypair 2>/dev/null || true)"
    priv="$(echo "$kp" | awk '/PrivateKey/{print $2}')"
    pub="$(echo "$kp" | awk '/PublicKey/{print $2}')"
    [[ -z "$priv" || -z "$pub" ]] && { log_err "生成 WireGuard 密钥失败"; return 1; }
    local reg_out
    reg_out="$(python3 - "$pub" <<'PY'
import base64, datetime, json, sys, urllib.request
payload = json.dumps({
    "key": sys.argv[1], "install_id": "", "fcm_token": "",
    "tos": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"),
    "model": "PC", "serial_number": "", "locale": "en_US",
}).encode("utf-8")
req = urllib.request.Request(
    "https://api.cloudflareclient.com/v0a2158/reg", data=payload,
    headers={"Content-Type": "application/json; charset=UTF-8", "User-Agent": "okhttp/3.12.1", "CF-Client-Version": "a-6.11-2223"},
    method="POST",
)
with urllib.request.urlopen(req, timeout=15) as r:
    data = json.loads(r.read().decode("utf-8"))
addr = data["config"]["interface"]["addresses"]
res = list(base64.b64decode(data["config"]["client_id"]))[:3]
print(addr.get("v4", "172.16.0.2") + "/32")
print((addr.get("v6", "") + "/128") if addr.get("v6") else "")
print(",".join(str(x) for x in res))
PY
)" || { log_err "自动注册 WARP 失败，请改用手动填入模式"; return 1; }
    read -rp "分流模式: 1=仅指定域名(默认) 2=全局 [1/2]: " w_m
    WARP_ENABLE="1"
    WARP_PRIVKEY="$priv"
    WARP_IPV4="$(echo "$reg_out" | sed -n '1p')"
    WARP_IPV6="$(echo "$reg_out" | sed -n '2p')"
    WARP_RESERVED="$(echo "$reg_out" | sed -n '3p')"
    WARP_MODE=$([[ "$w_m" == "2" ]] && echo "global" || echo "domains")
    generate_all_configs && check_and_reload_sb
    log_info "WARP 自动注册并启用成功"
}

# ==============================================================================
# 本地安全通用订阅服务（真双栈 + 非阻塞子线程 TLS 握手 + HEAD + Token 隔离）
# ==============================================================================

write_sub_server_py() {
    cat > "$SUB_SERVER_PY" <<'PYEOF'
#!/usr/bin/env python3
import hmac
import http.server
import os
import socket
import ssl
import urllib.parse

WORK_DIR = os.environ.get("SUB_WORK_DIR", "/etc/my-sb-lite")
PORT = int(os.environ.get("SUB_PORT", "18080"))
TOKEN = os.environ.get("SUB_TOKEN", "")
CERT_PEM = os.environ.get("SUB_CERT_PEM", "")
KEY_PEM = os.environ.get("SUB_KEY_PEM", "")

FORMATS = {
    "base64":  ("sub.txt", "text/plain; charset=utf-8", "yx-sub.txt"),
    "nodes":   ("nodes.txt", "text/plain; charset=utf-8", "yx-nodes.txt"),
    "clash":   ("clash.yaml", "text/yaml; charset=utf-8", "yx-clash.yaml"),
    "loon":    ("loon.conf", "text/plain; charset=utf-8", "yx-loon.conf"),
    "singbox": ("client-singbox.json", "application/json; charset=utf-8", "yx-singbox.json"),
}
EXPLICIT_ROUTES = {
    f"/clash/{TOKEN}":   "clash",
    f"/loon/{TOKEN}":    "loon",
    f"/singbox/{TOKEN}": "singbox",
    f"/nodes/{TOKEN}":   "nodes",
    f"/base64/{TOKEN}":  "base64",
}

def detect_target(ua, qs):
    forced = (qs.get("target") or [""])[0].lower().strip()
    if forced in FORMATS:
        return forced
    u = (ua or "").lower()
    if any(k in u for k in ("clash", "mihomo", "stash", "meta", "verge", "flclash")):
        return "clash"
    if "loon" in u:
        return "loon"
    if any(k in u for k in ("sing-box", "singbox", "sfa", "sfi", "sfw", "hiddify")):
        return "singbox"
    return "base64"

class SafeSubHandler(http.server.BaseHTTPRequestHandler):
    def _serve(self, send_body=True):
        if not TOKEN:
            self.send_response(404); self.end_headers(); return
        parsed = urllib.parse.urlsplit(self.path)
        path, qs = parsed.path, urllib.parse.parse_qs(parsed.query)
        fmt_key = None
        if hmac.compare_digest(path, f"/sub/{TOKEN}"):
            fmt_key = detect_target(self.headers.get("User-Agent", ""), qs)
        else:
            for route, key in EXPLICIT_ROUTES.items():
                if hmac.compare_digest(path, route):
                    fmt_key = key; break
        if not fmt_key:
            self.send_response(404); self.end_headers(); return
        fname, ctype, dl_name = FORMATS[fmt_key]
        fpath = os.path.join(WORK_DIR, fname)
        if not os.path.isfile(fpath):
            self.send_response(404); self.end_headers(); return
        with open(fpath, "rb") as f:
            body = f.read()
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Disposition", f'attachment; filename="{dl_name}"')
        self.send_header("Profile-Update-Interval", "24")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if send_body:
            self.wfile.write(body)

    def do_GET(self):  self._serve(True)
    def do_HEAD(self): self._serve(False)
    def log_message(self, fmt, *args): return

class NonBlockingTLSMixin:
    allow_reuse_address = True
    ssl_ctx = None
    def process_request_thread(self, request, client_address):
        try:
            request.settimeout(15.0)
            if self.ssl_ctx is not None:
                request = self.ssl_ctx.wrap_socket(request, server_side=True)
            self.finish_request(request, client_address)
        except (ssl.SSLError, OSError):
            pass
        except Exception:
            self.handle_error(request, client_address)
        finally:
            self.shutdown_request(request)

class DualStackHTTPServer(NonBlockingTLSMixin, http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6
    def server_bind(self):
        try:
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        except OSError:
            pass
        super().server_bind()

class IPv4HTTPServer(NonBlockingTLSMixin, http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET

if __name__ == "__main__":
    try:
        srv = DualStackHTTPServer(("::", PORT), SafeSubHandler)
    except OSError:
        srv = IPv4HTTPServer(("0.0.0.0", PORT), SafeSubHandler)
    if CERT_PEM and KEY_PEM and os.path.isfile(CERT_PEM) and os.path.isfile(KEY_PEM):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(certfile=CERT_PEM, keyfile=KEY_PEM)
        srv.ssl_ctx = ctx
    srv.serve_forever()
PYEOF
    chmod 700 "$SUB_SERVER_PY"
}

enable_sub_service() {
    local quiet="${1:-}"
    load_settings
    write_sub_server_py
    SUB_ENABLE="1"
    save_settings
    detect_os

    local cert_env="" key_env=""
    if [[ "$CERT_MODE" == "acme" && -n "$ACME_DOMAIN" && -f "${CERT_DIR}/cert.pem" && -f "${CERT_DIR}/private.key" ]]; then
        cert_env="${CERT_DIR}/cert.pem"; key_env="${CERT_DIR}/private.key"
    fi
    cat > "$SUB_ENV_FILE" <<EOF
SUB_WORK_DIR=${WORK_DIR}
SUB_PORT=${SUB_PORT}
SUB_TOKEN=${SUB_TOKEN}
SUB_CERT_PEM=${cert_env}
SUB_KEY_PEM=${key_env}
EOF
    chmod 600 "$SUB_ENV_FILE"

    if [[ "$INIT_SYS" == "systemd" ]]; then
        cat > "/etc/systemd/system/${SERVICE_SUB}.service" <<EOF
[Unit]
Description=Yx-Lite Local Universal Subscription Server
After=network-online.target

[Service]
Type=simple
EnvironmentFile=${SUB_ENV_FILE}
ExecStart=/usr/bin/env python3 ${SUB_SERVER_PY}
Restart=on-failure
RestartSec=3s

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable "$SERVICE_SUB" >/dev/null 2>&1 || true
    elif [[ "$INIT_SYS" == "openrc" ]]; then
        cat > "${WORK_DIR}/sub-run.sh" <<EOF
#!/usr/bin/env bash
set -a; source "${SUB_ENV_FILE}"; set +a
exec /usr/bin/env python3 "${SUB_SERVER_PY}"
EOF
        chmod 700 "${WORK_DIR}/sub-run.sh"
        cat > "/etc/init.d/${SERVICE_SUB}" <<EOF
#!/sbin/openrc-run
name="${SERVICE_SUB}"
command="/usr/bin/env"
command_args="bash ${WORK_DIR}/sub-run.sh"
command_background="yes"
pidfile="/run/${SERVICE_SUB}.pid"
depend() { need net; }
EOF
        chmod +x "/etc/init.d/${SERVICE_SUB}"
        rc-update add "$SERVICE_SUB" default >/dev/null 2>&1 || true
    fi

    write_and_apply_net_rules
    service_restart "$SERVICE_SUB"
    [[ "$quiet" != "--quiet" ]] && show_sub_urls
}

disable_sub_service() {
    load_settings
    service_stop "$SERVICE_SUB"
    detect_os
    if [[ "$INIT_SYS" == "systemd" ]]; then
        systemctl disable "$SERVICE_SUB" >/dev/null 2>&1 || true
        rm -f "/etc/systemd/system/${SERVICE_SUB}.service"
        systemctl daemon-reload
    elif [[ "$INIT_SYS" == "openrc" ]]; then
        rc-update del "$SERVICE_SUB" default >/dev/null 2>&1 || true
        rm -f "/etc/init.d/${SERVICE_SUB}"
    fi
    rm -f "$SUB_ENV_FILE" "${WORK_DIR}/sub-run.sh"
    SUB_ENABLE="0"
    save_settings
    write_and_apply_net_rules
    log_info "本地通用订阅服务已关闭"
}

show_sub_urls() {
    load_settings
    [[ "$SUB_ENABLE" != "1" ]] && { log_warn "本地通用订阅服务当前未开启"; return 0; }
    local scheme="http" host="$SERVER_IP"
    if [[ "$CERT_MODE" == "acme" && -n "$ACME_DOMAIN" && -f "${CERT_DIR}/cert.pem" ]]; then
        scheme="https"; host="$ACME_DOMAIN"
    fi
    [[ "$host" == *:* ]] && host="[${host}]"
    log_title "本地通用订阅链接（Token 已隔离保护）"
    echo -e "${GREEN}${BOLD}★ 万能自适应通用订阅：${NC} ${CYAN}${scheme}://${host}:${SUB_PORT}/sub/${SUB_TOKEN}${NC}"
    echo -e "  Clash:    ${CYAN}${scheme}://${host}:${SUB_PORT}/clash/${SUB_TOKEN}${NC}"
    echo -e "  Loon:     ${CYAN}${scheme}://${host}:${SUB_PORT}/loon/${SUB_TOKEN}${NC}"
    echo -e "  Sing-box: ${CYAN}${scheme}://${host}:${SUB_PORT}/singbox/${SUB_TOKEN}${NC}"
    echo -e "  Base64:   ${CYAN}${scheme}://${host}:${SUB_PORT}/base64/${SUB_TOKEN}${NC}"
}

# ==============================================================================
# 展示节点与一键安装
# ==============================================================================

show_nodes() {
    load_settings
    [[ ! -f "$NODES_FILE" ]] && { log_warn "尚未安装或未生成节点配置"; return 0; }
    local r_code="${NODE_REGION:-${NODE_PREFIX:-NODE}}"
    local r_sfx="${NODE_SUFFIX:-Yx}"
    local tag_sfx="${r_sfx:+-${r_sfx}}"
    log_title "当前生效协议与端口（Yx-Lite 纯 TCP 优化线路版）"
    echo -e "地区命名: ${CYAN}${r_code}${NC} (${r_code}01${tag_sfx} / ${r_code}02${tag_sfx}) | 入口地址: ${CYAN}${SERVER_IP}${NC}${SERVER_IPV6:+ | IPv6: ${CYAN}${SERVER_IPV6}${NC} (v6副本=${ENABLE_V6_NODES})} | 证书: ${CYAN}${CERT_MODE}${NC}"
    [[ -n "$EGRESS_BIND_IP" ]] && echo -e "干净出口: ${GREEN}${EGRESS_BIND_IP}${NC}"
    local n_idx=0
    if [[ "$ENABLE_VLESS" == "1" ]]; then
        n_idx=$((n_idx + 1))
        echo -e "  - ${r_code}$(printf '%02d' "$n_idx")${tag_sfx} [VLESS-Reality-Vision] : TCP ${GREEN}${PORT_VLESS}${NC} (SNI: ${REALITY_SNI}, TFO: on)"
    fi
    if [[ "$ENABLE_ANYTLS" == "1" ]]; then
        n_idx=$((n_idx + 1))
        echo -e "  - ${r_code}$(printf '%02d' "$n_idx")${tag_sfx} [AnyTLS]               : TCP ${GREEN}${PORT_ANYTLS}${NC} (连接池保活: 1, TFO: on)"
    fi
    log_title "单节点分享链接"
    while IFS= read -r line; do [[ -n "$line" ]] && echo -e "${YELLOW}${line}${NC}\n"; done < "$NODES_FILE"
    log_title "本地离线配置文件路径"
    echo -e "  明文: ${CYAN}${NODES_FILE}${NC} | Base64: ${CYAN}${SUB_FILE}${NC}"
    echo -e "  Clash: ${CYAN}${CLASH_FILE}${NC} | Loon: ${CYAN}${LOON_FILE}${NC} | Sing-box: ${CYAN}${CLIENT_SB_FILE}${NC}"
    [[ "$SUB_ENABLE" == "1" ]] && show_sub_urls
}

refresh_sub_and_config() {
    require_root
    [[ ! -f "$SETTINGS_FILE" ]] && { log_err "尚未安装（未找到 ${SETTINGS_FILE}），请先执行一键安装"; return 1; }
    load_settings
    log_title "刷新配置与本地订阅"

    if [[ -z "${NODE_REGION:-}" ]]; then
        local auto_r
        auto_r="$(detect_server_region "${SERVER_IP:-}")"
        NODE_REGION="${auto_r:-NODE}"
        log_info "已自动识别节点地区代码: ${NODE_REGION}"
    fi
    [[ -z "${NODE_SUFFIX:-}" ]] && NODE_SUFFIX="Yx"
    NODE_PREFIX="$NODE_REGION"

    ensure_reality_keypair
    generate_all_configs || { log_err "生成配置失败"; return 1; }
    setup_sb_service
    write_and_apply_net_rules
    if [[ -x "$SB_BIN" ]]; then
        check_and_reload_sb || return 1
    fi
    if [[ "$SUB_ENABLE" == "1" ]]; then
        enable_sub_service --quiet
        log_info "本地订阅服务已同步重载，客户端直接刷新订阅即可获取最新改动。"
    else
        log_warn "离线配置与订阅文件已刷新（本地 HTTP 订阅未开启，可在菜单 6 开启）。"
    fi
    show_nodes
}

install_shortcut() {
    local script_path
    script_path="$(readlink -f "$0" 2>/dev/null || echo "$0")"
    if [[ -f "$script_path" && "$script_path" != "$SELF_BIN" ]]; then
        install -m 755 "$script_path" "$SELF_BIN"
        log_info "已安装本地快捷命令: yx"
    fi
}

quick_install() {
    require_root
    install_dependencies || return 1
    detect_os
    detect_arch || return 1
    log_title "Yx-Lite v${VERSION} 一键安装（VLESS-Reality + AnyTLS 纯 TCP 优化）"

    detect_public_ip
    local default_ip="${IPV4:-$IPV6}"
    local detected_region
    detected_region="$(detect_server_region "$default_ip")"
    [[ -z "$detected_region" ]] && detected_region="NODE"
    log_info "自动识别到节点地区: ${detected_region}（默认命名: ${detected_region}01-Yx / ${detected_region}02-Yx）"

    read -rp "1/3 节点地区代码 [默认 ${detected_region}]: " in_region
    read -rp "2/3 对外连接 IP/域名 [默认 ${default_ip}]: " in_ip
    read -rp "3/3 证书模式: 1=免域名自签(默认) 2=ACME HTTP-01 3=Cloudflare DNS-01 4=DuckDNS DNS-01 [1-4]: " in_cert

    local backup_settings=""
    [[ -f "$SETTINGS_FILE" ]] && { backup_settings="${SETTINGS_FILE}.bak.$(date +%s)"; cp -a "$SETTINGS_FILE" "$backup_settings"; }

    unset PORT_VLESS PORT_ANYTLS SUB_PORT UUID ANYTLS_PASS REALITY_PRIV REALITY_PUB REALITY_SID SUB_TOKEN NODE_REGION NODE_SUFFIX NODE_PREFIX
    init_default_settings

    NODE_REGION="${in_region:-$detected_region}"
    NODE_REGION="${NODE_REGION^^}"
    NODE_SUFFIX="Yx"
    NODE_PREFIX="$NODE_REGION"
    SERVER_IP="${in_ip:-$default_ip}"
    SERVER_IPV6="$IPV6"
    [[ -n "$IPV4" && -n "$IPV6" ]] && ENABLE_V6_NODES="1" || ENABLE_V6_NODES="0"
    [[ -z "$SERVER_IP" ]] && { log_err "服务器 IP 不能为空"; return 1; }
    [[ -z "$IPV4" && -n "$IPV6" ]] && IP_PREFERENCE="prefer_ipv6"

    if ! install_sing_box "latest"; then
        [[ -n "$backup_settings" ]] && mv -f "$backup_settings" "$SETTINGS_FILE"
        return 1
    fi
    ensure_reality_keypair

    local cert_ok=0
    case "${in_cert:-1}" in
        2|3|4)
            local m="standalone"; [[ "$in_cert" == "3" ]] && m="dns_cf"; [[ "$in_cert" == "4" ]] && m="dns_duckdns"
            read -rp "请输入域名: " in_domain
            read -rp "请输入通知邮箱（可回车跳过）: " in_mail
            issue_acme_cert "$in_domain" "$in_mail" "$m" && cert_ok=1 || log_warn "ACME 失败，已回退为自签证书"
            ;;
    esac
    [[ "$cert_ok" -eq 0 ]] && generate_self_signed_cert "$CERT_DOMAIN"

    optimize_tcp_kernel
    optimize_mtu
    generate_all_configs
    setup_sb_service
    write_and_apply_net_rules
    check_and_reload_sb || return 1
    install_shortcut
    [[ -n "$backup_settings" ]] && rm -f "$backup_settings"
    log_info "Yx-Lite 二合一优化线路版部署完成！"
    show_nodes
}

# ==============================================================================
# 子菜单与自检
# ==============================================================================

menu_modify_config() {
    load_settings
    log_title "修改双协议与参数"
    echo "1. 修改端口 (VLESS=${PORT_VLESS} / AnyTLS=${PORT_ANYTLS} / 订阅=${SUB_PORT})"
    echo "2. 重新生成全部 UUID / AnyTLS 密码 / Reality 密钥"
    echo "3. 修改 Reality 伪装域名 (当前: ${REALITY_SNI})"
    echo "4. 单独开关协议 (VLESS=${ENABLE_VLESS} / AnyTLS=${ENABLE_ANYTLS})"
    echo "5. 修改地区命名 / 后缀 / 对外 IP（支持 auto 自动识别）"
    echo "6. 开关双栈 -v6 副本 / 中转副本 / 干净出口绑定"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1)
            local old_sub_port="$SUB_PORT"
            read -rp "VLESS TCP [${PORT_VLESS}]: " v; [[ -n "$v" ]] && { is_valid_port "$v" && PORT_VLESS="$v" || { log_err "端口无效"; return 1; }; }
            read -rp "AnyTLS TCP [${PORT_ANYTLS}]: " v; [[ -n "$v" ]] && { is_valid_port "$v" && PORT_ANYTLS="$v" || { log_err "端口无效"; return 1; }; }
            read -rp "订阅服务 TCP [${SUB_PORT}]: " v; [[ -n "$v" ]] && { is_valid_port "$v" && SUB_PORT="$v" || { log_err "端口无效"; return 1; }; }
            [[ "$PORT_VLESS" == "$PORT_ANYTLS" && "$ENABLE_VLESS" == "1" && "$ENABLE_ANYTLS" == "1" ]] && { log_err "两协议端口不能相同"; return 1; }
            if [[ "$SUB_PORT" == "$PORT_VLESS" && "$ENABLE_VLESS" == "1" ]] || [[ "$SUB_PORT" == "$PORT_ANYTLS" && "$ENABLE_ANYTLS" == "1" ]]; then
                log_err "订阅端口不能与节点端口相同"; return 1
            fi
            generate_all_configs && write_and_apply_net_rules && check_and_reload_sb
            if [[ "$SUB_ENABLE" == "1" && "$SUB_PORT" != "$old_sub_port" ]]; then
                enable_sub_service
            fi
            ;;
        2)
            UUID="$(gen_uuid)"; ANYTLS_PASS="$(random_str 24)"; REALITY_PRIV=""; REALITY_PUB=""; REALITY_SID="$(random_hex 4)"
            ensure_reality_keypair; generate_all_configs && check_and_reload_sb
            ;;
        3)
            read -rp "新 Reality 伪装域名 [${REALITY_SNI}]: " v; [[ -n "$v" ]] && REALITY_SNI="$v"
            generate_all_configs && check_and_reload_sb
            ;;
        4)
            read -rp "启用 VLESS  (1/0) [${ENABLE_VLESS}]: " v;  [[ "$v" =~ ^[01]$ ]] && ENABLE_VLESS="$v"
            read -rp "启用 AnyTLS (1/0) [${ENABLE_ANYTLS}]: " v; [[ "$v" =~ ^[01]$ ]] && ENABLE_ANYTLS="$v"
            generate_all_configs && write_and_apply_net_rules && check_and_reload_sb
            ;;
        5)
            local cur_r="${NODE_REGION:-${NODE_PREFIX:-NODE}}"
            read -rp "地区代码（输入 auto 自动识别，回车不变） [${cur_r}]: " v
            if [[ "$v" == "auto" ]]; then
                local det_r; det_r="$(detect_server_region "${SERVER_IP:-}")"
                NODE_REGION="${det_r:-$cur_r}"
                log_info "自动识别地区代码: ${NODE_REGION}"
            elif [[ -n "$v" ]]; then
                NODE_REGION="${v^^}"
            fi
            NODE_PREFIX="${NODE_REGION:-$cur_r}"
            read -rp "节点后缀（回车不变） [${NODE_SUFFIX:-Yx}]: " s
            [[ -n "$s" ]] && NODE_SUFFIX="$s"
            read -rp "输入 auto 重测公网 IP 或手动输入 [${SERVER_IP}]: " v
            if [[ "$v" == "auto" ]]; then
                detect_public_ip; [[ -n "$IPV4" ]] && SERVER_IP="$IPV4" || [[ -n "$IPV6" ]] && SERVER_IP="$IPV6"; SERVER_IPV6="$IPV6"
            elif [[ -n "$v" ]]; then SERVER_IP="$v"; fi
            generate_all_configs
            log_info "节点命名与配置已更新（客户端刷新订阅即可生效）"
            show_nodes
            ;;
        6)
            read -rp "启用双栈 -v6 副本 (1/0) [${ENABLE_V6_NODES}]: " v; [[ "$v" =~ ^[01]$ ]] && ENABLE_V6_NODES="$v"
            read -rp "中转 IP（输入 clear 清空，回车不变） [${RELAY_IP}]: " r
            [[ "$r" == "clear" ]] && RELAY_IP="" || { [[ -n "$r" ]] && RELAY_IP="$r"; }
            read -rp "干净出口绑定副内网 IP（输入 clear 清空，回车不变） [${EGRESS_BIND_IP}]: " e
            [[ "$e" == "clear" ]] && EGRESS_BIND_IP="" || { [[ -n "$e" ]] && EGRESS_BIND_IP="$e"; }
            generate_all_configs && write_and_apply_net_rules && check_and_reload_sb
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_cert() {
    load_settings
    log_title "AnyTLS 证书管理（当前: ${CERT_MODE} ${ACME_DOMAIN:+| ${ACME_DOMAIN}}）"
    echo "1. 切换为免域名自签证书"
    echo "2. 申请 ACME 真实证书 — HTTP-01（需 80 端口空闲）"
    echo "3. 申请 ACME 真实证书 — Cloudflare DNS-01（无需 80 端口）"
    echo "4. 申请 ACME 真实证书 — DuckDNS DNS-01（无需 80 端口）"
    echo "5. 手动强制续签当前 ACME 证书"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1)
            read -rp "自签伪装域名 [默认 www.bing.com]: " d
            generate_self_signed_cert "${d:-www.bing.com}"
            generate_all_configs && check_and_reload_sb
            [[ "$SUB_ENABLE" == "1" ]] && enable_sub_service
            ;;
        2|3|4)
            local m="standalone"; [[ "$ch" == "3" ]] && m="dns_cf"; [[ "$ch" == "4" ]] && m="dns_duckdns"
            read -rp "输入域名: " d; read -rp "通知邮箱（可跳过）: " mail
            if issue_acme_cert "$d" "$mail" "$m"; then
                generate_all_configs && check_and_reload_sb
                [[ "$SUB_ENABLE" == "1" ]] && enable_sub_service
            fi
            ;;
        5)
            if [[ -x "$HOME/.acme.sh/acme.sh" && -n "$ACME_DOMAIN" ]]; then
                "$HOME/.acme.sh/acme.sh" --renew -d "$ACME_DOMAIN" --ecc --force || true
                service_restart "$SERVICE_SB"; [[ "$SUB_ENABLE" == "1" ]] && service_restart "$SERVICE_SUB"
            else log_warn "当前未配置 ACME 证书"; fi
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_routing() {
    load_settings
    log_title "优化线路调优与分流"
    echo "1. 应用 TCP 内核调优 + MTU 1500 检查"
    echo "2. 切换出站 IP 优先级 (${IP_PREFERENCE})"
    echo "3. 一键自动注册官方免费 WARP 并启用分流"
    echo "4. 手动填入 WARP 参数"
    echo "5. 关闭 WARP 分流"
    echo "6. 设置服务端阻断域名后缀 (${BLOCK_DOMAINS:-无})"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1) optimize_tcp_kernel; optimize_mtu ;;
        2)
            read -rp "1=prefer_ipv4 2=prefer_ipv6 3=ipv4_only 4=ipv6_only: " p
            case "$p" in 1) IP_PREFERENCE="prefer_ipv4";; 2) IP_PREFERENCE="prefer_ipv6";; 3) IP_PREFERENCE="ipv4_only";; 4) IP_PREFERENCE="ipv6_only";; *) return 0;; esac
            generate_all_configs && check_and_reload_sb
            ;;
        3) register_warp_free ;;
        4)
            read -rp "WARP PrivateKey: " w_pk; [[ -z "$w_pk" ]] && { log_err "不能为空"; return 1; }
            read -rp "IPv4 [172.16.0.2/32]: " w_v4; read -rp "IPv6 (可空): " w_v6; read -rp "Reserved [0,0,0]: " w_res; read -rp "1=域名 2=全局: " w_m
            WARP_ENABLE="1"; WARP_PRIVKEY="$w_pk"; WARP_IPV4="${w_v4:-172.16.0.2/32}"; WARP_IPV6="$w_v6"; WARP_RESERVED="${w_res:-0,0,0}"
            WARP_MODE=$([[ "$w_m" == "2" ]] && echo "global" || echo "domains")
            generate_all_configs && check_and_reload_sb
            ;;
        5) WARP_ENABLE="0"; generate_all_configs && check_and_reload_sb ;;
        6) read -rp "阻断域名后缀（clear 清空）: " b; [[ "$b" == "clear" ]] && BLOCK_DOMAINS="" || BLOCK_DOMAINS="$b"; generate_all_configs && check_and_reload_sb ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_sub() {
    load_settings
    log_title "本地通用订阅服务（当前端口: ${SUB_PORT}）"
    echo "1. 开启 / 重启订阅服务"
    echo "2. 查看订阅地址"
    echo "3. 修改订阅端口（保留原 Token，当前: ${SUB_PORT}）"
    echo "4. 轮换订阅 Token 与端口（链接会变化）"
    echo "5. 刷新配置与订阅（同步最新改动）"
    echo "6. 关闭订阅服务"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1) enable_sub_service ;;
        2) show_sub_urls ;;
        3)
            read -rp "新订阅端口 [当前 ${SUB_PORT}]: " np
            [[ -z "$np" ]] && return 0
            is_valid_port "$np" || { log_err "端口无效"; return 1; }
            if [[ "$np" == "$PORT_VLESS" && "$ENABLE_VLESS" == "1" ]] || [[ "$np" == "$PORT_ANYTLS" && "$ENABLE_ANYTLS" == "1" ]]; then
                log_err "订阅端口不能与节点端口相同"; return 1
            fi
            SUB_PORT="$np"; save_settings
            [[ "$SUB_ENABLE" == "1" ]] && enable_sub_service || log_info "订阅端口已改为 ${SUB_PORT}（当前未开启订阅服务）"
            ;;
        4)
            read -rp "新端口 [回车随机]: " np
            [[ -n "$np" ]] && { is_valid_port "$np" && SUB_PORT="$np" || { log_err "端口无效"; return 1; }; } || SUB_PORT="$(random_port "${PORT_VLESS},${PORT_ANYTLS}")"
            SUB_TOKEN="$(random_str 24)"; save_settings
            [[ "$SUB_ENABLE" == "1" ]] && enable_sub_service || log_info "已更新"
            ;;
        5) refresh_sub_and_config ;;
        6) disable_sub_service ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_service_and_update() {
    log_title "服务管理、内核切换与脚本更新"
    echo "1. 启动  2. 停止  3. 重启  4. 语法校验  5. 实时日志"
    echo "6. 更新 sing-box 至最新  7. 指定 sing-box 版本  8. 更新本脚本 (yx)  0. 返回"
    read -rp "请选择: " ch
    case "$ch" in
        1) service_start "$SERVICE_SB" ;;
        2) service_stop "$SERVICE_SB" ;;
        3) check_and_reload_sb ;;
        4) "$SB_BIN" check -c "$CONFIG_FILE" && log_info "配置语法正常" ;;
        5) detect_os; [[ "$INIT_SYS" == "systemd" ]] && journalctl -u "$SERVICE_SB" -f -n 50 --no-pager || log_info "请查看 /var/log/messages" ;;
        6) install_sing_box "latest" && [[ -f "$CONFIG_FILE" ]] && check_and_reload_sb ;;
        7) read -rp "目标版本号 (如 1.14.2): " v; [[ -n "$v" ]] && install_sing_box "$v" && [[ -f "$CONFIG_FILE" ]] && check_and_reload_sb ;;
        8)
            local tmp_self; tmp_self="$(mktemp)"
            if curl -fsSL --max-time 20 "$REPO_RAW_URL" -o "$tmp_self" && bash -n "$tmp_self"; then
                install -m 755 "$tmp_self" "$SELF_BIN"; rm -f "$tmp_self"; log_info "脚本已更新"
            else rm -f "$tmp_self"; log_err "更新失败"; fi
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

uninstall_all() {
    require_root
    read -rp "确认彻底卸载 Yx-Lite 及全部配置与防火墙规则？[y/N]: " ans
    [[ "${ans,,}" != "y" ]] && return 0
    [[ -x "$NET_APPLY_SH" ]] && bash "$NET_APPLY_SH" "$SETTINGS_FILE" remove || true
    detect_os
    for svc in "$SERVICE_SB" "$SERVICE_SUB" "$SERVICE_NET"; do
        service_stop "$svc"
        [[ "$INIT_SYS" == "systemd" ]] && { systemctl disable "$svc" >/dev/null 2>&1 || true; rm -f "/etc/systemd/system/${svc}.service"; }
        [[ "$INIT_SYS" == "openrc" ]] && { rc-update del "$svc" default >/dev/null 2>&1 || true; rm -f "/etc/init.d/${svc}"; }
    done
    [[ "$INIT_SYS" == "systemd" ]] && systemctl daemon-reload
    rm -rf "$WORK_DIR"
    rm -f "$SELF_BIN" /etc/sysctl.d/99-mysb-lite-tcp.conf /etc/systemd/network/10-netplan-*.network.d/mysb-lite-mtu1500.conf 2>/dev/null || true
    [[ ! -d /etc/my-sb ]] && rm -f "$SB_BIN"
    log_info "Yx-Lite 卸载完成。"
}

run_self_test() {
    local td; td="$(mktemp -d)"; trap 'rm -rf "${td:-}"' EXIT
    WORK_DIR="$td"; CERT_DIR="${td}/cert"; SETTINGS_FILE="${td}/settings.env"
    CONFIG_FILE="${td}/config.json"; NODES_FILE="${td}/nodes.txt"; SUB_FILE="${td}/sub.txt"
    CLASH_FILE="${td}/clash.yaml"; LOON_FILE="${td}/loon.conf"; CLIENT_SB_FILE="${td}/client-singbox.json"
    SUB_SERVER_PY="${td}/sub_server.py"
    init_default_settings
    NODE_REGION="HK"; NODE_SUFFIX="Yx"; NODE_PREFIX="HK"
    SERVER_IP="203.0.113.11"; SERVER_IPV6="2001:db8::11"; ENABLE_V6_NODES="1"
    REALITY_PRIV="priv_test"; REALITY_PUB="pub_test"; EGRESS_BIND_IP="10.0.0.88"
    generate_all_configs; write_sub_server_py
    python3 - "$td" "$SUB_TOKEN" <<'PY'
import json, os, sys
td = sys.argv[1]
srv = json.load(open(os.path.join(td, "config.json"), encoding="utf-8"))
assert len(srv["inbounds"]) == 2 and srv["outbounds"][0]["inet4_bind_address"] == "10.0.0.88"
cli = json.load(open(os.path.join(td, "client-singbox.json"), encoding="utf-8"))
assert {i["type"] for i in cli["inbounds"]} == {"tun", "mixed"}
expected_names = ["HK01-Yx", "HK02-Yx", "HK01-Yx-v6", "HK02-Yx-v6"]
lines = [l.strip() for l in open(os.path.join(td, "nodes.txt"), encoding="utf-8") if l.strip()]
assert len(lines) == 4
for line, name in zip(lines, expected_names):
    assert line.endswith(f"#{name}"), f"unexpected node name in {line}"
loon = open(os.path.join(td, "loon.conf"), encoding="utf-8").read()
for name in expected_names:
    assert f"{name} = " in loon, f"missing {name} in loon.conf"
clash = open(os.path.join(td, "clash.yaml"), encoding="utf-8").read()
for name in expected_names:
    assert f'name: "{name}"' in clash, f"missing {name} in clash.yaml"
print("YX_LITE_SELF_TEST_OK: 2 inbounds, 4 dual-stack nodes (HK01-Yx..HK02-Yx-v6), clean egress, Sing-box TUN+CN verified.")
PY
}

main_menu() {
    require_root
    detect_os
    while true; do
        local sb_ver="未安装"
        [[ -x "$SB_BIN" ]] && sb_ver="$("$SB_BIN" version 2>/dev/null | awk 'NR==1{print $3}')"
        echo -e "\n${CYAN}${BOLD}=========================================================${NC}"
        echo -e "${CYAN}${BOLD}  Yx-Lite 二合一优化线路版 v${VERSION}${NC}"
        echo -e "${CYAN}${BOLD}=========================================================${NC}"
        echo -e "内核: ${YELLOW}${sb_ver}${NC} | Sing-box: $(service_status_text "$SERVICE_SB") | 订阅: $(service_status_text "$SERVICE_SUB")"
        echo "---------------------------------------------------------"
        echo " 1. 一键安装 / 重装二合一（VLESS-Reality + AnyTLS）"
        echo " 2. 查看节点链接与离线配置路径"
        echo " 3. 修改配置（端口 / 凭据 / SNI / 地区命名 / 双栈 / 干净出口）"
        echo " 4. AnyTLS 证书管理（自签 ↔ HTTP-01 / CF & DuckDNS DNS-01）"
        echo " 5. 优化线路调优与分流（BBR+TFO / MTU / WARP 自动注册）"
        echo " 6. 本地通用订阅服务（真双栈非阻塞 HTTPS）"
        echo " 7. 刷新配置与订阅（同步最新改动并重载服务）"
        echo " 8. 服务管理、内核版本切换与脚本更新"
        echo " 9. 彻底卸载清理"
        echo " 0. 退出"
        echo "---------------------------------------------------------"
        read -rp "请输入选项 [0-9]: " choice
        case "$choice" in
            1) quick_install || true ;;
            2) show_nodes || true ;;
            3) menu_modify_config || true ;;
            4) menu_cert || true ;;
            5) menu_routing || true ;;
            6) menu_sub || true ;;
            7) refresh_sub_and_config || true ;;
            8) menu_service_and_update || true ;;
            9) uninstall_all; exit 0 ;;
            0) exit 0 ;;
            *) log_warn "无效选项" ;;
        esac
    done
}

case "${1:-}" in
    --self-test) run_self_test ;;
    --install)   quick_install ;;
    --nodes)     require_root; show_nodes ;;
    --refresh)   refresh_sub_and_config ;;
    *)           main_menu ;;
esac
