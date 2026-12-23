#!/usr/bin/env bash
# ==============================================================================
# MySB-Lite - 自建安全版 Sing-box 二合一优化线路专用脚本
#             (仅 VLESS-Reality-Vision + AnyTLS，纯 TCP 极简版)
# ------------------------------------------------------------------------------
# 适用场景：CN2 GIA / 9929 / CMIN2 / 精品优化直连线路 VPS
# 设计原则：
#   1. 100% 明文可读、单文件自包含、零混淆、零遥测回传、零第三方订阅转换。
#   2. 二进制仅从 GitHub 官方 (SagerNet/sing-box) 下载，并核验官方 SHA-256。
#   3. 严格遵循 sing-box 1.12 ~ 1.14+ 规范（无弃用字段，开启 tcp_fast_open）。
#   4. 纯 TCP 双协议：VLESS-Reality-Vision (优先 443) + AnyTLS (动态填充 + 连接池)。
#   5. 内置优化线路 TCP 调优（BBR + fq + TFO + 缓冲区），不含 UDP/Argo 冗余组件。
#   6. 本地离线生成分享链接、Base64 订阅、Clash/Mihomo YAML、Sing-box 客户端 JSON。
# ==============================================================================

set -euo pipefail

VERSION="1.0.0"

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

SB_BIN="${MYSB_SB_BIN:-/usr/local/bin/sing-box}"
SELF_BIN="/usr/local/bin/yx"

SERVICE_SB="mysb-lite-sing-box"
SERVICE_SUB="mysb-lite-sub"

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
            exit 1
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
            DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null
            DEBIAN_FRONTEND=noninteractive apt-get install -y curl tar openssl python3 ca-certificates qrencode >/dev/null 2>&1 \
                || DEBIAN_FRONTEND=noninteractive apt-get install -y curl tar openssl python3 ca-certificates >/dev/null
            ;;
        dnf)
            dnf install -y curl tar openssl python3 ca-certificates qrencode >/dev/null 2>&1 \
                || dnf install -y curl tar openssl python3 ca-certificates >/dev/null
            ;;
        yum)
            yum install -y curl tar openssl python3 ca-certificates >/dev/null
            ;;
        apk)
            apk update >/dev/null
            apk add --no-cache bash curl tar openssl python3 ca-certificates coreutils >/dev/null
            ;;
        *)
            log_err "未识别的包管理器，请手动安装: curl tar openssl python3"
            exit 1
            ;;
    esac
}

is_tcp_port_free() {
    local port="$1"
    python3 - "$port" <<'PY'
import socket, sys
p = int(sys.argv[1])
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    s.bind(("0.0.0.0", p))
    sys.exit(0)
except OSError:
    sys.exit(1)
finally:
    s.close()
PY
}

random_port() {
    python3 -c 'import random, socket
for _ in range(200):
    p = random.randint(10000, 60000)
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(("0.0.0.0", p))
        print(p)
        break
    except OSError:
        pass
    finally:
        s.close()
else:
    print(random.randint(20000, 50000))
'
}

random_str() {
    local len="${1:-20}"
    python3 -c "import secrets, string; a=string.ascii_letters+string.digits; print(''.join(secrets.choice(a) for _ in range(${len})))"
}

random_hex() {
    local bytes="${1:-4}"
    python3 -c "import secrets; print(secrets.token_hex(${bytes}))"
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

# ==============================================================================
# 配置状态存取（settings.env）
# ==============================================================================

init_default_settings() {
    NODE_PREFIX="${NODE_PREFIX:-OptLine}"
    SERVER_IP="${SERVER_IP:-}"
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
    PORT_ANYTLS="${PORT_ANYTLS:-$(random_port)}"
    while [[ "$PORT_ANYTLS" == "$PORT_VLESS" ]]; do
        PORT_ANYTLS="$(random_port)"
    done

    UUID="${UUID:-$(gen_uuid)}"
    ANYTLS_PASS="${ANYTLS_PASS:-$(random_str 24)}"

    REALITY_SNI="${REALITY_SNI:-www.apple.com}"
    REALITY_PRIV="${REALITY_PRIV:-}"
    REALITY_PUB="${REALITY_PUB:-}"
    REALITY_SID="${REALITY_SID:-$(random_hex 4)}"

    CERT_MODE="${CERT_MODE:-self}"       # self | acme
    CERT_DOMAIN="${CERT_DOMAIN:-www.bing.com}"
    ACME_DOMAIN="${ACME_DOMAIN:-}"

    WARP_ENABLE="${WARP_ENABLE:-0}"      # 0 | 1
    WARP_MODE="${WARP_MODE:-domains}"    # domains | global
    WARP_PRIVKEY="${WARP_PRIVKEY:-}"
    WARP_IPV4="${WARP_IPV4:-172.16.0.2/32}"
    WARP_IPV6="${WARP_IPV6:-}"
    WARP_RESERVED="${WARP_RESERVED:-0,0,0}"
    WARP_ENDPOINT="${WARP_ENDPOINT:-engage.cloudflareclient.com}"
    WARP_PORT="${WARP_PORT:-2408}"
    WARP_DOMAINS="${WARP_DOMAINS:-openai.com,chatgpt.com,oaistatic.com,oaiusercontent.com,claude.ai,anthropic.com,netflix.com}"

    BLOCK_DOMAINS="${BLOCK_DOMAINS:-}"

    SUB_ENABLE="${SUB_ENABLE:-0}"
    SUB_PORT="${SUB_PORT:-$(random_port)}"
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
NODE_PREFIX=$(printf '%q' "$NODE_PREFIX")
SERVER_IP=$(printf '%q' "$SERVER_IP")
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
# 官方 sing-box 二进制下载（带 SHA-256 校验）
# ==============================================================================

verify_sha256() {
    local file="$1"
    local expected="$2"
    if [[ -z "$expected" ]]; then
        log_warn "上游未提供 SHA-256 摘要，跳过摘要核验"
        return 0
    fi
    local actual
    actual="$(python3 -c 'import hashlib, sys; h=hashlib.sha256();
with open(sys.argv[1],"rb") as f:
    for b in iter(lambda: f.read(65536), b""): h.update(b)
print(h.hexdigest())' "$file")"
    if [[ "${actual,,}" != "${expected,,}" ]]; then
        log_err "SHA-256 校验失败！"
        log_err "  期望: $expected"
        log_err "  实际: $actual"
        return 1
    fi
    log_info "SHA-256 校验通过: ${actual:0:16}..."
}

install_sing_box() {
    detect_os
    detect_arch

    log_info "正在从 GitHub 官方 (SagerNet/sing-box) 查询最新稳定版本..."
    local api_json
    api_json="$(curl -fsSL --max-time 20 "https://api.github.com/repos/SagerNet/sing-box/releases/latest")"

    local suffix=""
    [[ "$IS_MUSL" == "1" ]] && suffix="-musl"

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
    sys.exit("No matching asset found for " + arch)
digest = chosen.get("digest", "")
digest = digest.split(":", 1)[1] if digest.startswith("sha256:") else ""
print(tag)
print(chosen["name"])
print(chosen["browser_download_url"])
print(digest)
PY
)"

    local tag asset_name dl_url sha256_expected
    tag="$(echo "$meta" | sed -n '1p')"
    asset_name="$(echo "$meta" | sed -n '2p')"
    dl_url="$(echo "$meta" | sed -n '3p')"
    sha256_expected="$(echo "$meta" | sed -n '4p')"

    log_info "目标版本: ${tag} (${asset_name})"
    log_info "官方下载地址: ${dl_url}"

    local tmpdir
    tmpdir="$(mktemp -d)"
    trap 'rm -rf "${tmpdir:-}"' RETURN

    curl -fL --progress-bar --max-time 180 -o "${tmpdir}/${asset_name}" "$dl_url"
    verify_sha256 "${tmpdir}/${asset_name}" "$sha256_expected"

    tar -xzf "${tmpdir}/${asset_name}" -C "$tmpdir"
    local extracted_bin
    extracted_bin="$(find "$tmpdir" -type f -name sing-box | head -n 1)"
    if [[ -z "$extracted_bin" ]]; then
        log_err "解压后未找到 sing-box 可执行文件"
        exit 1
    fi

    install -m 755 "$extracted_bin" "$SB_BIN"
    log_info "sing-box 安装完成: $("$SB_BIN" version | head -n 1)"
}

# ==============================================================================
# AnyTLS 证书管理（自签 ECDSA / 官方 acme.sh）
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

issue_acme_cert() {
    local domain="$1"
    local email="${2:-}"
    if [[ -z "$domain" ]]; then
        log_err "域名不能为空"
        return 1
    fi

    log_info "准备使用官方 acme.sh 为 ${domain} 申请 Let's Encrypt 证书（需 80 端口空闲且域名已解析到本机）"
    if [[ ! -x "$HOME/.acme.sh/acme.sh" ]]; then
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
    fi

    "$HOME/.acme.sh/acme.sh" --set-default-ca --server letsencrypt
    "$HOME/.acme.sh/acme.sh" --issue -d "$domain" --standalone --keylength ec-256 --force

    mkdir -p "$CERT_DIR"
    chmod 700 "$CERT_DIR"
    local reload_cmd="systemctl restart ${SERVICE_SB} ${SERVICE_SUB} >/dev/null 2>&1 || (rc-service ${SERVICE_SB} restart; rc-service ${SERVICE_SUB} restart) >/dev/null 2>&1 || true"
    "$HOME/.acme.sh/acme.sh" --install-cert -d "$domain" --ecc \
        --fullchain-file "${CERT_DIR}/cert.pem" \
        --key-file "${CERT_DIR}/private.key" \
        --reloadcmd "$reload_cmd"

    chmod 600 "${CERT_DIR}/private.key"
    chmod 644 "${CERT_DIR}/cert.pem"
    CERT_MODE="acme"
    ACME_DOMAIN="$domain"
    log_info "ACME 真实证书签发并安装成功（已配置自动续签）"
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
            parts = shlex.split(v)
            cfg[k] = parts[0] if parts else ""
    return cfg

cfg = load_env(settings_path)

def as_bool(k):
    return cfg.get(k, "0") == "1"

def as_int(k, default=0):
    try:
        return int(cfg.get(k, str(default)))
    except ValueError:
        return default

def split_csv(val):
    return [x.strip() for x in val.split(",") if x.strip()]

def url_host(host):
    return f"[{host}]" if (":" in host and not host.startswith("[")) else host

node_prefix   = cfg.get("NODE_PREFIX") or "OptLine"
server_ip     = cfg.get("SERVER_IP") or "127.0.0.1"
ip_pref       = cfg.get("IP_PREFERENCE") or "prefer_ipv4"

en_vless      = as_bool("ENABLE_VLESS")
en_anytls     = as_bool("ENABLE_ANYTLS")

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

warp_enable   = as_bool("WARP_ENABLE")
warp_mode     = cfg.get("WARP_MODE") or "domains"
warp_privkey  = cfg.get("WARP_PRIVKEY") or ""
warp_ipv4     = cfg.get("WARP_IPV4") or "172.16.0.2/32"
warp_ipv6     = cfg.get("WARP_IPV6") or ""
warp_reserved = [int(x) for x in split_csv(cfg.get("WARP_RESERVED", "0,0,0"))]
warp_endpoint = cfg.get("WARP_ENDPOINT") or "engage.cloudflareclient.com"
warp_port     = as_int("WARP_PORT", 2408)
warp_domains  = split_csv(cfg.get("WARP_DOMAINS", ""))

block_domains = split_csv(cfg.get("BLOCK_DOMAINS", ""))

cert_pem = os.path.join(cert_dir, "cert.pem")
key_pem  = os.path.join(cert_dir, "private.key")

use_acme = (cert_mode == "acme" and bool(acme_domain))
tls_host = acme_domain if use_acme else server_ip
tls_sni  = acme_domain if use_acme else cert_domain
insecure = 0 if use_acme else 1
skip_cert_verify = not use_acme

# ------------------------------------------------------------------------------
# 1. 服务端 config.json（sing-box 1.12 ~ 1.14+ 规范，纯 TCP 优化）
# ------------------------------------------------------------------------------
inbounds = []

if en_vless:
    inbounds.append({
        "type": "vless",
        "tag": "vless-reality-in",
        "listen": "::",
        "listen_port": p_vless,
        "tcp_fast_open": True,
        "users": [
            {
                "name": "default",
                "uuid": uuid_val,
                "flow": "xtls-rprx-vision",
            }
        ],
        "tls": {
            "enabled": True,
            "server_name": reality_sni,
            "reality": {
                "enabled": True,
                "handshake": {
                    "server": reality_sni,
                    "server_port": 443,
                },
                "private_key": reality_priv,
                "short_id": [reality_sid],
            },
        },
    })

if en_anytls:
    inbounds.append({
        "type": "anytls",
        "tag": "anytls-in",
        "listen": "::",
        "listen_port": p_anytls,
        "tcp_fast_open": True,
        "users": [
            {
                "name": "default",
                "password": anytls_pass,
            }
        ],
        "padding_scheme": [
            "stop=8",
            "0=30-30",
            "1=100-400",
            "2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000",
            "3=9-9,500-1000",
            "4=500-1000",
            "5=500-1000",
            "6=500-1000",
            "7=500-1000",
        ],
        "tls": {
            "enabled": True,
            "certificate_path": cert_pem,
            "key_path": key_pem,
        },
    })

outbounds = [{"type": "direct", "tag": "direct"}]
endpoints = []
route_rules = [{"action": "sniff"}]

if block_domains:
    route_rules.append({
        "domain_suffix": block_domains,
        "action": "reject",
    })

final_outbound = "direct"

if warp_enable and warp_privkey:
    wg_addrs = [warp_ipv4]
    if warp_ipv6:
        wg_addrs.append(warp_ipv6)
    endpoints.append({
        "type": "wireguard",
        "tag": "warp-ep",
        "mtu": 1280,
        "address": wg_addrs,
        "private_key": warp_privkey,
        "peers": [
            {
                "address": warp_endpoint,
                "port": warp_port,
                "public_key": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
                "allowed_ips": ["0.0.0.0/0", "::/0"],
                "reserved": warp_reserved if len(warp_reserved) == 3 else [0, 0, 0],
            }
        ],
    })
    if warp_mode == "global":
        final_outbound = "warp-ep"
    elif warp_domains:
        route_rules.append({
            "domain_suffix": warp_domains,
            "action": "route",
            "outbound": "warp-ep",
        })

server_config = {
    "log": {"level": "info", "timestamp": True},
    "dns": {
        "servers": [{"type": "local", "tag": "dns-local"}],
        "final": "dns-local",
        "strategy": ip_pref,
    },
    "inbounds": inbounds,
    "outbounds": outbounds,
    "route": {
        "rules": route_rules,
        "final": final_outbound,
        "default_domain_resolver": {
            "server": "dns-local",
            "strategy": ip_pref,
        },
    },
}
if endpoints:
    server_config["endpoints"] = endpoints

config_path = os.path.join(work_dir, "config.json")
with open(config_path, "w", encoding="utf-8") as f:
    json.dump(server_config, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod(config_path, 0o600)

# ------------------------------------------------------------------------------
# 2. 分享链接 + Clash/Mihomo + Loon + Sing-box 客户端配置
# ------------------------------------------------------------------------------
links = []
clash_proxies = []
loon_lines = []
sb_outbounds = []
proxy_names = []

def loon_bool(b):
    return "true" if b else "false"

if en_vless:
    name = f"{node_prefix}-VLESS-Reality"
    q = urllib.parse.urlencode({
        "encryption": "none",
        "flow": "xtls-rprx-vision",
        "security": "reality",
        "sni": reality_sni,
        "fp": "chrome",
        "pbk": reality_pub,
        "sid": reality_sid,
        "type": "tcp",
    })
    links.append(f"vless://{uuid_val}@{url_host(server_ip)}:{p_vless}?{q}#{urllib.parse.quote(name)}")
    clash_proxies.append({
        "name": name,
        "type": "vless",
        "server": server_ip,
        "port": p_vless,
        "uuid": uuid_val,
        "network": "tcp",
        "tls": True,
        "udp": True,
        "flow": "xtls-rprx-vision",
        "servername": reality_sni,
        "client-fingerprint": "chrome",
        "reality-opts": {
            "public-key": reality_pub,
            "short-id": reality_sid,
        },
    })
    loon_lines.append(
        f'{name} = VLESS,{server_ip},{p_vless},"{uuid_val}",transport=tcp,flow=xtls-rprx-vision,'
        f'public-key="{reality_pub}",short-id={reality_sid},over-tls=true,sni={reality_sni},tls-profile=chrome,udp=true'
    )
    sb_outbounds.append({
        "type": "vless",
        "tag": name,
        "server": server_ip,
        "server_port": p_vless,
        "uuid": uuid_val,
        "flow": "xtls-rprx-vision",
        "tls": {
            "enabled": True,
            "server_name": reality_sni,
            "utls": {"enabled": True, "fingerprint": "chrome"},
            "reality": {
                "enabled": True,
                "public_key": reality_pub,
                "short_id": reality_sid,
            },
        },
    })
    proxy_names.append(name)

if en_anytls:
    name = f"{node_prefix}-AnyTLS"
    q = urllib.parse.urlencode({
        "sni": tls_sni,
        "insecure": str(insecure),
    })
    links.append(f"anytls://{anytls_pass}@{url_host(tls_host)}:{p_anytls}/?{q}#{urllib.parse.quote(name)}")
    clash_proxies.append({
        "name": name,
        "type": "anytls",
        "server": tls_host,
        "port": p_anytls,
        "password": anytls_pass,
        "client-fingerprint": "chrome",
        "udp": True,
        "idle-session-check-interval": 30,
        "idle-session-timeout": 30,
        "min-idle-session": 1,
        "sni": tls_sni,
        "skip-cert-verify": skip_cert_verify,
    })
    loon_lines.append(
        f'{name} = AnyTLS,{tls_host},{p_anytls},"{anytls_pass}",sni={tls_sni},'
        f'skip-cert-verify={loon_bool(skip_cert_verify)},tls-profile=chrome,idle-session-timeout=30,udp=true'
    )
    sb_outbounds.append({
        "type": "anytls",
        "tag": name,
        "server": tls_host,
        "server_port": p_anytls,
        "password": anytls_pass,
        "idle_session_check_interval": "30s",
        "idle_session_timeout": "30s",
        "min_idle_session": 1,
        "tls": {
            "enabled": True,
            "server_name": tls_sni,
            "utls": {"enabled": True, "fingerprint": "chrome"},
            "insecure": skip_cert_verify,
        },
    })
    proxy_names.append(name)

nodes_text = "\n".join(links) + ("\n" if links else "")
with open(os.path.join(work_dir, "nodes.txt"), "w", encoding="utf-8") as f:
    f.write(nodes_text)
with open(os.path.join(work_dir, "sub.txt"), "w", encoding="utf-8") as f:
    f.write(base64.b64encode(nodes_text.encode("utf-8")).decode("ascii") + "\n")
with open(os.path.join(work_dir, "loon.conf"), "w", encoding="utf-8") as f:
    f.write("# Generated locally by MySB-Lite for Loon\n[Proxy]\n")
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
                if v:
                    lines.extend(dump_yaml(v, indent + 2))
            elif isinstance(v, list):
                lines.append(f"{sp}{k}: []" if not v else f"{sp}{k}:")
                if v:
                    lines.extend(dump_yaml(v, indent + 2))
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
                        if v:
                            lines.extend(dump_yaml(v, indent + 4))
                    elif isinstance(v, list):
                        lines.append(f"{prefix}{k}: []" if not v else f"{prefix}{k}:")
                        if v:
                            lines.extend(dump_yaml(v, indent + 4))
                    else:
                        lines.append(f"{prefix}{k}: {yaml_scalar(v)}")
            else:
                lines.append(f"{sp}- {yaml_scalar(item)}")
    return lines

clash_doc = {
    "mixed-port": 7890,
    "allow-lan": False,
    "mode": "rule",
    "log-level": "info",
    "ipv6": True,
    "dns": {
        "enable": True,
        "enhanced-mode": "fake-ip",
        "fake-ip-range": "198.18.0.1/16",
        "nameserver": ["223.5.5.5", "119.29.29.29"],
        "fallback": ["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query"],
    },
    "proxies": clash_proxies,
    "proxy-groups": [
        {
            "name": "节点选择",
            "type": "select",
            "proxies": ["故障转移", "自动测速"] + proxy_names + ["DIRECT"],
        },
        {
            "name": "故障转移",
            "type": "fallback",
            "proxies": proxy_names if proxy_names else ["DIRECT"],
            "url": "https://www.gstatic.com/generate_204",
            "interval": 180,
        },
        {
            "name": "自动测速",
            "type": "url-test",
            "proxies": proxy_names if proxy_names else ["DIRECT"],
            "url": "https://www.gstatic.com/generate_204",
            "interval": 300,
        },
    ],
    "rules": [
        "GEOIP,LAN,DIRECT,no-resolve",
        "GEOIP,CN,DIRECT,no-resolve",
        "MATCH,节点选择",
    ],
}

with open(os.path.join(work_dir, "clash.yaml"), "w", encoding="utf-8") as f:
    f.write("# Generated locally by MySB-Lite (Optimized Line: VLESS-Reality + AnyTLS)\n")
    f.write("\n".join(dump_yaml(clash_doc)) + "\n")

client_outbounds = [
    {
        "type": "selector",
        "tag": "proxy",
        "outbounds": ["auto"] + proxy_names + ["direct"],
        "default": "auto",
    },
    {
        "type": "urltest",
        "tag": "auto",
        "outbounds": proxy_names if proxy_names else ["direct"],
        "url": "https://www.gstatic.com/generate_204",
        "interval": "5m",
    },
] + sb_outbounds + [{"type": "direct", "tag": "direct"}]

client_sb = {
    "log": {"level": "info", "timestamp": True},
    "dns": {
        "servers": [
            {"type": "https", "tag": "dns-remote", "server": "1.1.1.1", "detour": "proxy"},
            {"type": "udp", "tag": "dns-local", "server": "223.5.5.5"},
        ],
        "final": "dns-remote",
    },
    "inbounds": [
        {
            "type": "mixed",
            "tag": "mixed-in",
            "listen": "127.0.0.1",
            "listen_port": 7890,
        }
    ],
    "outbounds": client_outbounds,
    "route": {
        "rules": [
            {"action": "sniff"},
            {"protocol": "dns", "action": "hijack-dns"},
            {"ip_is_private": True, "action": "route", "outbound": "direct"},
        ],
        "final": "proxy",
        "auto_detect_interface": True,
        "default_domain_resolver": "dns-local",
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
    if [[ ! -x "$SB_BIN" ]]; then
        log_err "未找到 sing-box 可执行文件: $SB_BIN"
        return 1
    fi
    log_info "正在校验 sing-box 配置文件语法..."
    if ! "$SB_BIN" check -c "$CONFIG_FILE"; then
        log_err "配置文件校验未通过，已阻止重启服务！"
        return 1
    fi
    log_info "配置语法校验通过"
    service_restart "$SERVICE_SB"
}

# ==============================================================================
# 系统服务管理（systemd / OpenRC）
# ==============================================================================

setup_sb_service() {
    detect_os
    if [[ "$INIT_SYS" == "systemd" ]]; then
        cat > "/etc/systemd/system/${SERVICE_SB}.service" <<EOF
[Unit]
Description=MySB-Lite Sing-box Service (VLESS-Reality + AnyTLS)
Documentation=https://sing-box.sagernet.org
After=network-online.target nss-lookup.target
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
        systemctl enable "$SERVICE_SB" >/dev/null 2>&1
    elif [[ "$INIT_SYS" == "openrc" ]]; then
        cat > "/etc/init.d/${SERVICE_SB}" <<EOF
#!/sbin/openrc-run
name="${SERVICE_SB}"
description="MySB-Lite Sing-box Service"
command="${SB_BIN}"
command_args="run -c ${CONFIG_FILE}"
command_background="yes"
pidfile="/run/${SERVICE_SB}.pid"
rc_ulimit="-n 1048576"

depend() {
    need net
    after firewall
}
EOF
        chmod +x "/etc/init.d/${SERVICE_SB}"
        rc-update add "$SERVICE_SB" default >/dev/null 2>&1
    else
        log_warn "未检测到 systemd 或 OpenRC，请手动运行: ${SB_BIN} run -c ${CONFIG_FILE}"
    fi
}

service_start() {
    detect_os
    if [[ "$INIT_SYS" == "systemd" ]]; then systemctl start "$1"
    elif [[ "$INIT_SYS" == "openrc" ]]; then rc-service "$1" start; fi
}

service_stop() {
    detect_os
    if [[ "$INIT_SYS" == "systemd" ]]; then systemctl stop "$1" 2>/dev/null || true
    elif [[ "$INIT_SYS" == "openrc" ]]; then rc-service "$1" stop 2>/dev/null || true; fi
}

service_restart() {
    detect_os
    if [[ "$INIT_SYS" == "systemd" ]]; then systemctl restart "$1"
    elif [[ "$INIT_SYS" == "openrc" ]]; then rc-service "$1" restart; fi
}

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

# ==============================================================================
# 防火墙与优化线路专用 TCP 内核调优（BBR + fq + TFO + 缓冲区）
# ==============================================================================

open_firewall_ports() {
    local ports_tcp=()
    [[ "$ENABLE_VLESS" == "1" ]]  && ports_tcp+=("$PORT_VLESS")
    [[ "$ENABLE_ANYTLS" == "1" ]] && ports_tcp+=("$PORT_ANYTLS")
    [[ "$SUB_ENABLE" == "1" ]]    && ports_tcp+=("$SUB_PORT")

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "active"; then
        log_info "检测到 UFW 防火墙已启用，正在放行 TCP 端口..."
        for p in "${ports_tcp[@]}"; do ufw allow "${p}/tcp" >/dev/null 2>&1 || true; done
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        log_info "检测到 firewalld 已启用，正在放行 TCP 端口..."
        for p in "${ports_tcp[@]}"; do firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null 2>&1 || true; done
        firewall-cmd --reload >/dev/null 2>&1 || true
    else
        log_info "未检测到启用的 UFW/firewalld；如云厂商控制台有安全组，请放行上述 TCP 端口"
    fi
}

optimize_tcp_kernel() {
    log_info "正在应用优化线路专用 TCP 内核参数（BBR + fq + TFO + 缓冲区优化）..."
    cat > /etc/sysctl.d/99-mysb-lite-tcp.conf <<EOF
# MySB-Lite TCP optimization for low-latency optimized routes
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
EOF
    if sysctl --system >/dev/null 2>&1; then
        local cc tfo
        cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
        tfo="$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo unknown)"
        log_info "TCP 优化完成: congestion=${cc}, tcp_fastopen=${tfo}"
    else
        log_warn "无法应用 sysctl（可能位于受限容器或内核不支持部分参数）"
    fi
}

# ==============================================================================
# 本地安全通用订阅服务（单链接自适应 Clash/Loon/Sing-box/Base64 + 自动 HTTPS）
# ==============================================================================

write_sub_server_py() {
    cat > "$SUB_SERVER_PY" <<'PYEOF'
#!/usr/bin/env python3
"""安全只读本地通用订阅服务：
- 仅允许带有效随机 Token 的精确路径，其余一律 404；
- /sub/<TOKEN> 自动根据客户端 User-Agent（或 ?target=clash|loon|singbox|base64|nodes）
  返回对应格式：Clash/Mihomo/Stash -> clash.yaml，Loon -> loon.conf，
  Sing-box -> client-singbox.json，其他(Shadowrocket/v2rayN等) -> Base64 sub.txt；
- 当传入有效 ACME 证书与私钥路径时，自动启用原生 HTTPS (TLS)。
"""
import hmac
import http.server
import os
import ssl
import sys
import urllib.parse

WORK_DIR = sys.argv[1]
PORT = int(sys.argv[2])
TOKEN = sys.argv[3]
CERT_PEM = sys.argv[4] if len(sys.argv) > 4 else ""
KEY_PEM = sys.argv[5] if len(sys.argv) > 5 else ""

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

def detect_target(ua, query_params):
    forced = (query_params.get("target") or [""])[0].lower().strip()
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
    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        fmt_key = None
        if hmac.compare_digest(path, f"/sub/{TOKEN}"):
            fmt_key = detect_target(self.headers.get("User-Agent", ""), qs)
        else:
            for route, key in EXPLICIT_ROUTES.items():
                if hmac.compare_digest(path, route):
                    fmt_key = key
                    break

        if not fmt_key:
            self.send_response(404)
            self.end_headers()
            return

        fname, ctype, dl_name = FORMATS[fmt_key]
        fpath = os.path.join(WORK_DIR, fname)
        if not os.path.isfile(fpath):
            self.send_response(404)
            self.end_headers()
            return

        with open(fpath, "rb") as f:
            body = f.read()

        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Disposition", f'attachment; filename="{dl_name}"')
        self.send_header("Profile-Update-Interval", "24")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        return

class SafeHTTPServer(http.server.ThreadingHTTPServer):
    allow_reuse_address = True

if __name__ == "__main__":
    srv = SafeHTTPServer(("0.0.0.0", PORT), SafeSubHandler)
    if CERT_PEM and KEY_PEM and os.path.isfile(CERT_PEM) and os.path.isfile(KEY_PEM):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(certfile=CERT_PEM, keyfile=KEY_PEM)
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    srv.serve_forever()
PYEOF
    chmod 700 "$SUB_SERVER_PY"
}

enable_sub_service() {
    load_settings
    write_sub_server_py
    SUB_ENABLE="1"
    save_settings
    detect_os

    local tls_args=""
    if [[ "$CERT_MODE" == "acme" && -n "$ACME_DOMAIN" && -f "${CERT_DIR}/cert.pem" && -f "${CERT_DIR}/private.key" ]]; then
        tls_args=" ${CERT_DIR}/cert.pem ${CERT_DIR}/private.key"
    fi

    if [[ "$INIT_SYS" == "systemd" ]]; then
        cat > "/etc/systemd/system/${SERVICE_SUB}.service" <<EOF
[Unit]
Description=MySB-Lite Local Universal Subscription Server
After=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/env python3 ${SUB_SERVER_PY} ${WORK_DIR} ${SUB_PORT} ${SUB_TOKEN}${tls_args}
Restart=on-failure
RestartSec=3s

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable "$SERVICE_SUB" >/dev/null 2>&1
    elif [[ "$INIT_SYS" == "openrc" ]]; then
        cat > "/etc/init.d/${SERVICE_SUB}" <<EOF
#!/sbin/openrc-run
name="${SERVICE_SUB}"
description="MySB-Lite Local Universal Subscription Server"
command="/usr/bin/env"
command_args="python3 ${SUB_SERVER_PY} ${WORK_DIR} ${SUB_PORT} ${SUB_TOKEN}${tls_args}"
command_background="yes"
pidfile="/run/${SERVICE_SUB}.pid"

depend() {
    need net
}
EOF
        chmod +x "/etc/init.d/${SERVICE_SUB}"
        rc-update add "$SERVICE_SUB" default >/dev/null 2>&1
    fi

    open_firewall_ports
    service_restart "$SERVICE_SUB"
    show_sub_urls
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
    SUB_ENABLE="0"
    save_settings
    log_info "本地通用订阅服务已关闭"
}

show_sub_urls() {
    load_settings
    if [[ "$SUB_ENABLE" != "1" ]]; then
        log_warn "本地通用订阅服务当前未开启（默认关闭以减少暴露面）"
        return 0
    fi
    local scheme="http"
    local host="$SERVER_IP"
    if [[ "$CERT_MODE" == "acme" && -n "$ACME_DOMAIN" && -f "${CERT_DIR}/cert.pem" ]]; then
        scheme="https"
        host="$ACME_DOMAIN"
    fi
    [[ "$host" == *:* ]] && host="[${host}]"

    log_title "本地通用订阅链接（请妥善保管 Token，切勿外泄）"
    echo -e "${GREEN}${BOLD}★ 万能自适应通用订阅（Clash / Loon / Sing-box / Shadowrocket / v2rayN 一链通用）：${NC}"
    echo -e "  ${CYAN}${scheme}://${host}:${SUB_PORT}/sub/${SUB_TOKEN}${NC}\n"
    echo -e "指定格式独立链接（按需备用）："
    echo -e "  Clash / Mihomo (Clash Party): ${CYAN}${scheme}://${host}:${SUB_PORT}/clash/${SUB_TOKEN}${NC}"
    echo -e "  Loon 原生订阅:                ${CYAN}${scheme}://${host}:${SUB_PORT}/loon/${SUB_TOKEN}${NC}"
    echo -e "  Sing-box (SFA/SFI/SFW):       ${CYAN}${scheme}://${host}:${SUB_PORT}/singbox/${SUB_TOKEN}${NC}"
    echo -e "  Base64 (v2rayN/小火箭):       ${CYAN}${scheme}://${host}:${SUB_PORT}/base64/${SUB_TOKEN}${NC}"
    if [[ "$scheme" == "http" ]]; then
        echo ""
        log_warn "当前为免域名模式，订阅使用 HTTP。如需真 HTTPS 通用订阅（Loon/iOS 强烈推荐）："
        log_warn "  → 去主菜单选 [4. AnyTLS 证书管理] 绑定域名申请免费 ACME 证书，订阅会自动升级为受信任 HTTPS！"
    else
        echo ""
        log_info "当前已启用受信任 Let's Encrypt HTTPS 加密订阅，Clash / Loon / iOS 可直接导入。"
    fi
}

# ==============================================================================
# 节点展示与一键安装
# ==============================================================================

show_nodes() {
    load_settings
    if [[ ! -f "$NODES_FILE" ]]; then
        log_warn "尚未安装或未生成节点配置，请先执行安装。"
        return 0
    fi

    log_title "当前生效协议与端口（纯 TCP 优化线路版）"
    echo -e "服务器地址: ${CYAN}${SERVER_IP}${NC} | AnyTLS 证书: ${CYAN}${CERT_MODE}${NC} ($([[ "$CERT_MODE" == "acme" ]] && echo "$ACME_DOMAIN" || echo "自签:${CERT_DOMAIN}"))"
    [[ "$ENABLE_VLESS" == "1" ]]  && echo -e "  - VLESS-Reality-Vision : TCP ${GREEN}${PORT_VLESS}${NC} (SNI: ${REALITY_SNI}, TFO: on)"
    [[ "$ENABLE_ANYTLS" == "1" ]] && echo -e "  - AnyTLS               : TCP ${GREEN}${PORT_ANYTLS}${NC} (连接池保活: 1, TFO: on)"

    log_title "单节点分享链接（可直接复制到 v2rayN / Shadowrocket / Nekobox）"
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        echo -e "${YELLOW}${line}${NC}\n"
    done < "$NODES_FILE"

    log_title "本地离线配置文件路径（零第三方转换）"
    echo -e "  明文分享链接 : ${CYAN}${NODES_FILE}${NC}"
    echo -e "  Base64 订阅  : ${CYAN}${SUB_FILE}${NC}"
    echo -e "  Clash/Mihomo : ${CYAN}${CLASH_FILE}${NC}"
    echo -e "  Loon 原生配置: ${CYAN}${LOON_FILE}${NC}"
    echo -e "  Sing-box JSON: ${CYAN}${CLIENT_SB_FILE}${NC}"

    [[ "$SUB_ENABLE" == "1" ]] && show_sub_urls

    if command -v qrencode >/dev/null 2>&1; then
        read -rp "是否在终端打印各节点二维码？[y/N]: " ans
        if [[ "${ans,,}" == "y" ]]; then
            local idx=1
            while IFS= read -r line; do
                [[ -z "$line" ]] && continue
                echo -e "\n${CYAN}--- 节点 #${idx} ---${NC}"
                qrencode -t ANSIUTF8 "$line" || true
                idx=$((idx + 1))
            done < "$NODES_FILE"
        fi
    fi
}

install_shortcut() {
    local script_path
    script_path="$(readlink -f "$0" 2>/dev/null || echo "$0")"
    if [[ -f "$script_path" && "$script_path" != "$SELF_BIN" ]]; then
        install -m 755 "$script_path" "$SELF_BIN"
        log_info "已安装本地快捷命令: yx（随时输入 yx 打开菜单，无需联网）"
    fi
}

quick_install() {
    require_root
    install_dependencies
    detect_os
    detect_arch

    log_title "MySB-Lite 二合一优化线路版一键安装（VLESS-Reality + AnyTLS）"

    detect_public_ip
    local default_ip="${IPV4:-$IPV6}"
    if [[ -n "$IPV4" && -n "$IPV6" ]]; then
        log_info "检测到双栈公网 IP: IPv4=${IPV4} | IPv6=${IPV6}"
    elif [[ -n "$IPV4" ]]; then
        log_info "检测到公网 IPv4: ${IPV4}"
    elif [[ -n "$IPV6" ]]; then
        log_info "检测到纯公网 IPv6: ${IPV6}"
    else
        log_warn "未能自动探测公网 IP，请手动输入"
    fi

    rm -f "$SETTINGS_FILE"
    init_default_settings

    read -rp "1/3 节点名称前缀 [默认 OptLine]: " in_prefix
    read -rp "2/3 对外连接 IP/域名 [默认 ${default_ip}]: " in_ip
    read -rp "3/3 AnyTLS 证书模式: 1=免域名自签(默认,回车即选)  2=ACME真实域名证书 [1/2]: " in_cert

    NODE_PREFIX="${in_prefix:-OptLine}"
    SERVER_IP="${in_ip:-$default_ip}"
    if [[ -z "$SERVER_IP" ]]; then
        log_err "服务器 IP 不能为空"
        return 1
    fi
    [[ -z "$IPV4" && -n "$IPV6" ]] && IP_PREFERENCE="prefer_ipv6"

    install_sing_box
    ensure_reality_keypair

    if [[ "$in_cert" == "2" ]]; then
        read -rp "请输入已解析到本机的域名: " in_domain
        read -rp "请输入通知邮箱（可留空回车）: " in_mail
        issue_acme_cert "$in_domain" "$in_mail"
    else
        generate_self_signed_cert "$CERT_DOMAIN"
    fi

    generate_all_configs
    setup_sb_service
    open_firewall_ports
    optimize_tcp_kernel
    check_and_reload_sb
    install_shortcut

    log_info "二合一优化线路版部署完成！"
    show_nodes
}

# ==============================================================================
# 子菜单
# ==============================================================================

menu_modify_config() {
    load_settings
    log_title "修改双协议与参数"
    echo "1. 修改端口 (VLESS=${PORT_VLESS} / AnyTLS=${PORT_ANYTLS})"
    echo "2. 重新生成全部 UUID / AnyTLS 密码 / Reality 密钥"
    echo "3. 修改 Reality 伪装域名 (当前: ${REALITY_SNI})"
    echo "4. 单独开关协议 (VLESS=${ENABLE_VLESS} / AnyTLS=${ENABLE_ANYTLS})"
    echo "5. 修改节点名称前缀 / 对外 IP (当前: ${NODE_PREFIX} / ${SERVER_IP})"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1)
            read -rp "VLESS-Reality TCP 端口 [${PORT_VLESS}]: " v; [[ -n "$v" ]] && PORT_VLESS="$v"
            read -rp "AnyTLS TCP 端口 [${PORT_ANYTLS}]: " v; [[ -n "$v" ]] && PORT_ANYTLS="$v"
            if [[ "$PORT_VLESS" == "$PORT_ANYTLS" && "$ENABLE_VLESS" == "1" && "$ENABLE_ANYTLS" == "1" ]]; then
                log_err "两个协议端口不能相同"
                return 1
            fi
            generate_all_configs && open_firewall_ports && check_and_reload_sb
            ;;
        2)
            UUID="$(gen_uuid)"
            ANYTLS_PASS="$(random_str 24)"
            REALITY_PRIV=""
            REALITY_PUB=""
            REALITY_SID="$(random_hex 4)"
            ensure_reality_keypair
            generate_all_configs && check_and_reload_sb
            log_info "所有凭据已轮换更新"
            ;;
        3)
            echo "常用参考: www.apple.com / www.microsoft.com / www.amazon.com / www.yahoo.com"
            read -rp "输入新的 Reality 伪装域名 [${REALITY_SNI}]: " v
            [[ -n "$v" ]] && REALITY_SNI="$v"
            generate_all_configs && check_and_reload_sb
            ;;
        4)
            read -rp "启用 VLESS-Reality (1/0) [${ENABLE_VLESS}]: " v; [[ "$v" =~ ^[01]$ ]] && ENABLE_VLESS="$v"
            read -rp "启用 AnyTLS        (1/0) [${ENABLE_ANYTLS}]: " v; [[ "$v" =~ ^[01]$ ]] && ENABLE_ANYTLS="$v"
            generate_all_configs && open_firewall_ports && check_and_reload_sb
            ;;
        5)
            read -rp "节点名称前缀 [${NODE_PREFIX}]: " v; [[ -n "$v" ]] && NODE_PREFIX="$v"
            read -rp "对外连接 IP/域名 [${SERVER_IP}]: " v; [[ -n "$v" ]] && SERVER_IP="$v"
            generate_all_configs
            log_info "已更新客户端输出文件"
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_cert() {
    load_settings
    log_title "AnyTLS 证书管理（当前: ${CERT_MODE}）"
    echo "1. 切换为免域名自签证书（当前 SNI: ${CERT_DOMAIN}）"
    echo "2. 申请并切换为 ACME 真实域名证书（Let's Encrypt）"
    echo "3. 手动强制续签当前 ACME 证书"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1)
            read -rp "输入自签证书伪装域名 [默认 www.bing.com]: " d
            generate_self_signed_cert "${d:-www.bing.com}"
            generate_all_configs && check_and_reload_sb
            [[ "$SUB_ENABLE" == "1" ]] && enable_sub_service
            ;;
        2)
            read -rp "输入已解析到本机 IP 的域名: " d
            read -rp "输入通知邮箱（可回车跳过）: " m
            issue_acme_cert "$d" "$m"
            generate_all_configs && check_and_reload_sb
            [[ "$SUB_ENABLE" == "1" ]] && enable_sub_service
            ;;
        3)
            if [[ -x "$HOME/.acme.sh/acme.sh" && -n "$ACME_DOMAIN" ]]; then
                "$HOME/.acme.sh/acme.sh" --renew -d "$ACME_DOMAIN" --ecc --force
                service_restart "$SERVICE_SB"
                [[ "$SUB_ENABLE" == "1" ]] && service_restart "$SERVICE_SUB"
            else
                log_warn "当前未配置 ACME 域名证书"
            fi
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_routing() {
    load_settings
    log_title "优化线路调优与分流设置"
    echo "当前状态: 出站解析=${IP_PREFERENCE} | WARP=$([[ "$WARP_ENABLE" == "1" ]] && echo "开启(${WARP_MODE})" || echo "关闭")"
    echo "1. 应用优化线路 TCP 内核调优（BBR + fq + TFO + 缓冲区）"
    echo "2. 切换出站 IP 优先级（prefer_ipv4 / prefer_ipv6 / ipv4_only / ipv6_only）"
    echo "3. 配置原生 Cloudflare WARP WireGuard 解锁分流（如 AI/流媒体）"
    echo "4. 修改 WARP 分流域名后缀（当前: ${WARP_DOMAINS}）"
    echo "5. 关闭 WARP 分流"
    echo "6. 设置服务端阻断域名后缀（当前: ${BLOCK_DOMAINS:-无}）"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1) optimize_tcp_kernel ;;
        2)
            echo "可选: 1=prefer_ipv4  2=prefer_ipv6  3=ipv4_only  4=ipv6_only"
            read -rp "请选择 [1-4]: " p
            case "$p" in
                1) IP_PREFERENCE="prefer_ipv4" ;;
                2) IP_PREFERENCE="prefer_ipv6" ;;
                3) IP_PREFERENCE="ipv4_only" ;;
                4) IP_PREFERENCE="ipv6_only" ;;
                *) log_warn "无效选择"; return 0 ;;
            esac
            generate_all_configs && check_and_reload_sb
            ;;
        3)
            echo "请填入你自己通过 Cloudflare WARP / wgcf 获取的 WireGuard 参数："
            read -rp "WARP PrivateKey (Base64): " w_pk
            read -rp "WARP IPv4 内网地址 [默认 172.16.0.2/32]: " w_v4
            read -rp "WARP IPv6 内网地址（可留空）: " w_v6
            read -rp "WARP Reserved 3字节（默认 0,0,0）: " w_res
            read -rp "分流模式: 1=仅指定域名走WARP(默认)  2=全局走WARP [1/2]: " w_m
            if [[ -z "$w_pk" ]]; then
                log_err "PrivateKey 不能为空"
                return 1
            fi
            WARP_ENABLE="1"
            WARP_PRIVKEY="$w_pk"
            WARP_IPV4="${w_v4:-172.16.0.2/32}"
            WARP_IPV6="$w_v6"
            WARP_RESERVED="${w_res:-0,0,0}"
            WARP_MODE=$([[ "$w_m" == "2" ]] && echo "global" || echo "domains")
            generate_all_configs && check_and_reload_sb
            log_info "WARP 原生分流已启用"
            ;;
        4)
            read -rp "输入逗号分隔的域名后缀: " doms
            [[ -n "$doms" ]] && WARP_DOMAINS="$doms"
            generate_all_configs && check_and_reload_sb
            ;;
        5)
            WARP_ENABLE="0"
            generate_all_configs && check_and_reload_sb
            log_info "已关闭 WARP 分流"
            ;;
        6)
            read -rp "输入要阻断的域名后缀（逗号分隔，输入 clear 清空）: " bdoms
            [[ "$bdoms" == "clear" ]] && BLOCK_DOMAINS="" || BLOCK_DOMAINS="$bdoms"
            generate_all_configs && check_and_reload_sb
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_sub() {
    load_settings
    log_title "本地通用订阅服务（自动 HTTPS + Clash/Loon/Sing-box 自适应）"
    local mode_tip="HTTP"
    [[ "$CERT_MODE" == "acme" && -n "$ACME_DOMAIN" && -f "${CERT_DIR}/cert.pem" ]] && mode_tip="HTTPS (${ACME_DOMAIN})"
    echo -e "当前状态: $([[ "$SUB_ENABLE" == "1" ]] && echo -e "${GREEN}已开启 (端口 ${SUB_PORT}, ${mode_tip})${NC}" || echo -e "${YELLOW}已关闭${NC}")"
    echo "1. 开启 / 重启本地通用订阅服务"
    echo "2. 查看订阅地址"
    echo "3. 轮换安全 Token 与端口"
    echo "4. 关闭本地通用订阅服务"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1) enable_sub_service ;;
        2) show_sub_urls ;;
        3)
            read -rp "新订阅端口 [回车随机]: " np
            SUB_PORT="${np:-$(random_port)}"
            SUB_TOKEN="$(random_str 24)"
            save_settings
            [[ "$SUB_ENABLE" == "1" ]] && enable_sub_service || log_info "已更新 Token 与端口"
            ;;
        4) disable_sub_service ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_service() {
    log_title "服务运行管理"
    echo "1. 启动 sing-box"
    echo "2. 停止 sing-box"
    echo "3. 重启 sing-box"
    echo "4. 校验配置文件语法 (sing-box check)"
    echo "5. 查看实时日志（按 Ctrl+C 退出）"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1) service_start "$SERVICE_SB" && log_info "已启动" ;;
        2) service_stop "$SERVICE_SB" && log_info "已停止" ;;
        3) check_and_reload_sb && log_info "已重启" ;;
        4) "$SB_BIN" check -c "$CONFIG_FILE" && log_info "配置语法正常" ;;
        5)
            detect_os
            if [[ "$INIT_SYS" == "systemd" ]]; then
                journalctl -u "$SERVICE_SB" -f -n 50 --no-pager
            else
                log_info "OpenRC 环境请查看 /var/log/messages 或手动前台调试: ${SB_BIN} run -c ${CONFIG_FILE}"
            fi
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

uninstall_all() {
    require_root
    read -rp "确认彻底卸载 MySB-Lite 及全部配置（若五协议版也在运行，会保留共享的 sing-box 二进制）？[y/N]: " ans
    [[ "${ans,,}" != "y" ]] && { log_info "已取消卸载"; return 0; }

    detect_os
    for svc in "$SERVICE_SB" "$SERVICE_SUB"; do
        service_stop "$svc"
        if [[ "$INIT_SYS" == "systemd" ]]; then
            systemctl disable "$svc" >/dev/null 2>&1 || true
            rm -f "/etc/systemd/system/${svc}.service"
        elif [[ "$INIT_SYS" == "openrc" ]]; then
            rc-update del "$svc" default >/dev/null 2>&1 || true
            rm -f "/etc/init.d/${svc}"
        fi
    done
    [[ "$INIT_SYS" == "systemd" ]] && systemctl daemon-reload

    rm -rf "$WORK_DIR"
    rm -f "$SELF_BIN" /etc/sysctl.d/99-mysb-lite-tcp.conf
    if [[ ! -d /etc/my-sb ]]; then
        rm -f "$SB_BIN"
    fi
    log_info "MySB-Lite 卸载完成。"
}

# ==============================================================================
# 主交互菜单
# ==============================================================================

main_menu() {
    require_root
    detect_os
    while true; do
        local sb_ver="未安装"
        [[ -x "$SB_BIN" ]] && sb_ver="$("$SB_BIN" version 2>/dev/null | awk 'NR==1{print $3}')"
        echo -e "\n${CYAN}${BOLD}=========================================================${NC}"
        echo -e "${CYAN}${BOLD}  MySB-Lite 二合一优化线路版 (VLESS-Reality + AnyTLS) v${VERSION}${NC}"
        echo -e "${CYAN}${BOLD}=========================================================${NC}"
        echo -e "内核版本: ${YELLOW}${sb_ver}${NC} | Sing-box: $(service_status_text "$SERVICE_SB") | 本地订阅: $(service_status_text "$SERVICE_SUB")"
        echo "---------------------------------------------------------"
        echo " 1. 一键安装 / 重装二合一（VLESS-Reality + AnyTLS）"
        echo " 2. 查看节点链接、离线配置路径与二维码"
        echo " 3. 修改配置（端口 / 凭据轮换 / Reality 伪装域名 / 协议开关）"
        echo " 4. AnyTLS 证书管理（免域名自签 ↔ ACME 真实域名证书）"
        echo " 5. 优化线路调优与分流（TCP BBR+TFO / 原生 WARP / IPv4-v6）"
        echo " 6. 本地通用订阅服务（单链接自适应 Clash/Loon/Sing-box + 自动 HTTPS）"
        echo " 7. 服务管理（启停 / 重启 / 校验配置 / 实时日志）"
        echo " 8. 更新 sing-box 内核至官方最新版（带 SHA-256 校验）"
        echo " 9. 彻底卸载清理"
        echo " 0. 退出"
        echo "---------------------------------------------------------"
        read -rp "请输入选项 [0-9]: " choice
        case "$choice" in
            1) quick_install ;;
            2) show_nodes ;;
            3) menu_modify_config ;;
            4) menu_cert ;;
            5) menu_routing ;;
            6) menu_sub ;;
            7) menu_service ;;
            8)
                install_sing_box
                [[ -f "$CONFIG_FILE" ]] && check_and_reload_sb
                ;;
            9) uninstall_all; exit 0 ;;
            0) exit 0 ;;
            *) log_warn "无效选项，请输入 0-9" ;;
        esac
    done
}

case "${1:-}" in
    --install) quick_install ;;
    --nodes)   require_root; show_nodes ;;
    *)         main_menu ;;
esac
