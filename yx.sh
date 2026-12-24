#!/usr/bin/env bash
# ==============================================================================
# Yx v2.1.0 - 自建安全版 Sing-box 全能一键部署与管理脚本
# ------------------------------------------------------------------------------
# 设计原则：
#   1. 100% 明文可读、单文件自包含、零混淆、零遥测、零第三方订阅转换。
#   2. 二进制仅从官方 GitHub Release 下载，核验 SHA-256，支持 API 限流兜底与指定版本。
#   3. 适配 sing-box 1.12 ~ 1.14+ 最新配置规范（无弃用字段）。
#   4. 开箱即享进阶调优（条件具备自动启用，受限容器/NAT 机优雅降级）：
#      - BBR + fq + 64MB UDP/TCP 缓冲 + TFO + MTU 1500 自动修正
#      - 自动识别节点地区工整命名（如 HK01-Yx / HK02-Yx）与主菜单一键刷新订阅
#      - 五协议 + Hysteria2 Salamander 混淆 + Brutal 带宽(30/200M) + UDP 多端口跳跃
#      - 双栈自动生成 -v6 副本 / 中转节点副本(-kr) / 干净出口绑定(inet4_bind_address)
#      - Argo 443+80 双节点 + 重启自动刷新域名 + VMess-WS CDN 优选
#      - ACME HTTP-01 / Cloudflare DNS-01 / DuckDNS DNS-01 证书管理
#      - 真双栈非阻塞 HTTPS 万能订阅（Clash/Loon/Sing-box TUN+CN分流/Base64）
# ==============================================================================

set -uo pipefail

VERSION="2.1.0"
REPO_RAW_URL="https://raw.githubusercontent.com/y405850779/my-sing-box/main/yx.sh"

WORK_DIR="${MYSB_WORK_DIR:-/etc/my-sb}"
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
ARGO_ENV_FILE="${WORK_DIR}/argo.env"
ARGO_RUN_SH="${WORK_DIR}/argo-run.sh"
NET_APPLY_SH="${WORK_DIR}/net-apply.sh"

SB_BIN="${MYSB_SB_BIN:-/usr/local/bin/sing-box}"
CF_BIN="${MYSB_CF_BIN:-/usr/local/bin/cloudflared}"
SELF_BIN="/usr/local/bin/yx"

SERVICE_SB="mysb-sing-box"
SERVICE_ARGO="mysb-argo"
SERVICE_SUB="mysb-sub"
SERVICE_NET="mysb-net"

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
# 基础工具与环境检测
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
        x86_64|amd64)   SB_ARCH="amd64"; CF_ARCH="amd64" ;;
        aarch64|arm64)  SB_ARCH="arm64"; CF_ARCH="arm64" ;;
        armv7l|armv7)   SB_ARCH="armv7"; CF_ARCH="arm" ;;
        i386|i686)      SB_ARCH="386";   CF_ARCH="386" ;;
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

is_valid_port_range() {
    local r="${1:-}"
    if [[ "$r" =~ ^([0-9]+):([0-9]+)$ ]]; then
        local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}"
        (( a >= 1000 && b <= 65535 && a < b ))
        return $?
    fi
    return 1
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
    ok = True
    for stype in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
        s = socket.socket(socket.AF_INET, stype)
        try:
            s.bind(("0.0.0.0", p))
        except OSError:
            ok = False
        finally:
            s.close()
    if ok:
        print(p)
        sys.exit(0)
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

can_use_iptables_nat() {
    command -v iptables >/dev/null 2>&1 && iptables -t nat -L PREROUTING -n >/dev/null 2>&1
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
    ENABLE_VMESS="${ENABLE_VMESS:-1}"
    ENABLE_HY2="${ENABLE_HY2:-1}"
    ENABLE_HY2_OBFS="${ENABLE_HY2_OBFS:-1}"
    ENABLE_TUIC="${ENABLE_TUIC:-1}"
    ENABLE_ANYTLS="${ENABLE_ANYTLS:-1}"

    local used=""
    [[ -z "${PORT_VLESS:-}" ]]    && PORT_VLESS="$(random_port "$used")";    used="${used},${PORT_VLESS}"
    [[ -z "${PORT_VMESS:-}" ]]    && PORT_VMESS="$(random_port "$used")";    used="${used},${PORT_VMESS}"
    [[ -z "${PORT_HY2:-}" ]]      && PORT_HY2="$(random_port "$used")";      used="${used},${PORT_HY2}"
    [[ -z "${PORT_HY2_OBFS:-}" ]] && PORT_HY2_OBFS="$(random_port "$used")"; used="${used},${PORT_HY2_OBFS}"
    [[ -z "${PORT_TUIC:-}" ]]     && PORT_TUIC="$(random_port "$used")";     used="${used},${PORT_TUIC}"
    [[ -z "${PORT_ANYTLS:-}" ]]   && PORT_ANYTLS="$(random_port "$used")";   used="${used},${PORT_ANYTLS}"

    HY2_UP_MBPS="${HY2_UP_MBPS:-30}"
    HY2_DOWN_MBPS="${HY2_DOWN_MBPS:-200}"
    HY2_OBFS_PASS="${HY2_OBFS_PASS:-$(random_hex 12)}"

    ENABLE_PORT_HOP="${ENABLE_PORT_HOP:-1}"
    HY2_HOP_RANGE="${HY2_HOP_RANGE:-49000:50999}"
    HY2_OBFS_HOP_RANGE="${HY2_OBFS_HOP_RANGE:-22000:23999}"
    TUIC_HOP_RANGE="${TUIC_HOP_RANGE:-30000:31999}"

    UUID="${UUID:-$(gen_uuid)}"
    HY2_PASS="${HY2_PASS:-$(random_str 20)}"
    TUIC_PASS="${TUIC_PASS:-$(random_str 20)}"
    ANYTLS_PASS="${ANYTLS_PASS:-$(random_str 20)}"
    WS_PATH="${WS_PATH:-/$(random_str 10)}"

    REALITY_SNI="${REALITY_SNI:-www.apple.com}"
    REALITY_PRIV="${REALITY_PRIV:-}"
    REALITY_PUB="${REALITY_PUB:-}"
    REALITY_SID="${REALITY_SID:-$(random_hex 4)}"

    CERT_MODE="${CERT_MODE:-self}"       # self | acme
    CERT_DOMAIN="${CERT_DOMAIN:-www.bing.com}"
    ACME_DOMAIN="${ACME_DOMAIN:-}"
    ACME_METHOD="${ACME_METHOD:-standalone}" # standalone | dns_cf | dns_duckdns

    ARGO_MODE="${ARGO_MODE:-off}"        # off | temp | fixed
    ARGO_TOKEN="${ARGO_TOKEN:-}"
    ARGO_DOMAIN="${ARGO_DOMAIN:-}"
    ARGO_CF_IPS="${ARGO_CF_IPS:-}"
    ARGO_PLAIN_80="${ARGO_PLAIN_80:-1}"
    VMESS_CDN_IPS="${VMESS_CDN_IPS:-}"
    VMESS_CDN_HOST="${VMESS_CDN_HOST:-}"

    RELAY_IP="${RELAY_IP:-}"
    RELAY_SUFFIX="${RELAY_SUFFIX:--kr}"

    EGRESS_BIND_IP="${EGRESS_BIND_IP:-}"
    EGRESS_IPV4_ONLY="${EGRESS_IPV4_ONLY:-1}"
    EGRESS_DROP_IN="${EGRESS_DROP_IN:-1}"

    WARP_ENABLE="${WARP_ENABLE:-0}"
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
    [[ -z "${SUB_PORT:-}" ]] && SUB_PORT="$(random_port "$used")"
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
ENABLE_VMESS=$(printf '%q' "$ENABLE_VMESS")
ENABLE_HY2=$(printf '%q' "$ENABLE_HY2")
ENABLE_HY2_OBFS=$(printf '%q' "$ENABLE_HY2_OBFS")
ENABLE_TUIC=$(printf '%q' "$ENABLE_TUIC")
ENABLE_ANYTLS=$(printf '%q' "$ENABLE_ANYTLS")

PORT_VLESS=$(printf '%q' "$PORT_VLESS")
PORT_VMESS=$(printf '%q' "$PORT_VMESS")
PORT_HY2=$(printf '%q' "$PORT_HY2")
PORT_HY2_OBFS=$(printf '%q' "$PORT_HY2_OBFS")
PORT_TUIC=$(printf '%q' "$PORT_TUIC")
PORT_ANYTLS=$(printf '%q' "$PORT_ANYTLS")

HY2_UP_MBPS=$(printf '%q' "$HY2_UP_MBPS")
HY2_DOWN_MBPS=$(printf '%q' "$HY2_DOWN_MBPS")
HY2_OBFS_PASS=$(printf '%q' "$HY2_OBFS_PASS")

ENABLE_PORT_HOP=$(printf '%q' "$ENABLE_PORT_HOP")
HY2_HOP_RANGE=$(printf '%q' "$HY2_HOP_RANGE")
HY2_OBFS_HOP_RANGE=$(printf '%q' "$HY2_OBFS_HOP_RANGE")
TUIC_HOP_RANGE=$(printf '%q' "$TUIC_HOP_RANGE")

UUID=$(printf '%q' "$UUID")
HY2_PASS=$(printf '%q' "$HY2_PASS")
TUIC_PASS=$(printf '%q' "$TUIC_PASS")
ANYTLS_PASS=$(printf '%q' "$ANYTLS_PASS")
WS_PATH=$(printf '%q' "$WS_PATH")

REALITY_SNI=$(printf '%q' "$REALITY_SNI")
REALITY_PRIV=$(printf '%q' "$REALITY_PRIV")
REALITY_PUB=$(printf '%q' "$REALITY_PUB")
REALITY_SID=$(printf '%q' "$REALITY_SID")

CERT_MODE=$(printf '%q' "$CERT_MODE")
CERT_DOMAIN=$(printf '%q' "$CERT_DOMAIN")
ACME_DOMAIN=$(printf '%q' "$ACME_DOMAIN")
ACME_METHOD=$(printf '%q' "$ACME_METHOD")

ARGO_MODE=$(printf '%q' "$ARGO_MODE")
ARGO_TOKEN=$(printf '%q' "$ARGO_TOKEN")
ARGO_DOMAIN=$(printf '%q' "$ARGO_DOMAIN")
ARGO_CF_IPS=$(printf '%q' "$ARGO_CF_IPS")
ARGO_PLAIN_80=$(printf '%q' "$ARGO_PLAIN_80")
VMESS_CDN_IPS=$(printf '%q' "$VMESS_CDN_IPS")
VMESS_CDN_HOST=$(printf '%q' "$VMESS_CDN_HOST")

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
# 官方二进制下载（带 SHA-256 校验 + GitHub API 403 限流兜底 + 指定版本）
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
    return 0
}

resolve_github_latest_tag_fallback() {
    local repo="$1"
    local final_url
    final_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 15 "https://github.com/${repo}/releases/latest" 2>/dev/null || true)"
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
            tag="$(resolve_github_latest_tag_fallback "SagerNet/sing-box")" || {
                log_err "无法解析 SagerNet/sing-box 最新版本"
                return 1
            }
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
        rm -rf "$tmpdir"
        log_err "下载 sing-box 失败: ${dl_url}"
        return 1
    fi
    if ! verify_sha256 "${tmpdir}/${asset_name}" "$sha256_expected"; then
        rm -rf "$tmpdir"
        return 1
    fi

    if ! tar -xzf "${tmpdir}/${asset_name}" -C "$tmpdir"; then
        rm -rf "$tmpdir"
        log_err "解压 sing-box 压缩包失败"
        return 1
    fi

    local extracted_bin
    extracted_bin="$(find "$tmpdir" -type f -name sing-box | head -n 1)"
    if [[ -z "$extracted_bin" ]]; then
        rm -rf "$tmpdir"
        log_err "解压后未找到 sing-box 可执行文件"
        return 1
    fi

    install -m 755 "$extracted_bin" "$SB_BIN"
    rm -rf "$tmpdir"
    log_info "sing-box 安装完成: $("$SB_BIN" version | head -n 1)"
}

install_cloudflared() {
    detect_arch || return 1
    log_info "正在从 GitHub 官方 (cloudflare/cloudflared) 下载最新版..."
    local api_json="" tag="" dl_url="" sha256_expected=""
    api_json="$(curl -fsSL --max-time 20 "https://api.github.com/repos/cloudflare/cloudflared/releases/latest" 2>/dev/null || true)"

    if [[ -n "$api_json" ]] && echo "$api_json" | grep -q '"tag_name"'; then
        local meta
        meta="$(python3 - "$CF_ARCH" <<'PY' <<<"$api_json"
import json, sys
arch = sys.argv[1]
data = json.load(sys.stdin)
name = f"cloudflared-linux-{arch}"
assets = {a["name"]: a for a in data.get("assets", [])}
chosen = assets.get(name)
if not chosen:
    sys.exit(1)
digest = chosen.get("digest", "")
digest = digest.split(":", 1)[1] if digest.startswith("sha256:") else ""
print(data["tag_name"])
print(chosen["browser_download_url"])
print(digest)
PY
)" || meta=""
        if [[ -n "$meta" ]]; then
            tag="$(echo "$meta" | sed -n '1p')"
            dl_url="$(echo "$meta" | sed -n '2p')"
            sha256_expected="$(echo "$meta" | sed -n '3p')"
        fi
    fi

    if [[ -z "$dl_url" ]]; then
        log_warn "GitHub API 受限，切换为 cloudflared 官方最新直链..."
        tag="$(resolve_github_latest_tag_fallback "cloudflare/cloudflared" || echo "latest")"
        dl_url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}"
    fi

    local tmpdir
    tmpdir="$(mktemp -d)"
    if ! curl -fL --progress-bar --max-time 180 -o "${tmpdir}/cloudflared" "$dl_url"; then
        rm -rf "$tmpdir"
        log_err "下载 cloudflared 失败"
        return 1
    fi
    if ! verify_sha256 "${tmpdir}/cloudflared" "$sha256_expected"; then
        rm -rf "$tmpdir"
        return 1
    fi
    install -m 755 "${tmpdir}/cloudflared" "$CF_BIN"
    rm -rf "$tmpdir"
    log_info "cloudflared ${tag} 安装完成"
}

# ==============================================================================
# 证书管理（自签 ECDSA / acme.sh HTTP-01 + Cloudflare/DuckDNS DNS-01）
# ==============================================================================

generate_self_signed_cert() {
    local domain="${1:-www.bing.com}"
    mkdir -p "$CERT_DIR"
    chmod 700 "$CERT_DIR"
    log_info "正在本地生成自签 ECDSA P-256 证书（CN=${domain}，有效期 10 年）..."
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
    if [[ -x "$HOME/.acme.sh/acme.sh" ]]; then
        return 0
    fi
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
    local method="${3:-standalone}" # standalone | dns_cf | dns_duckdns
    if [[ -z "$domain" ]]; then
        log_err "域名不能为空"
        return 1
    fi

    ensure_acme_sh "$email" || { log_err "安装 acme.sh 失败"; return 1; }
    "$HOME/.acme.sh/acme.sh" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true

    if [[ "$method" == "standalone" ]]; then
        if ! is_tcp_port_free 80; then
            log_err "检测到 TCP 80 端口已被占用！无法使用 HTTP-01 standalone 模式。"
            log_warn "建议改用菜单中的 [DNS-01 验证（Cloudflare / DuckDNS API）]，不占用 80 端口，也适用于 NAT 机。"
            return 1
        fi
        log_info "使用 HTTP-01 (--standalone) 为 ${domain} 申请 Let's Encrypt 证书..."
        if ! "$HOME/.acme.sh/acme.sh" --issue -d "$domain" --standalone --keylength ec-256 --force; then
            log_err "HTTP-01 证书申请失败（请确认域名已解析到本机、80 端口未被防火墙/NAT 阻断）"
            return 1
        fi
    elif [[ "$method" == "dns_cf" ]]; then
        read -rsp "请输入 Cloudflare API Token (需要该域名 Zone:DNS:Edit 权限): " cf_tok; echo ""
        if [[ -z "$cf_tok" ]]; then
            log_err "Cloudflare API Token 不能为空"
            return 1
        fi
        log_info "使用 Cloudflare DNS-01 为 ${domain} 申请 Let's Encrypt 证书（无需 80 端口）..."
        if ! CF_Token="$cf_tok" "$HOME/.acme.sh/acme.sh" --issue --dns dns_cf -d "$domain" --keylength ec-256 --force; then
            log_err "Cloudflare DNS-01 证书申请失败"
            return 1
        fi
    elif [[ "$method" == "dns_duckdns" ]]; then
        read -rsp "请输入 DuckDNS Token: " duck_tok; echo ""
        if [[ -z "$duck_tok" ]]; then
            log_err "DuckDNS Token 不能为空"
            return 1
        fi
        log_info "使用 DuckDNS DNS-01 为 ${domain} 申请 Let's Encrypt 证书（无需 80 端口）..."
        if ! DuckDNS_Token="$duck_tok" "$HOME/.acme.sh/acme.sh" --issue --dns dns_duckdns -d "$domain" --keylength ec-256 --force; then
            log_err "DuckDNS DNS-01 证书申请失败"
            return 1
        fi
    else
        log_err "不支持的证书验权方式: $method"
        return 1
    fi

    mkdir -p "$CERT_DIR"
    chmod 700 "$CERT_DIR"
    local reload_cmd="for s in ${SERVICE_SB} ${SERVICE_SUB}; do systemctl is-active --quiet \$s 2>/dev/null && systemctl restart \$s; rc-service \$s status >/dev/null 2>&1 && rc-service \$s restart; done; true"
    if ! "$HOME/.acme.sh/acme.sh" --install-cert -d "$domain" --ecc \
        --fullchain-file "${CERT_DIR}/cert.pem" \
        --key-file "${CERT_DIR}/private.key" \
        --reloadcmd "$reload_cmd"; then
        log_err "安装 ACME 证书文件失败"
        return 1
    fi

    chmod 600 "${CERT_DIR}/private.key"
    chmod 644 "${CERT_DIR}/cert.pem"
    CERT_MODE="acme"
    ACME_DOMAIN="$domain"
    ACME_METHOD="$method"
    log_info "ACME 真实证书签发并安装成功（已配置自动续签，模式: ${method}）"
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
# 核心配置与全平台客户端生成（纯 Python，零注入）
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

def hop_to_dash(rng):
    return rng.replace(":", "-") if rng and ":" in rng else ""

node_region   = (cfg.get("NODE_REGION") or "").strip().upper().replace(",", "-").replace("=", "-")
if not node_region:
    legacy_prefix = (cfg.get("NODE_PREFIX") or "").strip().replace(",", "-").replace("=", "-")
    node_region = legacy_prefix if (legacy_prefix and legacy_prefix != "MySB") else "NODE"
node_suffix   = (cfg.get("NODE_SUFFIX") or "Yx").strip().replace(",", "-").replace("=", "-")
server_ip     = cfg.get("SERVER_IP") or "127.0.0.1"
server_ipv6   = cfg.get("SERVER_IPV6") or ""
en_v6_nodes   = as_bool("ENABLE_V6_NODES")
ip_pref       = cfg.get("IP_PREFERENCE") or "prefer_ipv4"

en_vless      = as_bool("ENABLE_VLESS", "1")
en_vmess      = as_bool("ENABLE_VMESS", "1")
en_hy2        = as_bool("ENABLE_HY2", "1")
en_hy2_obfs   = as_bool("ENABLE_HY2_OBFS", "1")
en_tuic       = as_bool("ENABLE_TUIC", "1")
en_anytls     = as_bool("ENABLE_ANYTLS", "1")

p_vless       = as_int("PORT_VLESS", 443)
p_vmess       = as_int("PORT_VMESS", 8080)
p_hy2         = as_int("PORT_HY2", 8443)
p_hy2_obfs    = as_int("PORT_HY2_OBFS", 24443)
p_tuic        = as_int("PORT_TUIC", 8444)
p_anytls      = as_int("PORT_ANYTLS", 8445)

hy2_up        = as_int("HY2_UP_MBPS", 30)
hy2_down      = as_int("HY2_DOWN_MBPS", 200)
hy2_obfs_pass = cfg.get("HY2_OBFS_PASS") or "obfssecret"

en_port_hop   = as_bool("ENABLE_PORT_HOP", "0")
hy2_hop       = cfg.get("HY2_HOP_RANGE") or ""
hy2_obfs_hop  = cfg.get("HY2_OBFS_HOP_RANGE") or ""
tuic_hop      = cfg.get("TUIC_HOP_RANGE") or ""

uuid_val      = cfg["UUID"]
hy2_pass      = cfg["HY2_PASS"]
tuic_pass     = cfg["TUIC_PASS"]
anytls_pass   = cfg["ANYTLS_PASS"]
ws_path       = cfg.get("WS_PATH") or "/ws"
if not ws_path.startswith("/"):
    ws_path = "/" + ws_path

reality_sni   = cfg.get("REALITY_SNI") or "www.apple.com"
reality_priv  = cfg.get("REALITY_PRIV") or ""
reality_pub   = cfg.get("REALITY_PUB") or ""
reality_sid   = cfg.get("REALITY_SID") or "1234abcd"

cert_mode     = cfg.get("CERT_MODE") or "self"
cert_domain   = cfg.get("CERT_DOMAIN") or "www.bing.com"
acme_domain   = cfg.get("ACME_DOMAIN") or ""

argo_mode     = cfg.get("ARGO_MODE") or "off"
argo_domain   = cfg.get("ARGO_DOMAIN") or ""
argo_cf_ips   = split_csv(cfg.get("ARGO_CF_IPS", ""))
argo_plain_80 = as_bool("ARGO_PLAIN_80", "1")
vmess_cdn_ips = split_csv(cfg.get("VMESS_CDN_IPS", ""))
vmess_cdn_host = cfg.get("VMESS_CDN_HOST") or ""

relay_ip      = cfg.get("RELAY_IP") or ""
relay_suffix  = cfg.get("RELAY_SUFFIX") or "-kr"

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

# ------------------------------------------------------------------------------
# 1. sing-box 服务端 config.json（严格符合 1.12 ~ 1.14+ 规范）
# ------------------------------------------------------------------------------
inbounds = []

if en_vless:
    inbounds.append({
        "type": "vless",
        "tag": "vless-reality-in",
        "listen": "::",
        "listen_port": p_vless,
        "tcp_fast_open": True,
        "users": [{"name": "default", "uuid": uuid_val, "flow": "xtls-rprx-vision"}],
        "tls": {
            "enabled": True,
            "server_name": reality_sni,
            "reality": {
                "enabled": True,
                "handshake": {"server": reality_sni, "server_port": 443},
                "private_key": reality_priv,
                "short_id": [reality_sid],
            },
        },
    })

if en_vmess:
    vmess_in = {
        "type": "vmess",
        "tag": "vmess-ws-in",
        "listen": "::",
        "listen_port": p_vmess,
        "tcp_fast_open": True,
        "users": [{"name": "default", "uuid": uuid_val, "alterId": 0}],
        "transport": {"type": "ws", "path": ws_path},
    }
    if use_acme and argo_mode == "off" and not vmess_cdn_ips:
        vmess_in["tls"] = {
            "enabled": True,
            "server_name": acme_domain,
            "certificate_path": cert_pem,
            "key_path": key_pem,
        }
    inbounds.append(vmess_in)

if en_hy2:
    inbounds.append({
        "type": "hysteria2",
        "tag": "hy2-in",
        "listen": "::",
        "listen_port": p_hy2,
        "users": [{"name": "default", "password": hy2_pass}],
        "ignore_client_bandwidth": False,
        "tls": {"enabled": True, "alpn": ["h3"], "certificate_path": cert_pem, "key_path": key_pem},
    })

if en_tuic:
    inbounds.append({
        "type": "tuic",
        "tag": "tuic-in",
        "listen": "::",
        "listen_port": p_tuic,
        "users": [{"name": "default", "uuid": uuid_val, "password": tuic_pass}],
        "congestion_control": "bbr",
        "auth_timeout": "3s",
        "zero_rtt_handshake": False,
        "heartbeat": "10s",
        "tls": {"enabled": True, "alpn": ["h3"], "certificate_path": cert_pem, "key_path": key_pem},
    })

if en_anytls:
    inbounds.append({
        "type": "anytls",
        "tag": "anytls-in",
        "listen": "::",
        "listen_port": p_anytls,
        "tcp_fast_open": True,
        "users": [{"name": "default", "password": anytls_pass}],
        "padding_scheme": [
            "stop=8", "0=30-30", "1=100-400",
            "2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000",
            "3=9-9,500-1000", "4=500-1000", "5=500-1000", "6=500-1000", "7=500-1000",
        ],
        "tls": {"enabled": True, "certificate_path": cert_pem, "key_path": key_pem},
    })

if en_hy2 and en_hy2_obfs:
    inbounds.append({
        "type": "hysteria2",
        "tag": "hy2-obfs-in",
        "listen": "::",
        "listen_port": p_hy2_obfs,
        "obfs": {"type": "salamander", "password": hy2_obfs_pass},
        "users": [{"name": "default", "password": hy2_pass}],
        "ignore_client_bandwidth": False,
        "tls": {"enabled": True, "alpn": ["h3"], "certificate_path": cert_pem, "key_path": key_pem},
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
    wg_addrs = [warp_ipv4]
    if warp_ipv6:
        wg_addrs.append(warp_ipv6)
    endpoints.append({
        "type": "wireguard",
        "tag": "warp-ep",
        "mtu": 1280,
        "address": wg_addrs,
        "private_key": warp_privkey,
        "peers": [{
            "address": warp_endpoint,
            "port": warp_port,
            "public_key": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
            "allowed_ips": ["0.0.0.0/0", "::/0"],
            "reserved": warp_reserved,
        }],
    })
    if warp_mode == "global":
        final_outbound = "warp-ep"
    elif warp_domains:
        route_rules.append({"domain_suffix": warp_domains, "action": "route", "outbound": "warp-ep"})

dns_strategy = "ipv4_only" if (egress_bind and egress_v4only) else ip_pref
server_config = {
    "log": {"level": "info", "timestamp": True},
    "dns": {
        "servers": [{"type": "local", "tag": "dns-local"}],
        "final": "dns-local",
        "strategy": dns_strategy,
    },
    "inbounds": inbounds,
    "outbounds": outbounds,
    "route": {
        "rules": route_rules,
        "final": final_outbound,
        "default_domain_resolver": {"server": "dns-local", "strategy": dns_strategy},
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
# 2. 生成全平台客户端节点（主入口 / -v6 双栈副本 / 中转副本 / Argo 443+80）
# ------------------------------------------------------------------------------
links = []
clash_proxies = []
loon_lines = []
sb_outbounds = []
proxy_names = []

def loon_bool(b):
    return "true" if b else "false"

def add_vmess_node(name, host, port, ws_host, use_tls, sni):
    vmess_obj = {
        "v": "2", "ps": name, "add": host, "port": str(port), "id": uuid_val,
        "aid": "0", "scy": "auto", "net": "ws", "type": "none",
        "host": ws_host, "path": ws_path,
        "tls": "tls" if use_tls else "", "sni": sni if use_tls else "",
    }
    raw = json.dumps(vmess_obj, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    links.append("vmess://" + base64.b64encode(raw).decode("ascii"))

    cp = {
        "name": name, "type": "vmess", "server": host, "port": port,
        "uuid": uuid_val, "alterId": 0, "cipher": "auto", "udp": True,
        "tls": use_tls, "network": "ws",
        "ws-opts": {"path": ws_path, "headers": {"Host": ws_host} if ws_host else {}},
    }
    if use_tls:
        cp["servername"] = sni
        cp["skip-cert-verify"] = False
    clash_proxies.append(cp)

    lp = [f'{name} = VMess,{host},{port},auto,"{uuid_val}"', "transport=ws", "alterId=0", f'path="{ws_path}"']
    if ws_host:
        lp.append(f"host={ws_host}")
    if use_tls:
        lp.extend(["over-tls=true", f"sni={sni}", "skip-cert-verify=false"])
    lp.append("udp=true")
    loon_lines.append(",".join(lp))

    sbo = {
        "type": "vmess", "tag": name, "server": host, "server_port": port,
        "uuid": uuid_val, "security": "auto", "alter_id": 0,
        "transport": {"type": "ws", "path": ws_path, "headers": {"Host": ws_host} if ws_host else {}},
    }
    if use_tls:
        sbo["tls"] = {"enabled": True, "server_name": sni, "utls": {"enabled": True, "fingerprint": "chrome"}}
    sb_outbounds.append(sbo)
    proxy_names.append(name)

def add_hy2_node(name, host, port, hop_range, obfs_pw=""):
    hop_dash = hop_to_dash(hop_range) if en_port_hop else ""
    q_dict = {"sni": tls_sni, "insecure": str(insecure), "alpn": "h3"}
    if hop_dash:
        q_dict["mport"] = hop_dash
    if hy2_up > 0 and hy2_down > 0:
        q_dict["upmbps"] = str(hy2_up)
        q_dict["downmbps"] = str(hy2_down)
    if obfs_pw:
        q_dict["obfs"] = "salamander"
        q_dict["obfs-password"] = obfs_pw
    links.append(f"hysteria2://{hy2_pass}@{url_host(host)}:{port}/?{urllib.parse.urlencode(q_dict)}#{urllib.parse.quote(name)}")

    cp = {
        "name": name, "type": "hysteria2", "server": host, "port": port,
        "password": hy2_pass, "sni": tls_sni, "alpn": ["h3"],
        "skip-cert-verify": skip_cert_verify,
    }
    if hop_dash:
        cp["ports"] = hop_dash
    if hy2_up > 0 and hy2_down > 0:
        cp["up"] = f"{hy2_up} Mbps"
        cp["down"] = f"{hy2_down} Mbps"
    if obfs_pw:
        cp["obfs"] = "salamander"
        cp["obfs-password"] = obfs_pw
    clash_proxies.append(cp)

    lp = [
        f'{name} = Hysteria2,{host},{port},"{hy2_pass}"',
        f"sni={tls_sni}", f"skip-cert-verify={loon_bool(skip_cert_verify)}", 'alpn="h3"', "udp=true",
    ]
    if hy2_down > 0:
        lp.append(f"download-bandwidth={hy2_down}")
    if obfs_pw:
        lp.append(f'salamander-password="{obfs_pw}"')
    loon_lines.append(",".join(lp))

    sbo = {
        "type": "hysteria2", "tag": name, "server": host, "server_port": port,
        "password": hy2_pass,
        "tls": {"enabled": True, "server_name": tls_sni, "alpn": ["h3"], "insecure": skip_cert_verify},
    }
    if en_port_hop and hop_range and ":" in hop_range:
        sbo["server_ports"] = [hop_range]
        sbo["hop_interval"] = "30s"
    if hy2_up > 0 and hy2_down > 0:
        sbo["up_mbps"] = hy2_up
        sbo["down_mbps"] = hy2_down
    if obfs_pw:
        sbo["obfs"] = {"type": "salamander", "password": obfs_pw}
    sb_outbounds.append(sbo)
    proxy_names.append(name)

def make_node_name(idx, extra=""):
    base = f"{node_region}{idx:02d}-{node_suffix}" if node_suffix else f"{node_region}{idx:02d}"
    return f"{base}{extra}"

def emit_direct_family(raw_host, tls_host_override, suffix=""):
    t_host = tls_host_override or raw_host
    idx = 0

    if en_vless:
        idx += 1
        name = make_node_name(idx, suffix)
        q = urllib.parse.urlencode({
            "encryption": "none", "flow": "xtls-rprx-vision", "security": "reality",
            "sni": reality_sni, "fp": "chrome", "pbk": reality_pub, "sid": reality_sid, "type": "tcp",
        })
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
            "type": "vless", "tag": name, "server": raw_host, "server_port": p_vless,
            "uuid": uuid_val, "flow": "xtls-rprx-vision",
            "tls": {
                "enabled": True, "server_name": reality_sni,
                "utls": {"enabled": True, "fingerprint": "chrome"},
                "reality": {"enabled": True, "public_key": reality_pub, "short_id": reality_sid},
            },
        })
        proxy_names.append(name)

    if en_hy2:
        idx += 1
        add_hy2_node(make_node_name(idx, suffix), t_host, p_hy2, hy2_hop, "")
        if en_hy2_obfs:
            idx += 1
            add_hy2_node(make_node_name(idx, suffix), t_host, p_hy2_obfs, hy2_obfs_hop, hy2_obfs_pass)

    if en_tuic:
        idx += 1
        name = make_node_name(idx, suffix)
        q_d = {"congestion_control": "bbr", "alpn": "h3", "sni": tls_sni, "udp_relay_mode": "native", "allow_insecure": str(insecure)}
        links.append(f"tuic://{uuid_val}:{tuic_pass}@{url_host(t_host)}:{p_tuic}/?{urllib.parse.urlencode(q_d)}#{urllib.parse.quote(name)}")
        cp = {
            "name": name, "type": "tuic", "server": t_host, "port": p_tuic,
            "uuid": uuid_val, "password": tuic_pass, "alpn": ["h3"],
            "congestion-controller": "bbr", "udp-relay-mode": "native",
            "sni": tls_sni, "skip-cert-verify": skip_cert_verify,
        }
        clash_proxies.append(cp)
        sb_outbounds.append({
            "type": "tuic", "tag": name, "server": t_host, "server_port": p_tuic,
            "uuid": uuid_val, "password": tuic_pass, "congestion_control": "bbr",
            "udp_relay_mode": "native",
            "tls": {"enabled": True, "server_name": tls_sni, "alpn": ["h3"], "insecure": skip_cert_verify},
        })
        proxy_names.append(name)

    if en_anytls:
        idx += 1
        name = make_node_name(idx, suffix)
        q = urllib.parse.urlencode({"sni": tls_sni, "insecure": str(insecure)})
        links.append(f"anytls://{anytls_pass}@{url_host(t_host)}:{p_anytls}/?{q}#{urllib.parse.quote(name)}")
        clash_proxies.append({
            "name": name, "type": "anytls", "server": t_host, "port": p_anytls,
            "password": anytls_pass, "client-fingerprint": "chrome", "udp": True,
            "idle-session-check-interval": 30, "idle-session-timeout": 30, "min-idle-session": 1,
            "sni": tls_sni, "skip-cert-verify": skip_cert_verify,
        })
        loon_lines.append(
            f'{name} = AnyTLS,{t_host},{p_anytls},"{anytls_pass}",sni={tls_sni},'
            f'skip-cert-verify={loon_bool(skip_cert_verify)},tls-profile=chrome,idle-session-timeout=30,udp=true'
        )
        sb_outbounds.append({
            "type": "anytls", "tag": name, "server": t_host, "server_port": p_anytls,
            "password": anytls_pass,
            "idle_session_check_interval": "30s", "idle_session_timeout": "30s", "min_idle_session": 1,
            "tls": {"enabled": True, "server_name": tls_sni, "utls": {"enabled": True, "fingerprint": "chrome"}, "insecure": skip_cert_verify},
        })
        proxy_names.append(name)

    return idx

# 主节点族
main_idx = emit_direct_family(server_ip, tls_host_main, "")

# VMess-WS / Argo 443 + 80
if en_vmess:
    if argo_mode in ("temp", "fixed") and argo_domain:
        targets = argo_cf_ips if argo_cf_ips else [argo_domain]
        for host in targets:
            main_idx += 1
            add_vmess_node(make_node_name(main_idx, "-Argo"), host, 443, argo_domain, True, argo_domain)
            if argo_plain_80:
                main_idx += 1
                add_vmess_node(make_node_name(main_idx, "-Argo80"), host, 80, argo_domain, False, "")
    if vmess_cdn_ips and (vmess_cdn_host or acme_domain):
        cdn_h = vmess_cdn_host or acme_domain
        for host in vmess_cdn_ips:
            main_idx += 1
            add_vmess_node(make_node_name(main_idx, "-CDN"), host, 80 if not use_acme else 443, cdn_h, use_acme, cdn_h)
    elif argo_mode == "off" or not argo_domain:
        vmess_tls = use_acme
        vmess_host = acme_domain if use_acme else server_ip
        vmess_ws_host = acme_domain if use_acme else server_ip
        main_idx += 1
        add_vmess_node(make_node_name(main_idx), vmess_host, p_vmess, vmess_ws_host, vmess_tls, acme_domain)

# 双栈 -v6 副本（仅当主入口不是 IPv6 且检测到公网 IPv6 时）
if en_v6_nodes and server_ipv6 and not is_ipv6(server_ip):
    emit_direct_family(server_ipv6, server_ipv6, "-v6")

# 中转副本（如春川 NLB -kr）
if relay_ip:
    emit_direct_family(relay_ip, relay_ip, relay_suffix)

nodes_text = "\n".join(links) + ("\n" if links else "")
with open(os.path.join(work_dir, "nodes.txt"), "w", encoding="utf-8") as f:
    f.write(nodes_text)
with open(os.path.join(work_dir, "sub.txt"), "w", encoding="utf-8") as f:
    f.write(base64.b64encode(nodes_text.encode("utf-8")).decode("ascii") + "\n")
with open(os.path.join(work_dir, "loon.conf"), "w", encoding="utf-8") as f:
    f.write("# Generated locally by Yx v2 for Loon\n[Proxy]\n")
    f.write("\n".join(loon_lines) + ("\n" if loon_lines else ""))

# ------------------------------------------------------------------------------
# 3. Clash / Mihomo YAML（兼容 Clash Party / Verge / OpenClash / Stash）
# ------------------------------------------------------------------------------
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
            "proxies": ["自动测速", "故障转移"] + proxy_names + ["DIRECT"],
        },
        {
            "name": "自动测速",
            "type": "url-test",
            "proxies": proxy_names if proxy_names else ["DIRECT"],
            "url": "https://www.gstatic.com/generate_204",
            "interval": 300,
        },
        {
            "name": "故障转移",
            "type": "fallback",
            "proxies": proxy_names if proxy_names else ["DIRECT"],
            "url": "https://www.gstatic.com/generate_204",
            "interval": 180,
        },
    ],
    "rules": [
        "GEOIP,LAN,DIRECT,no-resolve",
        "GEOIP,CN,DIRECT,no-resolve",
        "MATCH,节点选择",
    ],
}

with open(os.path.join(work_dir, "clash.yaml"), "w", encoding="utf-8") as f:
    f.write("# Generated locally by Yx v2 - Zero third-party converter\n")
    f.write("\n".join(dump_yaml(clash_doc)) + "\n")

# ------------------------------------------------------------------------------
# 4. Sing-box 客户端配置（1.12 ~ 1.14+ SFA / SFI / SFW 通用：含 TUN + CN 直连）
# ------------------------------------------------------------------------------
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
        "rules": [
            {"rule_set": "geosite-cn", "server": "dns-local"},
        ],
        "final": "dns-remote",
    },
    "inbounds": [
        {
            "type": "tun",
            "tag": "tun-in",
            "address": ["172.19.0.1/30"],
            "auto_route": True,
            "strict_route": True,
            "stack": "system",
        },
        {
            "type": "mixed",
            "tag": "mixed-in",
            "listen": "127.0.0.1",
            "listen_port": 7890,
        },
    ],
    "outbounds": client_outbounds,
    "route": {
        "rule_set": [
            {
                "tag": "geosite-cn",
                "type": "remote",
                "format": "binary",
                "url": "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs",
                "download_detour": "proxy",
            },
            {
                "tag": "geoip-cn",
                "type": "remote",
                "format": "binary",
                "url": "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs",
                "download_detour": "proxy",
            },
        ],
        "rules": [
            {"action": "sniff"},
            {"protocol": "dns", "action": "hijack-dns"},
            {"ip_is_private": True, "action": "route", "outbound": "direct"},
            {"rule_set": ["geosite-cn", "geoip-cn"], "action": "route", "outbound": "direct"},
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
Description=Yx Sing-box Service
Documentation=https://sing-box.sagernet.org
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
description="Yx Sing-box Service"
command="${SB_BIN}"
command_args="run -c ${CONFIG_FILE}"
command_background="yes"
pidfile="/run/${SERVICE_SB}.pid"
${ulimit_line}

depend() {
    need net
    after firewall
}
EOF
        chmod +x "/etc/init.d/${SERVICE_SB}"
        rc-update add "$SERVICE_SB" default >/dev/null 2>&1 || true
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
# 内核调优（SJ1/SJ2 实测参数 + MTU 1500 自动修正）与精准防火墙/端口跳跃持久化
# ==============================================================================

optimize_kernel() {
    log_info "正在应用高性能代理内核调优（BBR + fq + 64MB UDP/TCP 缓冲 + TFO + MTU 探测）..."
    cat > /etc/sysctl.d/98-mysb-tune.conf <<'EOF'
# Yx v2 proxy kernel tuning (TCP + QUIC/UDP)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 2097152
net.core.wmem_default = 2097152
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_mtu_probing = 1
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_fastopen = 3
EOF
    local ok_cnt=0 fail_cnt=0 line k v
    while IFS='=' read -r k v; do
        k="$(echo "${k:-}" | tr -d '[:space:]')"
        v="$(echo "${v:-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        [[ -z "$k" || "$k" == \#* ]] && continue
        if sysctl -w "${k}=${v}" >/dev/null 2>&1; then
            ok_cnt=$((ok_cnt + 1))
        else
            fail_cnt=$((fail_cnt + 1))
        fi
    done < /etc/sysctl.d/98-mysb-tune.conf

    local cc rmem
    cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
    rmem="$(sysctl -n net.core.rmem_max 2>/dev/null || echo unknown)"
    if (( ok_cnt > 0 )); then
        log_info "内核调优已应用 (${ok_cnt} 项成功, ${fail_cnt} 项跳过): cc=${cc}, rmem_max=${rmem}"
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
        log_info "检测到默认网卡 ${iface} MTU=${cur_mtu}（如甲骨文默认 9000），正在调整为 1500 以优化 QUIC/外网稳定性..."
        if ip link set dev "$iface" mtu 1500 2>/dev/null; then
            if [[ -d /etc/systemd/network ]]; then
                local dropin_dir="/etc/systemd/network/10-netplan-${iface}.network.d"
                mkdir -p "$dropin_dir"
                cat > "${dropin_dir}/mysb-mtu1500.conf" <<EOF
[Link]
MTUBytes=1500

[DHCPv4]
UseMTU=false
EOF
            fi
            log_info "网卡 ${iface} MTU 已设为 1500"
        else
            log_warn "当前环境不允许修改网卡 MTU，已跳过"
        fi
    fi
}

write_and_apply_net_rules() {
    load_settings
    mkdir -p "$WORK_DIR"
    cat > "$NET_APPLY_SH" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
SETTINGS_FILE="${1:-/etc/my-sb/settings.env}"
[[ -f "$SETTINGS_FILE" ]] || exit 0
# shellcheck disable=SC1090
source "$SETTINGS_FILE"

ACTION="${2:-apply}"

apply_ip_tables() {
    local bin="$1"
    command -v "$bin" >/dev/null 2>&1 || return 0
    "$bin" -L INPUT -n >/dev/null 2>&1 || return 0

    # 清理旧链（只动 MYSB_* 专用链，绝不清空主机原有防火墙/Docker/ORACLE_GUARD）
    "$bin" -D INPUT -j MYSB_IN 2>/dev/null || true
    "$bin" -F MYSB_IN 2>/dev/null || true
    "$bin" -X MYSB_IN 2>/dev/null || true

    if [[ "$bin" == "iptables" ]]; then
        "$bin" -D INPUT -j MYSB_EGRESS_IN 2>/dev/null || true
        "$bin" -F MYSB_EGRESS_IN 2>/dev/null || true
        "$bin" -X MYSB_EGRESS_IN 2>/dev/null || true
    fi

    if "$bin" -t nat -L PREROUTING -n >/dev/null 2>&1; then
        "$bin" -t nat -D PREROUTING -j MYSB_DNAT 2>/dev/null || true
        "$bin" -t nat -F MYSB_DNAT 2>/dev/null || true
        "$bin" -t nat -X MYSB_DNAT 2>/dev/null || true
    fi

    [[ "$ACTION" == "remove" ]] && return 0

    # 1. 干净出口防入站扫描链（仅 IPv4 副出口）
    if [[ "$bin" == "iptables" && -n "${EGRESS_BIND_IP:-}" && "${EGRESS_DROP_IN:-1}" == "1" ]]; then
        "$bin" -N MYSB_EGRESS_IN 2>/dev/null || true
        "$bin" -A MYSB_EGRESS_IN -d "$EGRESS_BIND_IP" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
        "$bin" -A MYSB_EGRESS_IN -d "$EGRESS_BIND_IP" -p icmp -j RETURN
        "$bin" -A MYSB_EGRESS_IN -d "$EGRESS_BIND_IP" -j DROP
        "$bin" -I INPUT 1 -j MYSB_EGRESS_IN
    fi

    # 2. 精准端口放行链 MYSB_IN（插入 INPUT 前部，早于 Oracle 默认 REJECT）
    "$bin" -N MYSB_IN 2>/dev/null || true
    [[ "${ENABLE_VLESS:-0}" == "1" ]]  && "$bin" -A MYSB_IN -p tcp --dport "$PORT_VLESS" -j ACCEPT
    [[ "${ENABLE_VMESS:-0}" == "1" ]]  && "$bin" -A MYSB_IN -p tcp --dport "$PORT_VMESS" -j ACCEPT
    [[ "${ENABLE_ANYTLS:-0}" == "1" ]] && "$bin" -A MYSB_IN -p tcp --dport "$PORT_ANYTLS" -j ACCEPT
    [[ "${ENABLE_HY2:-0}" == "1" ]]    && "$bin" -A MYSB_IN -p udp --dport "$PORT_HY2" -j ACCEPT
    [[ "${ENABLE_HY2:-0}" == "1" && "${ENABLE_HY2_OBFS:-0}" == "1" ]] && "$bin" -A MYSB_IN -p udp --dport "$PORT_HY2_OBFS" -j ACCEPT
    [[ "${ENABLE_TUIC:-0}" == "1" ]]   && "$bin" -A MYSB_IN -p udp --dport "$PORT_TUIC" -j ACCEPT
    [[ "${SUB_ENABLE:-0}" == "1" ]]    && "$bin" -A MYSB_IN -p tcp --dport "$SUB_PORT" -j ACCEPT

    # 3. UDP 多端口跳跃 DNAT（条件具备时生效，REDIRECT 不可用时回退 DNAT）
    if [[ "${ENABLE_PORT_HOP:-0}" == "1" ]] && "$bin" -t nat -L PREROUTING -n >/dev/null 2>&1; then
        "$bin" -t nat -N MYSB_DNAT 2>/dev/null || true
        if [[ "${ENABLE_HY2:-0}" == "1" && -n "${HY2_HOP_RANGE:-}" ]]; then
            "$bin" -t nat -A MYSB_DNAT -p udp --dport "$HY2_HOP_RANGE" -j REDIRECT --to-ports "$PORT_HY2" 2>/dev/null \
                || "$bin" -t nat -A MYSB_DNAT -p udp --dport "$HY2_HOP_RANGE" -j DNAT --to-destination ":${PORT_HY2}" 2>/dev/null || true
            "$bin" -A MYSB_IN -p udp --dport "$HY2_HOP_RANGE" -j ACCEPT
        fi
        if [[ "${ENABLE_HY2:-0}" == "1" && "${ENABLE_HY2_OBFS:-0}" == "1" && -n "${HY2_OBFS_HOP_RANGE:-}" ]]; then
            "$bin" -t nat -A MYSB_DNAT -p udp --dport "$HY2_OBFS_HOP_RANGE" -j REDIRECT --to-ports "$PORT_HY2_OBFS" 2>/dev/null \
                || "$bin" -t nat -A MYSB_DNAT -p udp --dport "$HY2_OBFS_HOP_RANGE" -j DNAT --to-destination ":${PORT_HY2_OBFS}" 2>/dev/null || true
            "$bin" -A MYSB_IN -p udp --dport "$HY2_OBFS_HOP_RANGE" -j ACCEPT
        fi
        if [[ "${ENABLE_TUIC:-0}" == "1" && -n "${TUIC_HOP_RANGE:-}" ]]; then
            "$bin" -t nat -A MYSB_DNAT -p udp --dport "$TUIC_HOP_RANGE" -j REDIRECT --to-ports "$PORT_TUIC" 2>/dev/null \
                || "$bin" -t nat -A MYSB_DNAT -p udp --dport "$TUIC_HOP_RANGE" -j DNAT --to-destination ":${PORT_TUIC}" 2>/dev/null || true
            "$bin" -A MYSB_IN -p udp --dport "$TUIC_HOP_RANGE" -j ACCEPT
        fi
        "$bin" -t nat -I PREROUTING 1 -j MYSB_DNAT
    fi

    # 放行链挂到 MYSB_EGRESS_IN 之后（或 INPUT 第 1 位）
    if [[ "$bin" == "iptables" && -n "${EGRESS_BIND_IP:-}" && "${EGRESS_DROP_IN:-1}" == "1" ]]; then
        "$bin" -I INPUT 2 -j MYSB_IN
    else
        "$bin" -I INPUT 1 -j MYSB_IN
    fi
}

apply_ip_tables iptables
apply_ip_tables ip6tables
EOF
    chmod 700 "$NET_APPLY_SH"
    bash "$NET_APPLY_SH" "$SETTINGS_FILE" apply || true

    # 同时适配 UFW / firewalld（如果它们处于激活状态）
    local ports_tcp=() ports_udp=()
    [[ "$ENABLE_VLESS" == "1" ]]  && ports_tcp+=("$PORT_VLESS")
    [[ "$ENABLE_VMESS" == "1" ]]  && ports_tcp+=("$PORT_VMESS")
    [[ "$ENABLE_ANYTLS" == "1" ]] && ports_tcp+=("$PORT_ANYTLS")
    [[ "$SUB_ENABLE" == "1" ]]    && ports_tcp+=("$SUB_PORT")
    [[ "$ENABLE_HY2" == "1" ]]    && ports_udp+=("$PORT_HY2")
    [[ "$ENABLE_HY2" == "1" && "$ENABLE_HY2_OBFS" == "1" ]] && ports_udp+=("$PORT_HY2_OBFS")
    [[ "$ENABLE_TUIC" == "1" ]]   && ports_udp+=("$PORT_TUIC")
    if [[ "$ENABLE_PORT_HOP" == "1" ]]; then
        [[ "$ENABLE_HY2" == "1" && -n "$HY2_HOP_RANGE" ]] && ports_udp+=("$HY2_HOP_RANGE")
        [[ "$ENABLE_HY2" == "1" && "$ENABLE_HY2_OBFS" == "1" && -n "$HY2_OBFS_HOP_RANGE" ]] && ports_udp+=("$HY2_OBFS_HOP_RANGE")
        [[ "$ENABLE_TUIC" == "1" && -n "$TUIC_HOP_RANGE" ]] && ports_udp+=("$TUIC_HOP_RANGE")
    fi

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "active"; then
        for p in "${ports_tcp[@]}"; do ufw allow "${p}/tcp" >/dev/null 2>&1 || true; done
        for p in "${ports_udp[@]}"; do ufw allow "${p}/udp" >/dev/null 2>&1 || true; done
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        for p in "${ports_tcp[@]}"; do firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null 2>&1 || true; done
        for p in "${ports_udp[@]}"; do
            local fp="${p/:/-}"
            firewall-cmd --permanent --add-port="${fp}/udp" >/dev/null 2>&1 || true
        done
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi

    # 注册开机持久化服务 mysb-net
    detect_os
    if [[ "$INIT_SYS" == "systemd" ]]; then
        cat > "/etc/systemd/system/${SERVICE_NET}.service" <<EOF
[Unit]
Description=Yx Firewall & UDP Port-Hopping Persistence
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
description="Yx Firewall & UDP Port-Hopping Persistence"
start() {
    /usr/bin/env bash ${NET_APPLY_SH} ${SETTINGS_FILE} apply
}
stop() {
    /usr/bin/env bash ${NET_APPLY_SH} ${SETTINGS_FILE} remove
}
EOF
        chmod +x "/etc/init.d/${SERVICE_NET}"
        rc-update add "$SERVICE_NET" default >/dev/null 2>&1 || true
    fi
}

# ==============================================================================
# Argo 隧道管理（官方 cloudflared + 临时隧道重启自动刷新订阅 + Token 隔离）
# ==============================================================================

write_argo_runner() {
    cat > "$ARGO_ENV_FILE" <<EOF
TUNNEL_TOKEN=${ARGO_TOKEN}
EOF
    chmod 600 "$ARGO_ENV_FILE"

    cat > "$ARGO_RUN_SH" <<EOF
#!/usr/bin/env bash
set -uo pipefail
source "${SETTINGS_FILE}"
if [[ -f "${ARGO_ENV_FILE}" ]]; then
    set -a
    source "${ARGO_ENV_FILE}"
    set +a
fi

if [[ "\${ARGO_MODE:-off}" == "temp" ]]; then
    : > "${WORK_DIR}/argo.log"
    chmod 600 "${WORK_DIR}/argo.log"
    (
        for _ in \$(seq 1 45); do
            if [[ -f "${WORK_DIR}/argo.log" ]]; then
                dom="\$(grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "${WORK_DIR}/argo.log" | tail -n 1 | sed 's|https://||' || true)"
                if [[ -n "\$dom" ]]; then
                    if [[ "\$dom" != "\${ARGO_DOMAIN:-}" && -x "${SELF_BIN}" ]]; then
                        "${SELF_BIN}" --sync-argo-domain "\$dom" >/dev/null 2>&1 || true
                    fi
                    break
                fi
            fi
            sleep 1
        done
    ) &
    exec "${CF_BIN}" tunnel --no-autoupdate --edge-ip-version auto --protocol http2 --url "http://127.0.0.1:\${PORT_VMESS}" --logfile "${WORK_DIR}/argo.log"
elif [[ "\${ARGO_MODE:-off}" == "fixed" ]]; then
    # cloudflared 原生读取环境变量 TUNNEL_TOKEN，命令行不再暴露 Token
    exec "${CF_BIN}" tunnel --no-autoupdate --edge-ip-version auto --protocol http2 run
fi
EOF
    chmod 700 "$ARGO_RUN_SH"
}

setup_argo_service() {
    detect_os
    install_shortcut
    write_argo_runner
    if [[ "$INIT_SYS" == "systemd" ]]; then
        cat > "/etc/systemd/system/${SERVICE_ARGO}.service" <<EOF
[Unit]
Description=Yx Cloudflare Argo Tunnel
After=network-online.target ${SERVICE_SB}.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/env bash ${ARGO_RUN_SH}
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable "$SERVICE_ARGO" >/dev/null 2>&1 || true
    elif [[ "$INIT_SYS" == "openrc" ]]; then
        cat > "/etc/init.d/${SERVICE_ARGO}" <<EOF
#!/sbin/openrc-run
name="${SERVICE_ARGO}"
description="Yx Cloudflare Argo Tunnel"
command="/usr/bin/env"
command_args="bash ${ARGO_RUN_SH}"
command_background="yes"
pidfile="/run/${SERVICE_ARGO}.pid"
depend() {
    need net
}
EOF
        chmod +x "/etc/init.d/${SERVICE_ARGO}"
        rc-update add "$SERVICE_ARGO" default >/dev/null 2>&1 || true
    fi
}

stop_argo() {
    service_stop "$SERVICE_ARGO"
    detect_os
    if [[ "$INIT_SYS" == "systemd" ]]; then
        systemctl disable "$SERVICE_ARGO" >/dev/null 2>&1 || true
        rm -f "/etc/systemd/system/${SERVICE_ARGO}.service"
        systemctl daemon-reload
    elif [[ "$INIT_SYS" == "openrc" ]]; then
        rc-update del "$SERVICE_ARGO" default >/dev/null 2>&1 || true
        rm -f "/etc/init.d/${SERVICE_ARGO}"
    fi
    rm -f "${WORK_DIR}/argo.log" "$ARGO_ENV_FILE" "$ARGO_RUN_SH"
    ARGO_MODE="off"
    ARGO_DOMAIN=""
    ARGO_TOKEN=""
}

sync_argo_domain_internal() {
    local new_dom="${1:-}"
    [[ -z "$new_dom" ]] && return 0
    load_settings
    ARGO_DOMAIN="$new_dom"
    generate_all_configs
}

start_argo_temp() {
    load_settings
    if [[ "$ENABLE_VMESS" != "1" ]]; then
        log_warn "Argo 依赖 VMess-WS 入站，将自动开启 VMess-WS"
        ENABLE_VMESS="1"
    fi
    [[ ! -x "$CF_BIN" ]] && { install_cloudflared || return 1; }

    ARGO_MODE="temp"
    ARGO_DOMAIN=""
    generate_all_configs
    check_and_reload_sb || return 1
    write_and_apply_net_rules

    setup_argo_service
    service_restart "$SERVICE_ARGO"

    log_info "正在等待 Cloudflare 分配临时隧道域名（最多 25 秒）..."
    local domain="" i
    for i in $(seq 1 25); do
        if [[ -f "${WORK_DIR}/argo.log" ]]; then
            domain="$(grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "${WORK_DIR}/argo.log" | tail -n 1 | sed 's|https://||' || true)"
            [[ -n "$domain" ]] && break
        fi
        sleep 1
    done

    if [[ -z "$domain" ]]; then
        log_err "未能从日志获取到临时域名，请检查 ${WORK_DIR}/argo.log"
        return 1
    fi

    ARGO_DOMAIN="$domain"
    generate_all_configs
    log_info "Argo 临时隧道已就绪: ${ARGO_DOMAIN}（已内置重启自刷新，服务器重启后自动更新订阅）"
}

start_argo_fixed() {
    load_settings
    [[ "$ENABLE_VMESS" != "1" ]] && ENABLE_VMESS="1"
    [[ ! -x "$CF_BIN" ]] && { install_cloudflared || return 1; }

    read -rsp "请输入 Cloudflare Tunnel Token（输入不可见）: " input_token; echo ""
    read -rp "请输入已在 Zero Trust 绑定到 http://127.0.0.1:${PORT_VMESS} 的域名: " input_domain
    if [[ -z "$input_token" || -z "$input_domain" ]]; then
        log_err "Token 和域名均不能为空"
        return 1
    fi

    ARGO_MODE="fixed"
    ARGO_TOKEN="$input_token"
    ARGO_DOMAIN="$input_domain"
    generate_all_configs
    check_and_reload_sb || return 1
    write_and_apply_net_rules
    setup_argo_service
    service_restart "$SERVICE_ARGO"
    log_info "Argo 固定隧道已启动，域名: ${ARGO_DOMAIN}（Token 已隔离保存在 ${ARGO_ENV_FILE}）"
}

# ==============================================================================
# 官方 Cloudflare WARP 免费账号纯 Python 自动注册（零闭源二进制）
# ==============================================================================

register_warp_free() {
    if [[ ! -x "$SB_BIN" ]]; then
        log_err "请先安装 sing-box 以生成 WireGuard 密钥对"
        return 1
    fi
    log_info "正在使用 sing-box 生成 WireGuard 密钥并向 Cloudflare 官方 API 注册免费 WARP..."
    local kp priv pub
    kp="$("$SB_BIN" generate wg-keypair 2>/dev/null || true)"
    priv="$(echo "$kp" | awk '/PrivateKey/{print $2}')"
    pub="$(echo "$kp" | awk '/PublicKey/{print $2}')"
    if [[ -z "$priv" || -z "$pub" ]]; then
        log_err "生成 WireGuard 密钥对失败"
        return 1
    fi

    local reg_out
    reg_out="$(python3 - "$pub" <<'PY'
import base64, datetime, json, sys, urllib.request
pub = sys.argv[1]
payload = json.dumps({
    "key": pub,
    "install_id": "",
    "fcm_token": "",
    "tos": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"),
    "model": "PC",
    "serial_number": "",
    "locale": "en_US",
}).encode("utf-8")
req = urllib.request.Request(
    "https://api.cloudflareclient.com/v0a2158/reg",
    data=payload,
    headers={
        "Content-Type": "application/json; charset=UTF-8",
        "User-Agent": "okhttp/3.12.1",
        "CF-Client-Version": "a-6.11-2223",
    },
    method="POST",
)
with urllib.request.urlopen(req, timeout=15) as r:
    data = json.loads(r.read().decode("utf-8"))
cfg = data["config"]
addr = cfg["interface"]["addresses"]
cid = cfg["client_id"]
res = list(base64.b64decode(cid))[:3]
print(addr.get("v4", "172.16.0.2") + "/32")
print((addr.get("v6", "") + "/128") if addr.get("v6") else "")
print(",".join(str(x) for x in res))
PY
)" || {
        log_err "自动注册 Cloudflare WARP 失败（可能当前 IP 被限流，可改用手动填入模式）"
        return 1
    }

    local w_v4 w_v6 w_res
    w_v4="$(echo "$reg_out" | sed -n '1p')"
    w_v6="$(echo "$reg_out" | sed -n '2p')"
    w_res="$(echo "$reg_out" | sed -n '3p')"
    read -rp "分流模式: 1=仅指定域名走WARP(默认)  2=全局走WARP [1/2]: " w_m

    WARP_ENABLE="1"
    WARP_PRIVKEY="$priv"
    WARP_IPV4="${w_v4:-172.16.0.2/32}"
    WARP_IPV6="$w_v6"
    WARP_RESERVED="${w_res:-0,0,0}"
    WARP_MODE=$([[ "$w_m" == "2" ]] && echo "global" || echo "domains")
    generate_all_configs && check_and_reload_sb
    log_info "Cloudflare WARP 自动注册并启用成功 (v4=${WARP_IPV4}, v6=${WARP_IPV6:-无}, reserved=${WARP_RESERVED})"
}

# ==============================================================================
# 本地安全通用订阅服务（真双栈 + 非阻塞子线程 TLS 握手 + HEAD 支持 + Token 隔离）
# ==============================================================================

write_sub_server_py() {
    cat > "$SUB_SERVER_PY" <<'PYEOF'
#!/usr/bin/env python3
"""安全只读本地通用订阅服务 v2：
- 真双栈监听（优先 AF_INET6 + IPV6_V6ONLY=0，失败降级 AF_INET）；
- 非阻塞 TLS：仅在工作子线程中设置 15s 超时并完成 TLS 握手，防止扫描器挂死主线程；
- 支持 GET 与 HEAD，恒定时间比对环境变量 SUB_TOKEN，不暴露在命令行；
- /sub/<TOKEN> 按 User-Agent 或 ?target= 自动分发 Clash/Loon/Sing-box/Base64。
"""
import hmac
import http.server
import os
import socket
import ssl
import sys
import urllib.parse

WORK_DIR = os.environ.get("SUB_WORK_DIR", "/etc/my-sb")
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
    def _serve(self, send_body=True):
        if not TOKEN:
            self.send_response(404)
            self.end_headers()
            return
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
        if send_body:
            self.wfile.write(body)

    def do_GET(self):
        self._serve(send_body=True)

    def do_HEAD(self):
        self._serve(send_body=False)

    def log_message(self, fmt, *args):
        return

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

def create_server():
    try:
        srv = DualStackHTTPServer(("::", PORT), SafeSubHandler)
    except OSError:
        srv = IPv4HTTPServer(("0.0.0.0", PORT), SafeSubHandler)
    if CERT_PEM and KEY_PEM and os.path.isfile(CERT_PEM) and os.path.isfile(KEY_PEM):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(certfile=CERT_PEM, keyfile=KEY_PEM)
        srv.ssl_ctx = ctx
    return srv

if __name__ == "__main__":
    srv = create_server()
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
        cert_env="${CERT_DIR}/cert.pem"
        key_env="${CERT_DIR}/private.key"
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
Description=Yx Local Universal Subscription Server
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
set -a
source "${SUB_ENV_FILE}"
set +a
exec /usr/bin/env python3 "${SUB_SERVER_PY}"
EOF
        chmod 700 "${WORK_DIR}/sub-run.sh"
        cat > "/etc/init.d/${SERVICE_SUB}" <<EOF
#!/sbin/openrc-run
name="${SERVICE_SUB}"
description="Yx Local Universal Subscription Server"
command="/usr/bin/env"
command_args="bash ${WORK_DIR}/sub-run.sh"
command_background="yes"
pidfile="/run/${SERVICE_SUB}.pid"
depend() {
    need net
}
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
    if [[ "$SUB_ENABLE" != "1" ]]; then
        log_warn "本地通用订阅服务当前未开启（默认关闭以减少暴露面）"
        return 0
    fi
    local scheme="http" host="$SERVER_IP"
    if [[ "$CERT_MODE" == "acme" && -n "$ACME_DOMAIN" && -f "${CERT_DIR}/cert.pem" ]]; then
        scheme="https"
        host="$ACME_DOMAIN"
    fi
    [[ "$host" == *:* ]] && host="[${host}]"

    log_title "本地通用订阅链接（Token 已隔离保护，切勿外泄）"
    echo -e "${GREEN}${BOLD}★ 万能自适应通用订阅（Clash / Loon / Sing-box / Shadowrocket / v2rayN 一链通用）：${NC}"
    echo -e "  ${CYAN}${scheme}://${host}:${SUB_PORT}/sub/${SUB_TOKEN}${NC}\n"
    echo -e "指定格式独立链接（按需备用）："
    echo -e "  Clash / Mihomo (Clash Party): ${CYAN}${scheme}://${host}:${SUB_PORT}/clash/${SUB_TOKEN}${NC}"
    echo -e "  Loon 原生订阅:                ${CYAN}${scheme}://${host}:${SUB_PORT}/loon/${SUB_TOKEN}${NC}"
    echo -e "  Sing-box (SFA/SFI/SFW):       ${CYAN}${scheme}://${host}:${SUB_PORT}/singbox/${SUB_TOKEN}${NC}"
    echo -e "  Base64 (v2rayN/小火箭):       ${CYAN}${scheme}://${host}:${SUB_PORT}/base64/${SUB_TOKEN}${NC}"
}

# ==============================================================================
# 展示节点与一键安装
# ==============================================================================

show_nodes() {
    load_settings
    if [[ ! -f "$NODES_FILE" ]]; then
        log_warn "尚未安装或未生成节点配置，请先执行安装。"
        return 0
    fi

    local r_code="${NODE_REGION:-${NODE_PREFIX:-NODE}}"
    local r_sfx="${NODE_SUFFIX:-Yx}"
    local tag_sfx="${r_sfx:+-${r_sfx}}"
    log_title "当前生效协议、优化项与端口（Yx 全能进阶版）"
    echo -e "地区命名: ${CYAN}${r_code}${NC} (${r_code}01${tag_sfx}..) | 入口地址: ${CYAN}${SERVER_IP}${NC}${SERVER_IPV6:+ | IPv6: ${CYAN}${SERVER_IPV6}${NC} (v6副本=${ENABLE_V6_NODES})} | 证书: ${CYAN}${CERT_MODE}${NC} | 订阅端口: ${CYAN}${SUB_PORT}${NC}"
    [[ -n "$EGRESS_BIND_IP" ]] && echo -e "干净出口: ${GREEN}${EGRESS_BIND_IP}${NC} (ipv4_only=${EGRESS_IPV4_ONLY}, 入站拦截=${EGRESS_DROP_IN})"
    [[ -n "$RELAY_IP" ]]       && echo -e "中转副本: ${GREEN}${RELAY_IP}${NC} (后缀=${RELAY_SUFFIX})"
    local n_idx=0
    if [[ "$ENABLE_VLESS" == "1" ]]; then
        n_idx=$((n_idx + 1))
        echo -e "  - ${r_code}$(printf '%02d' "$n_idx")${tag_sfx} [VLESS-Reality-Vision] : TCP ${GREEN}${PORT_VLESS}${NC} (SNI: ${REALITY_SNI}, TFO: on)"
    fi
    if [[ "$ENABLE_HY2" == "1" ]]; then
        n_idx=$((n_idx + 1))
        echo -e "  - ${r_code}$(printf '%02d' "$n_idx")${tag_sfx} [Hysteria2]            : UDP ${GREEN}${PORT_HY2}${NC} (Brutal: ${HY2_UP_MBPS}/${HY2_DOWN_MBPS}M, 跳跃: $([[ "$ENABLE_PORT_HOP" == "1" ]] && echo "$HY2_HOP_RANGE" || echo "关"))"
        if [[ "$ENABLE_HY2_OBFS" == "1" ]]; then
            n_idx=$((n_idx + 1))
            echo -e "  - ${r_code}$(printf '%02d' "$n_idx")${tag_sfx} [Hysteria2-obfs]       : UDP ${GREEN}${PORT_HY2_OBFS}${NC} (Salamander 混淆, 跳跃: $([[ "$ENABLE_PORT_HOP" == "1" ]] && echo "$HY2_OBFS_HOP_RANGE" || echo "关"))"
        fi
    fi
    if [[ "$ENABLE_TUIC" == "1" ]]; then
        n_idx=$((n_idx + 1))
        echo -e "  - ${r_code}$(printf '%02d' "$n_idx")${tag_sfx} [TUIC v5]              : UDP ${GREEN}${PORT_TUIC}${NC} (跳跃: $([[ "$ENABLE_PORT_HOP" == "1" ]] && echo "$TUIC_HOP_RANGE" || echo "关"))"
    fi
    if [[ "$ENABLE_ANYTLS" == "1" ]]; then
        n_idx=$((n_idx + 1))
        echo -e "  - ${r_code}$(printf '%02d' "$n_idx")${tag_sfx} [AnyTLS]               : TCP ${GREEN}${PORT_ANYTLS}${NC} (连接池保活: 1, TFO: on)"
    fi
    if [[ "$ENABLE_VMESS" == "1" ]]; then
        n_idx=$((n_idx + 1))
        echo -e "  - ${r_code}$(printf '%02d' "$n_idx")${tag_sfx} [VMess-WS / Argo]      : TCP ${GREEN}${PORT_VMESS}${NC} (Path: ${WS_PATH}, Argo: ${ARGO_MODE}${ARGO_DOMAIN:+/${ARGO_DOMAIN}})"
    fi

    log_title "单节点分享链接（共 $(grep -c . "$NODES_FILE" 2>/dev/null || echo 0) 条）"
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        echo -e "${YELLOW}${line}${NC}\n"
    done < "$NODES_FILE"

    log_title "本地离线配置文件路径（零第三方转换）"
    echo -e "  明文链接: ${CYAN}${NODES_FILE}${NC} | Base64: ${CYAN}${SUB_FILE}${NC}"
    echo -e "  Clash:    ${CYAN}${CLASH_FILE}${NC} | Loon:   ${CYAN}${LOON_FILE}${NC}"
    echo -e "  Sing-box: ${CYAN}${CLIENT_SB_FILE}${NC}"

    [[ "$SUB_ENABLE" == "1" ]] && show_sub_urls

    if command -v qrencode >/dev/null 2>&1 && [[ -t 0 ]]; then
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
        log_warn "离线配置与订阅文件已刷新（本地 HTTP 订阅未开启，可在菜单 8 开启）。"
    fi
    show_nodes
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
    install_dependencies || return 1
    detect_os
    detect_arch || return 1

    log_title "Yx v${VERSION} 一键安装（自动启用 BBR/缓冲/MTU/端口跳跃/Hy2混淆/双栈）"

    detect_public_ip
    local default_ip="${IPV4:-$IPV6}"
    if [[ -n "$IPV4" && -n "$IPV6" ]]; then
        log_info "检测到双栈公网 IP: IPv4=${IPV4} | IPv6=${IPV6}（将自动生成 -v6 副本节点）"
    elif [[ -n "$IPV4" ]]; then
        log_info "检测到公网 IPv4: ${IPV4}"
    elif [[ -n "$IPV6" ]]; then
        log_info "检测到纯公网 IPv6: ${IPV6}"
    else
        log_warn "未能自动探测公网 IP，请手动输入"
    fi

    local detected_region
    detected_region="$(detect_server_region "$default_ip")"
    [[ -z "$detected_region" ]] && detected_region="NODE"
    log_info "自动识别到节点地区: ${detected_region}（默认命名: ${detected_region}01-Yx / ${detected_region}02-Yx ...）"

    read -rp "1/3 节点地区代码 [默认 ${detected_region}]: " in_region
    read -rp "2/3 对外连接 IP/域名 [默认 ${default_ip}]: " in_ip
    read -rp "3/3 证书模式: 1=免域名自签(默认) 2=ACME HTTP-01(需80空闲) 3=Cloudflare DNS-01 4=DuckDNS DNS-01 [1-4]: " in_cert

    local backup_settings=""
    if [[ -f "$SETTINGS_FILE" ]]; then
        backup_settings="${SETTINGS_FILE}.bak.$(date +%s)"
        cp -a "$SETTINGS_FILE" "$backup_settings"
    fi

    # 清除旧变量，重新初始化默认值
    unset PORT_VLESS PORT_VMESS PORT_HY2 PORT_HY2_OBFS PORT_TUIC PORT_ANYTLS SUB_PORT
    unset UUID HY2_PASS TUIC_PASS ANYTLS_PASS WS_PATH REALITY_PRIV REALITY_PUB REALITY_SID HY2_OBFS_PASS SUB_TOKEN
    unset NODE_REGION NODE_SUFFIX NODE_PREFIX
    init_default_settings

    NODE_REGION="${in_region:-$detected_region}"
    NODE_REGION="${NODE_REGION^^}"
    NODE_SUFFIX="Yx"
    NODE_PREFIX="$NODE_REGION"
    SERVER_IP="${in_ip:-$default_ip}"
    SERVER_IPV6="$IPV6"
    if [[ -n "$IPV4" && -n "$IPV6" ]]; then
        ENABLE_V6_NODES="1"
    else
        ENABLE_V6_NODES="0"
    fi
    if [[ -z "$SERVER_IP" ]]; then
        log_err "服务器 IP 不能为空"
        return 1
    fi
    [[ -z "$IPV4" && -n "$IPV6" ]] && IP_PREFERENCE="prefer_ipv6"

    if can_use_iptables_nat; then
        ENABLE_PORT_HOP="1"
        log_info "检测到 iptables NAT 可用，自动开启 Hy2 / Hy2-obfs / TUIC UDP 多端口跳跃"
    else
        ENABLE_PORT_HOP="0"
        log_warn "当前环境不支持 iptables NAT（受限容器），UDP 多端口跳跃已自动跳过，降级为单端口模式"
    fi

    if ! install_sing_box "latest"; then
        [[ -n "$backup_settings" ]] && mv -f "$backup_settings" "$SETTINGS_FILE"
        return 1
    fi
    ensure_reality_keypair

    local cert_ok=0
    case "${in_cert:-1}" in
        2|3|4)
            local m="standalone"
            [[ "$in_cert" == "3" ]] && m="dns_cf"
            [[ "$in_cert" == "4" ]] && m="dns_duckdns"
            read -rp "请输入域名: " in_domain
            read -rp "请输入通知邮箱（可回车跳过）: " in_mail
            if issue_acme_cert "$in_domain" "$in_mail" "$m"; then
                cert_ok=1
            else
                log_warn "ACME 签发未成功，已自动回退为免域名自签证书（安装完成后可在菜单 4 重新申请）"
            fi
            ;;
    esac
    if [[ "$cert_ok" -eq 0 ]]; then
        generate_self_signed_cert "$CERT_DOMAIN"
    fi

    optimize_kernel
    optimize_mtu
    generate_all_configs
    setup_sb_service
    write_and_apply_net_rules
    check_and_reload_sb || return 1
    install_shortcut
    [[ -n "$backup_settings" ]] && rm -f "$backup_settings"

    log_info "Yx 全能版部署完成！如需开启 HTTPS 万能订阅，请在主菜单选 8。"
    show_nodes
}

# ==============================================================================
# 子菜单（修改配置 / 证书 / Argo / 进阶调优与中转出口 / 订阅 / 服务 / 版本 / 卸载）
# ==============================================================================

menu_modify_config() {
    load_settings
    log_title "修改协议、端口与节点输出"
    echo "1. 修改各协议与订阅端口 (订阅=${SUB_PORT})"
    echo "2. 重新生成全部 UUID / 密码 / Reality 密钥"
    echo "3. 修改 Reality 伪装域名 (当前: ${REALITY_SNI})"
    echo "4. 单独开关协议 (VLESS=${ENABLE_VLESS} VMess=${ENABLE_VMESS} Hy2=${ENABLE_HY2} Hy2-obfs=${ENABLE_HY2_OBFS} TUIC=${ENABLE_TUIC} AnyTLS=${ENABLE_ANYTLS})"
    echo "5. 修改地区命名 / 后缀 / 对外 IP（支持 auto 自动识别）"
    echo "6. 开关双栈 -v6 副本节点 (当前: ${ENABLE_V6_NODES}, IPv6=${SERVER_IPV6:-无})"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1)
            local v old_sub_port="$SUB_PORT"
            read -rp "VLESS-Reality TCP [${PORT_VLESS}]: " v; [[ -n "$v" ]] && { is_valid_port "$v" && PORT_VLESS="$v" || { log_err "端口无效"; return 1; }; }
            read -rp "VMess-WS      TCP [${PORT_VMESS}]: " v; [[ -n "$v" ]] && { is_valid_port "$v" && PORT_VMESS="$v" || { log_err "端口无效"; return 1; }; }
            read -rp "Hysteria2     UDP [${PORT_HY2}]: " v;   [[ -n "$v" ]] && { is_valid_port "$v" && PORT_HY2="$v" || { log_err "端口无效"; return 1; }; }
            read -rp "Hy2-obfs      UDP [${PORT_HY2_OBFS}]: " v; [[ -n "$v" ]] && { is_valid_port "$v" && PORT_HY2_OBFS="$v" || { log_err "端口无效"; return 1; }; }
            read -rp "TUIC v5       UDP [${PORT_TUIC}]: " v;  [[ -n "$v" ]] && { is_valid_port "$v" && PORT_TUIC="$v" || { log_err "端口无效"; return 1; }; }
            read -rp "AnyTLS        TCP [${PORT_ANYTLS}]: " v; [[ -n "$v" ]] && { is_valid_port "$v" && PORT_ANYTLS="$v" || { log_err "端口无效"; return 1; }; }
            read -rp "订阅服务      TCP [${SUB_PORT}]: " v;    [[ -n "$v" ]] && { is_valid_port "$v" && SUB_PORT="$v" || { log_err "端口无效"; return 1; }; }
            generate_all_configs && write_and_apply_net_rules && check_and_reload_sb
            if [[ "$SUB_ENABLE" == "1" && "$SUB_PORT" != "$old_sub_port" ]]; then
                enable_sub_service
            fi
            ;;
        2)
            UUID="$(gen_uuid)"
            HY2_PASS="$(random_str 20)"
            HY2_OBFS_PASS="$(random_hex 12)"
            TUIC_PASS="$(random_str 20)"
            ANYTLS_PASS="$(random_str 20)"
            WS_PATH="/$(random_str 10)"
            REALITY_PRIV=""; REALITY_PUB=""
            REALITY_SID="$(random_hex 4)"
            ensure_reality_keypair
            generate_all_configs && check_and_reload_sb
            log_info "所有凭据已轮换更新"
            ;;
        3)
            echo "常用参考: www.apple.com / www.microsoft.com / www.amazon.com / www.amd.com"
            read -rp "输入新的 Reality 伪装域名 [${REALITY_SNI}]: " v
            [[ -n "$v" ]] && REALITY_SNI="$v"
            generate_all_configs && check_and_reload_sb
            ;;
        4)
            local v
            read -rp "启用 VLESS-Reality (1/0) [${ENABLE_VLESS}]: " v;    [[ "$v" =~ ^[01]$ ]] && ENABLE_VLESS="$v"
            read -rp "启用 VMess-WS      (1/0) [${ENABLE_VMESS}]: " v;    [[ "$v" =~ ^[01]$ ]] && ENABLE_VMESS="$v"
            read -rp "启用 Hysteria2     (1/0) [${ENABLE_HY2}]: " v;      [[ "$v" =~ ^[01]$ ]] && ENABLE_HY2="$v"
            read -rp "启用 Hy2-obfs 混淆 (1/0) [${ENABLE_HY2_OBFS}]: " v; [[ "$v" =~ ^[01]$ ]] && ENABLE_HY2_OBFS="$v"
            read -rp "启用 TUIC v5       (1/0) [${ENABLE_TUIC}]: " v;     [[ "$v" =~ ^[01]$ ]] && ENABLE_TUIC="$v"
            read -rp "启用 AnyTLS        (1/0) [${ENABLE_ANYTLS}]: " v;   [[ "$v" =~ ^[01]$ ]] && ENABLE_ANYTLS="$v"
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
            read -rp "输入 auto 自动重测公网 IP，或手动填 IP/域名 [${SERVER_IP}]: " v
            if [[ "$v" == "auto" ]]; then
                detect_public_ip
                [[ -n "$IPV4" ]] && SERVER_IP="$IPV4" || [[ -n "$IPV6" ]] && SERVER_IP="$IPV6"
                SERVER_IPV6="$IPV6"
                log_info "已刷新: SERVER_IP=${SERVER_IP}, SERVER_IPV6=${SERVER_IPV6:-无}"
            elif [[ -n "$v" ]]; then
                SERVER_IP="$v"
            fi
            generate_all_configs
            log_info "节点命名与配置已更新（客户端刷新订阅即可生效）"
            show_nodes
            ;;
        6)
            detect_public_ip
            [[ -n "$IPV6" ]] && SERVER_IPV6="$IPV6"
            read -rp "启用双栈 -v6 副本节点 (1/0) [${ENABLE_V6_NODES}]: " v
            [[ "$v" =~ ^[01]$ ]] && ENABLE_V6_NODES="$v"
            generate_all_configs
            log_info "已更新双栈节点输出"
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_cert() {
    load_settings
    log_title "证书管理（当前: ${CERT_MODE} ${ACME_DOMAIN:+| ${ACME_DOMAIN} | ${ACME_METHOD}}）"
    echo "1. 切换为免域名自签证书（当前 SNI: ${CERT_DOMAIN}）"
    echo "2. 申请 ACME 真实证书 — HTTP-01（需 80 端口空闲）"
    echo "3. 申请 ACME 真实证书 — Cloudflare DNS-01（无需 80 端口，支持 NAT 机/Caddy 共存）"
    echo "4. 申请 ACME 真实证书 — DuckDNS DNS-01（无需 80 端口，支持免费 DuckDNS）"
    echo "5. 手动强制续签当前 ACME 证书"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1)
            read -rp "输入自签证书伪装域名 [默认 www.bing.com]: " d
            generate_self_signed_cert "${d:-www.bing.com}"
            generate_all_configs && check_and_reload_sb
            [[ "$SUB_ENABLE" == "1" ]] && enable_sub_service
            ;;
        2|3|4)
            local m="standalone"
            [[ "$ch" == "3" ]] && m="dns_cf"
            [[ "$ch" == "4" ]] && m="dns_duckdns"
            read -rp "输入域名: " d
            read -rp "输入通知邮箱（可回车跳过）: " mail
            if issue_acme_cert "$d" "$mail" "$m"; then
                generate_all_configs && check_and_reload_sb
                [[ "$SUB_ENABLE" == "1" ]] && enable_sub_service
            fi
            ;;
        5)
            if [[ -x "$HOME/.acme.sh/acme.sh" && -n "$ACME_DOMAIN" ]]; then
                "$HOME/.acme.sh/acme.sh" --renew -d "$ACME_DOMAIN" --ecc --force || log_warn "续签返回非 0，请查看上方输出"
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

menu_argo() {
    load_settings
    log_title "Argo 隧道与 CDN 优选（当前: ${ARGO_MODE} ${ARGO_DOMAIN:+| ${ARGO_DOMAIN}} | 80明文=${ARGO_PLAIN_80}）"
    echo "1. 启用 / 重置 Argo 临时隧道（重启自动刷新域名与订阅）"
    echo "2. 启用 Argo 固定隧道（Cloudflare Zero Trust Token + 固定域名）"
    echo "3. 配置 Argo Cloudflare 优选 IP/域名列表（当前: ${ARGO_CF_IPS:-未设置}）"
    echo "4. 开关 Argo 80 端口明文节点副本（当前: ${ARGO_PLAIN_80}）"
    echo "5. 配置直连 VMess-WS CDN 优选 IP 与 Host（当前: ${VMESS_CDN_IPS:-未设置} / ${VMESS_CDN_HOST:-未设置}）"
    echo "6. 关闭 Argo 隧道并恢复直连 VMess-WS"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1) start_argo_temp ;;
        2) start_argo_fixed ;;
        3)
            echo "示例: cloudflare.se,www.shopify.com,104.16.0.1（输入 clear 清空）"
            read -rp "输入优选 IP/域名列表: " ips
            [[ "$ips" == "clear" ]] && ARGO_CF_IPS="" || ARGO_CF_IPS="$ips"
            generate_all_configs
            log_info "已更新 Argo 优选节点"
            ;;
        4)
            read -rp "启用 Argo 80 端口节点 (1/0) [${ARGO_PLAIN_80}]: " v
            [[ "$v" =~ ^[01]$ ]] && ARGO_PLAIN_80="$v"
            generate_all_configs
            ;;
        5)
            echo "说明：无 Argo 时可将自有域名 CDN 优选 IP 填在此处（输入 clear 清空）"
            read -rp "输入 CDN 优选 IP/域名（逗号分隔）: " ips
            if [[ "$ips" == "clear" ]]; then
                VMESS_CDN_IPS=""; VMESS_CDN_HOST=""
            else
                read -rp "输入接入 Cloudflare 的域名 Host [${ACME_DOMAIN}]: " chost
                VMESS_CDN_IPS="$ips"
                VMESS_CDN_HOST="${chost:-$ACME_DOMAIN}"
            fi
            generate_all_configs && check_and_reload_sb
            ;;
        6)
            stop_argo
            generate_all_configs && check_and_reload_sb
            log_info "已关闭 Argo 隧道"
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_sj_advanced() {
    load_settings
    log_title "SJ1/SJ2 同款进阶加速、中转与干净出口"
    echo "当前: 端口跳跃=${ENABLE_PORT_HOP} (Hy2:${HY2_HOP_RANGE} / Obfs:${HY2_OBFS_HOP_RANGE} / TUIC:${TUIC_HOP_RANGE})"
    echo "      Hy2 Brutal=${HY2_UP_MBPS}/${HY2_DOWN_MBPS}M | 中转=${RELAY_IP:-关}(${RELAY_SUFFIX}) | 干净出口=${EGRESS_BIND_IP:-关}"
    echo "1. 开关 / 修改 UDP 多端口跳跃范围（NAT 小鸡可在此关闭）"
    echo "2. 修改 Hysteria2 Brutal 上下行带宽（设 0 关闭）"
    echo "3. 配置中转副本节点（如春川 NLB IP + 后缀 -kr，输入 clear 关闭）"
    echo "4. 配置干净出口 IP 绑定（需 VPS 已有副内网 IP，如 10.0.0.x，输入 clear 关闭）"
    echo "5. 一键重新应用内核调优（BBR+64MB缓冲）与 MTU 1500 检查"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1)
            read -rp "启用 UDP 多端口跳跃 (1/0) [${ENABLE_PORT_HOP}]: " v
            [[ "$v" =~ ^[01]$ ]] && ENABLE_PORT_HOP="$v"
            if [[ "$ENABLE_PORT_HOP" == "1" ]]; then
                if ! can_use_iptables_nat; then
                    log_err "当前系统不支持 iptables NAT，无法开启端口跳跃"
                    ENABLE_PORT_HOP="0"
                else
                    read -rp "Hy2 跳跃端口段 [${HY2_HOP_RANGE}]: " r
                    [[ -n "$r" ]] && { is_valid_port_range "$r" && HY2_HOP_RANGE="$r" || { log_err "范围格式错误，例: 49000:50999"; return 1; }; }
                    read -rp "Hy2-obfs 跳跃端口段 [${HY2_OBFS_HOP_RANGE}]: " r
                    [[ -n "$r" ]] && { is_valid_port_range "$r" && HY2_OBFS_HOP_RANGE="$r" || { log_err "范围格式错误"; return 1; }; }
                    read -rp "TUIC 跳跃端口段 [${TUIC_HOP_RANGE}]: " r
                    [[ -n "$r" ]] && { is_valid_port_range "$r" && TUIC_HOP_RANGE="$r" || { log_err "范围格式错误"; return 1; }; }
                fi
            fi
            generate_all_configs && write_and_apply_net_rules
            log_info "端口跳跃规则与客户端配置已更新"
            ;;
        2)
            read -rp "客户端声明上行 Mbps [${HY2_UP_MBPS}]: " u
            read -rp "客户端声明下行 Mbps [${HY2_DOWN_MBPS}]: " d
            [[ "$u" =~ ^[0-9]+$ ]] && HY2_UP_MBPS="$u"
            [[ "$d" =~ ^[0-9]+$ ]] && HY2_DOWN_MBPS="$d"
            generate_all_configs
            log_info "Hy2 Brutal 带宽已更新为 ${HY2_UP_MBPS}/${HY2_DOWN_MBPS} Mbps"
            ;;
        3)
            read -rp "输入中转入口 IP/域名（输入 clear 关闭） [${RELAY_IP}]: " rip
            if [[ "$rip" == "clear" ]]; then
                RELAY_IP=""
            elif [[ -n "$rip" ]]; then
                read -rp "中转节点名称后缀 [${RELAY_SUFFIX}]: " rsuf
                RELAY_IP="$rip"
                [[ -n "$rsuf" ]] && RELAY_SUFFIX="$rsuf"
            fi
            generate_all_configs
            log_info "中转节点配置已更新"
            ;;
        4)
            echo "当前本机网卡 IPv4 列表:"
            ip -4 -o addr show scope global 2>/dev/null | awk '{print "  " $2 ": " $4}' || true
            read -rp "输入要绑定的副内网 IPv4（如 10.0.0.66，输入 clear 关闭）: " eip
            if [[ "$eip" == "clear" ]]; then
                EGRESS_BIND_IP=""
            elif [[ -n "$eip" ]]; then
                read -rp "强制出口仅走 IPv4 防止泄露 IPv6 (1/0) [${EGRESS_IPV4_ONLY}]: " v4o
                read -rp "在防火墙拦截指向该出口 IP 的外部扫描 (1/0) [${EGRESS_DROP_IN}]: " drp
                EGRESS_BIND_IP="$eip"
                [[ "$v4o" =~ ^[01]$ ]] && EGRESS_IPV4_ONLY="$v4o"
                [[ "$drp" =~ ^[01]$ ]] && EGRESS_DROP_IN="$drp"
            fi
            generate_all_configs && write_and_apply_net_rules && check_and_reload_sb
            ;;
        5)
            optimize_kernel
            optimize_mtu
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_routing() {
    load_settings
    log_title "分流、WARP 与阻断设置"
    echo "当前: 出站解析=${IP_PREFERENCE} | WARP=$([[ "$WARP_ENABLE" == "1" ]] && echo "开启(${WARP_MODE})" || echo "关闭")"
    echo "1. 切换出站 IP 优先级（prefer_ipv4 / prefer_ipv6 / ipv4_only / ipv6_only）"
    echo "2. 一键自动注册官方免费 Cloudflare WARP 并启用分流（纯 Python，无闭源程序）"
    echo "3. 手动填入自有 WARP WireGuard 参数"
    echo "4. 修改 WARP 分流域名后缀（当前: ${WARP_DOMAINS}）"
    echo "5. 关闭 WARP 分流"
    echo "6. 设置服务端阻断域名后缀（当前: ${BLOCK_DOMAINS:-无}）"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1)
            echo "1=prefer_ipv4  2=prefer_ipv6  3=ipv4_only  4=ipv6_only"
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
        2) register_warp_free ;;
        3)
            read -rp "WARP PrivateKey (Base64): " w_pk
            if [[ -z "$w_pk" ]]; then log_err "PrivateKey 不能为空"; return 1; fi
            read -rp "WARP IPv4 内网地址 [默认 172.16.0.2/32]: " w_v4
            read -rp "WARP IPv6 内网地址（可留空）: " w_v6
            read -rp "WARP Reserved 3字节（默认 0,0,0）: " w_res
            read -rp "分流模式: 1=仅指定域名(默认) 2=全局 [1/2]: " w_m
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
            read -rp "输入阻断域名后缀（逗号分隔，输入 clear 清空）: " bdoms
            [[ "$bdoms" == "clear" ]] && BLOCK_DOMAINS="" || BLOCK_DOMAINS="$bdoms"
            generate_all_configs && check_and_reload_sb
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_sub() {
    load_settings
    log_title "本地通用订阅服务（当前端口: ${SUB_PORT} | Clash/Loon/Sing-box 自适应）"
    local mode_tip="HTTP"
    [[ "$CERT_MODE" == "acme" && -n "$ACME_DOMAIN" && -f "${CERT_DIR}/cert.pem" ]] && mode_tip="HTTPS (${ACME_DOMAIN})"
    echo -e "当前状态: $([[ "$SUB_ENABLE" == "1" ]] && echo -e "${GREEN}已开启 (端口 ${SUB_PORT}, ${mode_tip})${NC}" || echo -e "${YELLOW}已关闭 (预设端口 ${SUB_PORT})${NC}")"
    echo "1. 开启 / 重启本地通用订阅服务"
    echo "2. 查看订阅地址"
    echo "3. 修改订阅端口（保留原 Token，当前: ${SUB_PORT}）"
    echo "4. 轮换安全 Token 与端口（链接会变化）"
    echo "5. 刷新配置与订阅（同步最新改动）"
    echo "6. 关闭本地通用订阅服务"
    echo "0. 返回主菜单"
    read -rp "请选择: " ch
    case "$ch" in
        1) enable_sub_service ;;
        2) show_sub_urls ;;
        3)
            read -rp "新订阅端口 [当前 ${SUB_PORT}]: " np
            [[ -z "$np" ]] && return 0
            is_valid_port "$np" || { log_err "端口无效"; return 1; }
            SUB_PORT="$np"
            save_settings
            [[ "$SUB_ENABLE" == "1" ]] && enable_sub_service || log_info "订阅端口已改为 ${SUB_PORT}（当前未开启订阅服务）"
            ;;
        4)
            read -rp "新订阅端口 [回车随机]: " np
            if [[ -n "$np" ]]; then
                is_valid_port "$np" || { log_err "端口无效"; return 1; }
                SUB_PORT="$np"
            else
                SUB_PORT="$(random_port "${PORT_VLESS},${PORT_VMESS},${PORT_ANYTLS}")"
            fi
            SUB_TOKEN="$(random_str 24)"
            save_settings
            [[ "$SUB_ENABLE" == "1" ]] && enable_sub_service || log_info "已更新 Token 与端口"
            ;;
        5) refresh_sub_and_config ;;
        6) disable_sub_service ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

menu_service_and_update() {
    log_title "服务管理、内核切换与脚本更新"
    echo "1. 启动 sing-box"
    echo "2. 停止 sing-box"
    echo "3. 重启 sing-box"
    echo "4. 校验配置文件语法 (sing-box check)"
    echo "5. 查看实时日志（Ctrl+C 退出）"
    echo "6. 更新 sing-box 至官方最新稳定版"
    echo "7. 切换 / 回退 sing-box 至指定版本（如 1.14.2）"
    echo "8. 从 GitHub 更新本脚本 (yx)"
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
                journalctl -u "$SERVICE_SB" -f -n 50 --no-pager || true
            else
                log_info "OpenRC 环境请查看 /var/log/messages 或手动调试: ${SB_BIN} run -c ${CONFIG_FILE}"
            fi
            ;;
        6)
            install_sing_box "latest" && [[ -f "$CONFIG_FILE" ]] && check_and_reload_sb
            ;;
        7)
            read -rp "请输入目标版本号（如 1.14.2）: " ver
            [[ -n "$ver" ]] && install_sing_box "$ver" && [[ -f "$CONFIG_FILE" ]] && check_and_reload_sb
            ;;
        8)
            local tmp_self
            tmp_self="$(mktemp)"
            if curl -fsSL --max-time 20 "$REPO_RAW_URL" -o "$tmp_self" && bash -n "$tmp_self"; then
                install -m 755 "$tmp_self" "$SELF_BIN"
                rm -f "$tmp_self"
                log_info "脚本已更新至最新版，请重新输入 yx 运行"
            else
                rm -f "$tmp_self"
                log_err "脚本下载或语法校验失败，已保留原版本"
            fi
            ;;
        0) return 0 ;;
        *) log_warn "无效选项" ;;
    esac
}

uninstall_all() {
    require_root
    read -rp "确认彻底卸载 Yx、sing-box、Argo、防火墙规则、本地订阅服务及全部配置？[y/N]: " ans
    [[ "${ans,,}" != "y" ]] && { log_info "已取消卸载"; return 0; }

    [[ -x "$NET_APPLY_SH" ]] && bash "$NET_APPLY_SH" "$SETTINGS_FILE" remove || true

    detect_os
    for svc in "$SERVICE_SB" "$SERVICE_ARGO" "$SERVICE_SUB" "$SERVICE_NET"; do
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
    rm -f "$SB_BIN" "$CF_BIN" "$SELF_BIN" /etc/sysctl.d/98-mysb-tune.conf /etc/sysctl.d/99-mysb-bbr.conf
    rm -f /etc/systemd/network/10-netplan-*.network.d/mysb-mtu1500.conf 2>/dev/null || true
    log_info "Yx 卸载已完成，所有相关文件、服务及防火墙规则已清除。"
}

# ==============================================================================
# 本地无侵入自检模式（--self-test，无需 root，全面验证生成器和订阅服务）
# ==============================================================================

run_self_test() {
    local td
    td="$(mktemp -d)"
    trap 'rm -rf "${td:-}"' EXIT
    WORK_DIR="$td"
    CERT_DIR="${td}/cert"
    SETTINGS_FILE="${td}/settings.env"
    CONFIG_FILE="${td}/config.json"
    NODES_FILE="${td}/nodes.txt"
    SUB_FILE="${td}/sub.txt"
    CLASH_FILE="${td}/clash.yaml"
    LOON_FILE="${td}/loon.conf"
    CLIENT_SB_FILE="${td}/client-singbox.json"
    SUB_SERVER_PY="${td}/sub_server.py"

    init_default_settings
    NODE_REGION="HK"
    NODE_SUFFIX="Yx"
    NODE_PREFIX="HK"
    SERVER_IP="203.0.113.10"
    SERVER_IPV6="2001:db8::10"
    ENABLE_V6_NODES="1"
    ENABLE_PORT_HOP="1"
    ENABLE_HY2_OBFS="1"
    RELAY_IP="198.51.100.20"
    RELAY_SUFFIX="-kr"
    EGRESS_BIND_IP="10.0.0.66"
    EGRESS_IPV4_ONLY="1"
    REALITY_PRIV="test_priv_key_abc"
    REALITY_PUB="test_pub_key_xyz"
    WARP_ENABLE="1"
    WARP_PRIVKEY="test_warp_privkey="
    WARP_RESERVED="bad_val"
    WARP_MODE="domains"
    ARGO_MODE="fixed"
    ARGO_DOMAIN="argo.example.com"
    ARGO_CF_IPS="104.16.0.1,104.17.0.2"
    ARGO_PLAIN_80="1"

    generate_all_configs
    write_sub_server_py

    python3 - "$td" "$SUB_TOKEN" <<'PY'
import base64, json, os, socket, subprocess, sys, time, urllib.request, urllib.error

td, tok = sys.argv[1], sys.argv[2]

with open(os.path.join(td, "config.json"), encoding="utf-8") as f:
    srv = json.load(f)
assert len(srv["inbounds"]) == 6, f"expected 6 inbounds (5 + hy2-obfs), got {len(srv['inbounds'])}"
tags = {i["tag"] for i in srv["inbounds"]}
assert {"vless-reality-in", "vmess-ws-in", "hy2-in", "hy2-obfs-in", "tuic-in", "anytls-in"} == tags
assert srv["outbounds"][0]["inet4_bind_address"] == "10.0.0.66"
assert srv["route"]["rules"][0] == {"action": "sniff"}
assert srv["route"]["rules"][1] == {"action": "resolve", "strategy": "ipv4_only"}
assert srv["endpoints"][0]["peers"][0]["reserved"] == [0, 0, 0]

with open(os.path.join(td, "client-singbox.json"), encoding="utf-8") as f:
    cli = json.load(f)
in_types = {i["type"] for i in cli["inbounds"]}
assert {"tun", "mixed"} == in_types, in_types
assert any(rs["tag"] == "geoip-cn" for rs in cli["route"]["rule_set"])
hy2_out = next(o for o in cli["outbounds"] if o.get("tag") == "HK02-Yx")
assert hy2_out["up_mbps"] == 30 and hy2_out["down_mbps"] == 200 and hy2_out["server_ports"] == ["49000:50999"]
obfs_out = next(o for o in cli["outbounds"] if o.get("tag") == "HK03-Yx")
assert obfs_out["obfs"]["type"] == "salamander"

with open(os.path.join(td, "nodes.txt"), encoding="utf-8") as f:
    lines = [l.strip() for l in f if l.strip()]
# 5 direct (vless,hy2,hy2-obfs,tuic,anytls) * 3 (main, -v6, -kr) = 15 + 4 argo (2 ips * 443+80) = 19
assert len(lines) == 19, f"expected 19 links, got {len(lines)}"
assert any("mport=49000-50999" in l and "upmbps=30" in l for l in lines)
assert any("-v6" in l for l in lines) and any("-kr" in l for l in lines)

with open(os.path.join(td, "sub.txt"), encoding="utf-8") as f:
    decoded = base64.b64decode(f.read().strip()).decode("utf-8")
assert decoded.strip() == "\n".join(lines)

with open(os.path.join(td, "clash.yaml"), encoding="utf-8") as f:
    cy = f.read()
for marker in ('ports: "49000-50999"', 'down: "200 Mbps"', 'obfs: "salamander"', 'name: "HK01-Yx"', 'name: "HK07-Yx-Argo80"', 'name: "HK01-Yx-v6"', 'name: "HK03-Yx-kr"'):
    assert marker in cy, f"missing {marker} in clash.yaml"

with open(os.path.join(td, "loon.conf"), encoding="utf-8") as f:
    lc = f.read()
assert "download-bandwidth=200" in lc and "salamander-password=" in lc and "HK01-Yx = VLESS," in lc

# Live test sub_server.py: GET/HEAD/UA-routing/404
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
port = s.getsockname()[1]
s.close()

env = os.environ.copy()
env.update({"SUB_WORK_DIR": td, "SUB_PORT": str(port), "SUB_TOKEN": tok, "SUB_CERT_PEM": "", "SUB_KEY_PEM": ""})
proc = subprocess.Popen([sys.executable, os.path.join(td, "sub_server.py")], env=env)
try:
    time.sleep(0.6)
    req = urllib.request.Request(f"http://127.0.0.1:{port}/sub/{tok}", headers={"User-Agent": "ClashMeta/1.19"})
    with urllib.request.urlopen(req, timeout=5) as r:
        assert r.status == 200 and "text/yaml" in r.headers["Content-Type"]
    req_h = urllib.request.Request(f"http://127.0.0.1:{port}/sub/{tok}", method="HEAD", headers={"User-Agent": "Loon/3.2"})
    with urllib.request.urlopen(req_h, timeout=5) as r:
        assert r.status == 200 and r.read() == b""
    try:
        urllib.request.urlopen(f"http://127.0.0.1:{port}/sub/wrongtoken", timeout=5)
        raise AssertionError("expected 404")
    except urllib.error.HTTPError as e:
        assert e.code == 404
finally:
    proc.terminate()
    proc.wait(timeout=5)

print("YX_SELF_TEST_OK: 6 inbounds, 19 nodes (HK01-Yx..HK09-Yx-Argo80 / -v6 / -kr), Hy2-obfs/port-hop/Brutal, clean egress, WARP, Sing-box TUN+CN, Clash/Loon/sub_server GET+HEAD+404 verified.")
PY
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
        echo -e "\n${CYAN}${BOLD}==========================================================${NC}"
        echo -e "${CYAN}${BOLD}  Yx 全能安全版 Sing-box 管理面板 v${VERSION}${NC}"
        echo -e "${CYAN}${BOLD}==========================================================${NC}"
        echo -e "内核: ${YELLOW}${sb_ver}${NC} | Sing-box: $(service_status_text "$SERVICE_SB") | Argo: $(service_status_text "$SERVICE_ARGO") | 订阅: $(service_status_text "$SERVICE_SUB")"
        echo "----------------------------------------------------------"
        echo " 1. 一键安装 / 重装全能版（自动启用 BBR/缓冲/跳跃/混淆/双栈）"
        echo " 2. 查看节点链接、离线配置路径与二维码"
        echo " 3. 修改配置（端口 / 凭据 / SNI / 地区命名 / 协议开关 / -v6）"
        echo " 4. 证书管理（自签 ↔ ACME HTTP-01 / Cloudflare & DuckDNS DNS-01）"
        echo " 5. Argo 隧道与 CDN 优选（443+80 双节点 / 临时隧道自愈 / 优选 IP）"
        echo " 6. 进阶加速与架构（端口跳跃 / Hy2带宽 / 中转副本 / 干净出口 / MTU）"
        echo " 7. 分流与 WARP（一键自动注册 WARP / IPv4-v6 优先 / 阻断域名）"
        echo " 8. 本地通用订阅服务（真双栈非阻塞 HTTPS + Clash/Loon/Sing-box）"
        echo " 9. 刷新配置与订阅（同步最新改动并重载服务）"
        echo "10. 服务管理、内核版本切换与脚本更新"
        echo "11. 彻底卸载清理"
        echo " 0. 退出"
        echo "----------------------------------------------------------"
        read -rp "请输入选项 [0-11]: " choice
        case "$choice" in
            1) quick_install || true ;;
            2) show_nodes || true ;;
            3) menu_modify_config || true ;;
            4) menu_cert || true ;;
            5) menu_argo || true ;;
            6) menu_sj_advanced || true ;;
            7) menu_routing || true ;;
            8) menu_sub || true ;;
            9) refresh_sub_and_config || true ;;
            10) menu_service_and_update || true ;;
            11) uninstall_all; exit 0 ;;
            0) exit 0 ;;
            *) log_warn "无效选项，请输入 0-11" ;;
        esac
    done
}

case "${1:-}" in
    --self-test)        run_self_test ;;
    --install)          quick_install ;;
    --nodes)            require_root; show_nodes ;;
    --refresh)          refresh_sub_and_config ;;
    --sync-argo-domain) sync_argo_domain_internal "${2:-}" ;;
    *)                  main_menu ;;
esac
