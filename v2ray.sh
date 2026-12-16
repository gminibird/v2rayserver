#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# v2rayserver - AWS Lightsail + Cloudflare CDN + Caddy 2 + Xray-core
# ==============================================================================

resolve_script_dir() {
  local src="${BASH_SOURCE[0]}"
  while [ -L "$src" ]; do
    local dir
    dir="$(cd -P "$(dirname "$src")" && pwd)"
    src="$(readlink "$src")"
    [[ "$src" != /* ]] && src="$dir/$src"
  done
  cd -P "$(dirname "$src")" && pwd
}

PROJECT_DIR="$(resolve_script_dir)"
ENV_FILE="$PROJECT_DIR/.env"
GENERATED_DIR="$PROJECT_DIR/generated"
GENERATED_SITE_DIR="$GENERATED_DIR/site"
OUTPUT_DIR="$PROJECT_DIR/output"
CLIENT_INFO_FILE="$OUTPUT_DIR/client-info.txt"

XRAY_BIN="/usr/local/bin/xray"
CADDY_BIN="/usr/local/bin/caddy"
GLOBAL_CMD="/usr/local/bin/v2rayserver"
SYSTEMD_DIR="/etc/systemd/system"
XRAY_SERVICE="v2rayserver-xray.service"
CADDY_SERVICE="v2rayserver-caddy.service"

# Colors (disabled if stdout is not a tty)
if [ -t 1 ]; then
  C_RED='\033[0;31m'
  C_GREEN='\033[0;32m'
  C_YELLOW='\033[0;33m'
  C_BLUE='\033[0;34m'
  C_CYAN='\033[0;36m'
  C_BOLD='\033[1m'
  C_RESET='\033[0m'
else
  C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN='' C_BOLD='' C_RESET=''
fi

log_info()  { printf "${C_BLUE}[INFO]${C_RESET} %s\n" "$*"; }
log_ok()    { printf "${C_GREEN}[OK]${C_RESET} %s\n" "$*"; }
log_warn()  { printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$*"; }
log_error() { printf "${C_RED}[ERROR]${C_RESET} %s\n" "$*" >&2; }
die()       { log_error "$*"; exit 1; }

require_root() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    die "请使用 root 或 sudo 运行此命令（例如：sudo $0 $*）"
  fi
}

require_linux_systemd() {
  if [ "$(uname -s)" != "Linux" ]; then
    die "服务安装与启动仅支持 Linux 服务器（本地测试请使用 ./v2ray.sh render 或 ./v2ray.sh info）"
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    die "当前系统未检测到 systemd，无法管理后台服务"
  fi
}

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64)   printf "amd64" ;;
    aarch64|arm64)  printf "arm64" ;;
    *)              die "暂不支持的 CPU 架构: $machine" ;;
  esac
}

# ------------------------------------------------------------------------------
# Utilities: UUID, random path, urlencode, base64, JSON escape
# ------------------------------------------------------------------------------

generate_uuid() {
  if [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
    return
  fi
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr '[:upper:]' '[:lower:]'
    return
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import uuid; print(uuid.uuid4())'
    return
  fi
  # Pure fallback via /dev/urandom + od
  local hex
  hex="$(od -x /dev/urandom 2>/dev/null | head -n 1 | awk '{OFS=""; print $2,$3,$4,$5,$6,$7,$8,$9}')"
  printf '%s-%s-4%s-a%s-%s\n' \
    "${hex:0:8}" "${hex:8:4}" "${hex:13:3}" "${hex:17:3}" "${hex:20:12}"
}

generate_random_token() {
  local len="${1:-10}"
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "$(( (len + 1) / 2 ))" | cut -c1-"$len"
    return
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "import secrets; print(secrets.token_hex($(( (len + 1) / 2 )))[:$len])"
    return
  fi
  LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c "$len"
}

urlencode() {
  local raw="$1"
  local i char hex out=""
  local LC_ALL=C
  for (( i = 0; i < ${#raw}; i++ )); do
    char="${raw:i:1}"
    case "$char" in
      [a-zA-Z0-9.~_-]) out+="$char" ;;
      *)
        printf -v hex '%%%02X' "'$char"
        out+="$hex"
        ;;
    esac
  done
  printf '%s' "$out"
}

base64_oneline() {
  base64 | tr -d '\r\n'
}

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

# ------------------------------------------------------------------------------
# Configuration (.env) load / defaults / validation / save
# ------------------------------------------------------------------------------

DOMAIN=""
PROTOCOL="vless-ws"
TLS_MODE="auto"
UUID=""
WS_PATH=""
GRPC_SERVICE=""
HEALTH_PATH="/healthz"
CLIENT_HOST=""
NODE_REMARK=""
WS_EARLY_DATA="0"
ACME_EMAIL=""
CF_API_TOKEN=""
ORIGIN_CERT_FILE="certs/origin.pem"
ORIGIN_KEY_FILE="certs/origin.key"
INTERNAL_PORT="10000"

load_env() {
  if [ -f "$ENV_FILE" ]; then
    # shellcheck disable=SC1090
    source "$ENV_FILE"
  fi
}

ensure_defaults() {
  PROTOCOL="${PROTOCOL:-vless-ws}"
  TLS_MODE="${TLS_MODE:-auto}"
  HEALTH_PATH="${HEALTH_PATH:-/healthz}"
  WS_EARLY_DATA="${WS_EARLY_DATA:-0}"
  ORIGIN_CERT_FILE="${ORIGIN_CERT_FILE:-certs/origin.pem}"
  ORIGIN_KEY_FILE="${ORIGIN_KEY_FILE:-certs/origin.key}"
  INTERNAL_PORT="${INTERNAL_PORT:-10000}"

  if [ -z "${UUID:-}" ]; then
    UUID="$(generate_uuid)"
  fi
  if [ -z "${WS_PATH:-}" ]; then
    WS_PATH="/ws-$(generate_random_token 10)"
  fi
  if [ -z "${GRPC_SERVICE:-}" ]; then
    GRPC_SERVICE="grpc-$(generate_random_token 10)"
  fi
}

validate_config() {
  if [ -z "${DOMAIN:-}" ]; then
    die "请提供域名，例如：--domain proxy.example.com"
  fi
  if ! [[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]; then
    die "域名格式无效: $DOMAIN（请不要带 https:// 或路径）"
  fi

  case "$PROTOCOL" in
    vless-ws|vmess-ws|vless-grpc|trojan-ws) ;;
    *) die "不支持的协议: $PROTOCOL（可选: vless-ws, vmess-ws, vless-grpc, trojan-ws）" ;;
  esac

  case "$TLS_MODE" in
    auto|origin|cf-dns) ;;
    *) die "不支持的 TLS 模式: $TLS_MODE（可选: auto, origin, cf-dns）" ;;
  esac

  if [[ "$WS_PATH" != /* ]] || [[ "$WS_PATH" =~ [[:space:]] ]]; then
    die "WS_PATH 必须以 / 开头且不能包含空白字符: $WS_PATH"
  fi
  if [[ "$HEALTH_PATH" != /* ]] || [[ "$HEALTH_PATH" =~ [[:space:]] ]]; then
    die "HEALTH_PATH 必须以 / 开头且不能包含空白字符: $HEALTH_PATH"
  fi
  if [ "$HEALTH_PATH" = "$WS_PATH" ]; then
    die "HEALTH_PATH 不能与 WS_PATH 相同"
  fi
  if [[ ! "$GRPC_SERVICE" =~ ^[A-Za-z0-9._-]+$ ]]; then
    die "GRPC_SERVICE 只能包含字母、数字、点、下划线和连字符: $GRPC_SERVICE"
  fi
  if ! [[ "$INTERNAL_PORT" =~ ^[0-9]+$ ]] || [ "$INTERNAL_PORT" -lt 1024 ] || [ "$INTERNAL_PORT" -gt 65535 ]; then
    die "INTERNAL_PORT 必须在 1024-65535 之间: $INTERNAL_PORT"
  fi
  if ! [[ "$WS_EARLY_DATA" =~ ^[0-9]+$ ]]; then
    die "WS_EARLY_DATA 必须是非负整数: $WS_EARLY_DATA"
  fi
}

resolve_cert_path() {
  local p="$1"
  if [[ "$p" == /* ]]; then
    printf '%s' "$p"
  else
    printf '%s/%s' "$PROJECT_DIR" "$p"
  fi
}

validate_tls_requirements() {
  if [ "$TLS_MODE" = "origin" ]; then
    local cert_abs key_abs
    cert_abs="$(resolve_cert_path "$ORIGIN_CERT_FILE")"
    key_abs="$(resolve_cert_path "$ORIGIN_KEY_FILE")"
    if [ ! -f "$cert_abs" ] || [ ! -f "$key_abs" ]; then
      die "TLS_MODE=origin 需要 Cloudflare 源站证书文件：
  证书: $cert_abs
  私钥: $key_abs
请在 Cloudflare 控制台 (SSL/TLS -> Origin Server -> Create Certificate) 生成并保存上述两个文件。"
    fi
  elif [ "$TLS_MODE" = "cf-dns" ]; then
    if [ -z "${CF_API_TOKEN:-}" ]; then
      die "TLS_MODE=cf-dns 需要设置 Cloudflare API Token（通过 --cf-token 或 .env 中的 CF_API_TOKEN）"
    fi
  fi
}

save_env() {
  local tmp_file
  tmp_file="$(mktemp)"
  cat >"$tmp_file" <<EOF
# Auto-managed by v2ray.sh
DOMAIN=$(printf '%q' "$DOMAIN")
PROTOCOL=$(printf '%q' "$PROTOCOL")
TLS_MODE=$(printf '%q' "$TLS_MODE")
UUID=$(printf '%q' "$UUID")
WS_PATH=$(printf '%q' "$WS_PATH")
GRPC_SERVICE=$(printf '%q' "$GRPC_SERVICE")
HEALTH_PATH=$(printf '%q' "$HEALTH_PATH")
CLIENT_HOST=$(printf '%q' "$CLIENT_HOST")
NODE_REMARK=$(printf '%q' "$NODE_REMARK")
WS_EARLY_DATA=$(printf '%q' "$WS_EARLY_DATA")
ACME_EMAIL=$(printf '%q' "$ACME_EMAIL")
CF_API_TOKEN=$(printf '%q' "$CF_API_TOKEN")
ORIGIN_CERT_FILE=$(printf '%q' "$ORIGIN_CERT_FILE")
ORIGIN_KEY_FILE=$(printf '%q' "$ORIGIN_KEY_FILE")
INTERNAL_PORT=$(printf '%q' "$INTERNAL_PORT")
EOF
  chmod 600 "$tmp_file"
  mv "$tmp_file" "$ENV_FILE"
}

# ------------------------------------------------------------------------------
# Template Rendering
# ------------------------------------------------------------------------------

render_all() {
  mkdir -p "$GENERATED_DIR" "$GENERATED_SITE_DIR" "$OUTPUT_DIR"

  render_xray_config
  render_site_html
  render_caddyfile
  render_client_info
}

render_xray_config() {
  local tmpl="$PROJECT_DIR/templates/xray/${PROTOCOL}.json.tmpl"
  local out="$GENERATED_DIR/config.json"
  [ -f "$tmpl" ] || die "找不到 Xray 模板: $tmpl"

  local line
  : >"$out"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line//__INTERNAL_PORT__/$INTERNAL_PORT}"
    line="${line//__UUID__/$UUID}"
    line="${line//__WS_PATH__/$WS_PATH}"
    line="${line//__GRPC_SERVICE__/$GRPC_SERVICE}"
    printf '%s\n' "$line" >>"$out"
  done <"$tmpl"
  chmod 640 "$out"
}

render_site_html() {
  local tmpl="$PROJECT_DIR/site/index.html"
  local out="$GENERATED_SITE_DIR/index.html"
  [ -f "$tmpl" ] || die "找不到静态页面模板: $tmpl"

  local line
  : >"$out"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line//__HEALTH_PATH__/$HEALTH_PATH}"
    printf '%s\n' "$line" >>"$out"
  done <"$tmpl"
  chmod 644 "$out"
}

render_caddyfile() {
  local tmpl="$PROJECT_DIR/templates/Caddyfile.tmpl"
  local out="$GENERATED_DIR/Caddyfile"
  [ -f "$tmpl" ] || die "找不到 Caddyfile 模板: $tmpl"

  local cert_abs key_abs
  cert_abs="$(resolve_cert_path "$ORIGIN_CERT_FILE")"
  key_abs="$(resolve_cert_path "$ORIGIN_KEY_FILE")"

  local line
  : >"$out"
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$line" = "__GLOBAL_EMAIL_LINE__" ]; then
      if [ -n "${ACME_EMAIL:-}" ]; then
        printf '\temail %s\n' "$ACME_EMAIL" >>"$out"
      fi
      continue
    fi

    if [ "$line" = "__TLS_BLOCK__" ]; then
      case "$TLS_MODE" in
        auto)
          ;;
        origin)
          printf '\ttls %s %s\n\n' "$cert_abs" "$key_abs" >>"$out"
          ;;
        cf-dns)
          cat >>"$out" <<'EOF'
	tls {
		dns cloudflare {env.CF_API_TOKEN}
		resolvers 1.1.1.1 8.8.8.8
	}

EOF
          ;;
      esac
      continue
    fi

    if [ "$line" = "__PROXY_BLOCK__" ]; then
      if [ "$PROTOCOL" = "vless-grpc" ]; then
        cat >>"$out" <<EOF
	@proxy {
		path /${GRPC_SERVICE}/*
	}
	handle @proxy {
		reverse_proxy h2c://127.0.0.1:${INTERNAL_PORT} {
			flush_interval -1
		}
	}

EOF
      else
        cat >>"$out" <<EOF
	@proxy {
		path ${WS_PATH} ${WS_PATH}/*
	}
	handle @proxy {
		reverse_proxy 127.0.0.1:${INTERNAL_PORT} {
			flush_interval -1
		}
	}

EOF
      fi
      continue
    fi

    line="${line//__DOMAIN__/$DOMAIN}"
    line="${line//__HEALTH_PATH__/$HEALTH_PATH}"
    line="${line//__SITE_DIR__/$GENERATED_SITE_DIR}"
    printf '%s\n' "$line" >>"$out"
  done <"$tmpl"
  chmod 640 "$out"
}

render_systemd_units() {
  local tmpl_xray="$PROJECT_DIR/templates/systemd/${XRAY_SERVICE}.tmpl"
  local tmpl_caddy="$PROJECT_DIR/templates/systemd/${CADDY_SERVICE}.tmpl"
  local line

  : >"$SYSTEMD_DIR/$XRAY_SERVICE"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line//__PROJECT_DIR__/$PROJECT_DIR}"
    printf '%s\n' "$line" >>"$SYSTEMD_DIR/$XRAY_SERVICE"
  done <"$tmpl_xray"

  : >"$SYSTEMD_DIR/$CADDY_SERVICE"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line//__PROJECT_DIR__/$PROJECT_DIR}"
    printf '%s\n' "$line" >>"$SYSTEMD_DIR/$CADDY_SERVICE"
  done <"$tmpl_caddy"

  chmod 644 "$SYSTEMD_DIR/$XRAY_SERVICE" "$SYSTEMD_DIR/$CADDY_SERVICE"
  systemctl daemon-reload
}

# ------------------------------------------------------------------------------
# Client URL, Clash Meta YAML & QR Code
# ------------------------------------------------------------------------------

effective_client_host() {
  if [ -n "${CLIENT_HOST:-}" ]; then
    printf '%s' "$CLIENT_HOST"
  else
    printf '%s' "$DOMAIN"
  fi
}

effective_remark() {
  if [ -n "${NODE_REMARK:-}" ]; then
    printf '%s' "$NODE_REMARK"
  else
    printf '%s-%s' "$DOMAIN" "$PROTOCOL"
  fi
}

effective_ws_client_path() {
  if [ "${WS_EARLY_DATA:-0}" -gt 0 ]; then
    printf '%s?ed=%s' "$WS_PATH" "$WS_EARLY_DATA"
  else
    printf '%s' "$WS_PATH"
  fi
}

build_share_url() {
  local host remark enc_remark
  host="$(effective_client_host)"
  remark="$(effective_remark)"
  enc_remark="$(urlencode "$remark")"

  case "$PROTOCOL" in
    vless-ws)
      local ws_path_client enc_path
      ws_path_client="$(effective_ws_client_path)"
      enc_path="$(urlencode "$ws_path_client")"
      printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s&fp=chrome&type=ws&host=%s&path=%s#%s' \
        "$UUID" "$host" "$DOMAIN" "$DOMAIN" "$enc_path" "$enc_remark"
      ;;
    vmess-ws)
      local ws_path_client json b64
      ws_path_client="$(effective_ws_client_path)"
      json="$(printf '{"v":"2","ps":"%s","add":"%s","port":"443","id":"%s","aid":"0","scy":"auto","net":"ws","type":"none","host":"%s","path":"%s","tls":"tls","sni":"%s","alpn":"","fp":"chrome"}' \
        "$(json_escape "$remark")" \
        "$(json_escape "$host")" \
        "$(json_escape "$UUID")" \
        "$(json_escape "$DOMAIN")" \
        "$(json_escape "$ws_path_client")" \
        "$(json_escape "$DOMAIN")")"
      b64="$(printf '%s' "$json" | base64_oneline)"
      printf 'vmess://%s' "$b64"
      ;;
    vless-grpc)
      local enc_service
      enc_service="$(urlencode "$GRPC_SERVICE")"
      printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s&fp=chrome&type=grpc&serviceName=%s&mode=gun#%s' \
        "$UUID" "$host" "$DOMAIN" "$enc_service" "$enc_remark"
      ;;
    trojan-ws)
      local ws_path_client enc_path
      ws_path_client="$(effective_ws_client_path)"
      enc_path="$(urlencode "$ws_path_client")"
      printf 'trojan://%s@%s:443?security=tls&sni=%s&fp=chrome&type=ws&host=%s&path=%s#%s' \
        "$UUID" "$host" "$DOMAIN" "$DOMAIN" "$enc_path" "$enc_remark"
      ;;
  esac
}

build_clash_yaml() {
  local host remark ws_path_client
  host="$(effective_client_host)"
  remark="$(effective_remark)"
  ws_path_client="$(effective_ws_client_path)"

  case "$PROTOCOL" in
    vless-ws)
      cat <<EOF
- name: "${remark}"
  type: vless
  server: ${host}
  port: 443
  uuid: ${UUID}
  tls: true
  udp: true
  servername: ${DOMAIN}
  client-fingerprint: chrome
  network: ws
  ws-opts:
    path: "${ws_path_client}"
    headers:
      Host: ${DOMAIN}
EOF
      ;;
    vmess-ws)
      cat <<EOF
- name: "${remark}"
  type: vmess
  server: ${host}
  port: 443
  uuid: ${UUID}
  alterId: 0
  cipher: auto
  tls: true
  udp: true
  servername: ${DOMAIN}
  client-fingerprint: chrome
  network: ws
  ws-opts:
    path: "${ws_path_client}"
    headers:
      Host: ${DOMAIN}
EOF
      ;;
    vless-grpc)
      cat <<EOF
- name: "${remark}"
  type: vless
  server: ${host}
  port: 443
  uuid: ${UUID}
  tls: true
  udp: true
  servername: ${DOMAIN}
  client-fingerprint: chrome
  network: grpc
  grpc-opts:
    grpc-service-name: "${GRPC_SERVICE}"
EOF
      ;;
    trojan-ws)
      cat <<EOF
- name: "${remark}"
  type: trojan
  server: ${host}
  port: 443
  password: ${UUID}
  udp: true
  sni: ${DOMAIN}
  client-fingerprint: chrome
  network: ws
  ws-opts:
    path: "${ws_path_client}"
    headers:
      Host: ${DOMAIN}
EOF
      ;;
  esac
}

render_client_info() {
  local url host remark transport_detail
  url="$(build_share_url)"
  host="$(effective_client_host)"
  remark="$(effective_remark)"
  if [ "$PROTOCOL" = "vless-grpc" ]; then
    transport_detail="gRPC ServiceName: ${GRPC_SERVICE}"
  else
    transport_detail="WebSocket Path:   $(effective_ws_client_path)"
  fi

  cat >"$CLIENT_INFO_FILE" <<EOF
========================================================================
V2RayServer 客户端接入信息
========================================================================
域名 (Host/SNI):  ${DOMAIN}
连接地址 (Server): ${host}:443
协议 (Protocol):  ${PROTOCOL}
TLS 模式:         ${TLS_MODE}
UUID / 密码:      ${UUID}
${transport_detail}
状态检测页面:     https://${DOMAIN}/
健康检查接口:     https://${DOMAIN}${HEALTH_PATH}

------------------------------------------------------------------------
标准导入链接 (v2rayN / v2rayNG / Shadowrocket / Nekoray):
------------------------------------------------------------------------
${url}

------------------------------------------------------------------------
Clash Meta (Mihomo) 节点配置片段:
------------------------------------------------------------------------
$(build_clash_yaml)
EOF
  chmod 600 "$CLIENT_INFO_FILE"
}

print_qrcode() {
  local data="$1"
  if command -v qrencode >/dev/null 2>&1; then
    qrencode -t ANSIUTF8 -m 1 "$data"
    return 0
  fi
  if command -v python3 >/dev/null 2>&1 && python3 -c "import qrcode" >/dev/null 2>&1; then
    python3 - "$data" <<'PY'
import sys, qrcode
qr = qrcode.QRCode(border=1)
qr.add_data(sys.argv[1])
qr.make(fit=True)
qr.print_ascii(invert=True)
PY
    return 0
  fi
  log_warn "未安装 qrencode，跳过终端二维码渲染（可执行 apt/dnf install -y qrencode 后运行 v2rayserver info 查看二维码）"
  return 0
}

show_info() {
  load_env
  if [ -z "${DOMAIN:-}" ]; then
    die "尚未初始化配置，请先执行：sudo $0 up --domain your.domain.com"
  fi
  ensure_defaults
  validate_config
  mkdir -p "$OUTPUT_DIR"
  render_client_info

  local url host
  url="$(build_share_url)"
  host="$(effective_client_host)"

  printf "\n${C_BOLD}${C_GREEN}================ 客户端接入信息 ================${C_RESET}\n"
  printf "  域名 (Host/SNI) : %s\n" "$DOMAIN"
  printf "  连接地址        : %s:443\n" "$host"
  printf "  协议            : %s\n" "$PROTOCOL"
  printf "  TLS 模式        : %s\n" "$TLS_MODE"
  printf "  UUID / 密码     : %s\n" "$UUID"
  if [ "$PROTOCOL" = "vless-grpc" ]; then
    printf "  gRPC Service    : %s\n" "$GRPC_SERVICE"
  else
    printf "  WS Path         : %s\n" "$(effective_ws_client_path)"
  fi
  printf "  状态检测页      : https://%s/\n" "$DOMAIN"
  printf "  健康检查接口    : https://%s%s\n" "$DOMAIN" "$HEALTH_PATH"
  printf "\n${C_BOLD}${C_CYAN}分享链接（直接复制导入客户端）:${C_RESET}\n%s\n\n" "$url"

  printf "${C_BOLD}${C_CYAN}客户端扫码接入:${C_RESET}\n"
  print_qrcode "$url"

  printf "\n${C_BOLD}${C_CYAN}Cloudflare & AWS Lightsail 核对清单:${C_RESET}\n"
  printf "  1. Lightsail 防火墙: 已放行 TCP 80 与 TCP 443（可在控制台 Networking -> IPv4 Firewall 添加）\n"
  printf "  2. Cloudflare DNS : %s 的 A 记录指向本机公网 IP\n" "$DOMAIN"
  if [ "$TLS_MODE" = "auto" ]; then
    printf "  3. Cloudflare SSL : 选 Full（不要选 Flexible；首次签发后也可切 Full (strict)）\n"
  else
    printf "  3. Cloudflare SSL : 选 Full (strict)\n"
  fi
  if [ "$PROTOCOL" = "vless-grpc" ]; then
    printf "  4. Cloudflare Network: 已开启 gRPC\n"
  else
    printf "  4. Cloudflare Network: 已开启 WebSockets\n"
  fi
  printf "\n完整配置（含 Clash Meta YAML）已保存至: %s\n\n" "$CLIENT_INFO_FILE"
}

# ------------------------------------------------------------------------------
# System Dependencies & Binaries (Xray + Caddy)
# ------------------------------------------------------------------------------

install_system_deps() {
  local need_pkgs=()
  command -v curl >/dev/null 2>&1 || need_pkgs+=("curl")
  command -v unzip >/dev/null 2>&1 || need_pkgs+=("unzip")
  command -v tar >/dev/null 2>&1 || need_pkgs+=("tar")
  command -v qrencode >/dev/null 2>&1 || need_pkgs+=("qrencode")

  if [ "${#need_pkgs[@]}" -eq 0 ]; then
    return 0
  fi

  log_info "安装基础依赖: ${need_pkgs[*]}"
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need_pkgs[@]}" ca-certificates || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q "${need_pkgs[@]}" ca-certificates || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q "${need_pkgs[@]}" ca-certificates || true
  fi

  command -v curl >/dev/null 2>&1 || die "缺少 curl，请手动安装后重试"
  command -v unzip >/dev/null 2>&1 || die "缺少 unzip，请手动安装后重试"
}

install_xray() {
  local force="${1:-false}"
  if [ "$force" != "true" ] && [ -x "$XRAY_BIN" ]; then
    log_info "已检测到 Xray: $("$XRAY_BIN" version | head -n 1)"
    return 0
  fi

  local arch asset url tmp_dir
  arch="$(detect_arch)"
  case "$arch" in
    amd64) asset="Xray-linux-64.zip" ;;
    arm64) asset="Xray-linux-arm64-v8a.zip" ;;
  esac
  url="https://github.com/XTLS/Xray-core/releases/latest/download/${asset}"
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN

  log_info "下载官方 Xray-core (${arch})..."
  curl -fL --retry 3 --connect-timeout 15 -o "$tmp_dir/xray.zip" "$url" \
    || die "下载 Xray-core 失败: $url"

  unzip -qo "$tmp_dir/xray.zip" -d "$tmp_dir/unpack"
  [ -f "$tmp_dir/unpack/xray" ] || die "解压 Xray 压缩包后未找到 xray 可执行文件"

  install -m 755 "$tmp_dir/unpack/xray" "$XRAY_BIN"
  mkdir -p /usr/local/share/xray
  [ -f "$tmp_dir/unpack/geoip.dat" ] && install -m 644 "$tmp_dir/unpack/geoip.dat" /usr/local/share/xray/geoip.dat
  [ -f "$tmp_dir/unpack/geosite.dat" ] && install -m 644 "$tmp_dir/unpack/geosite.dat" /usr/local/share/xray/geosite.dat

  log_ok "Xray-core 安装完成: $("$XRAY_BIN" version | head -n 1)"
}

caddy_has_cf_dns() {
  [ -x "$CADDY_BIN" ] && "$CADDY_BIN" list-modules 2>/dev/null | grep -q 'dns\.providers\.cloudflare'
}

install_caddy() {
  local force="${1:-false}"
  local need_cf="false"
  [ "$TLS_MODE" = "cf-dns" ] && need_cf="true"

  if [ "$force" != "true" ] && [ -x "$CADDY_BIN" ]; then
    if [ "$need_cf" = "false" ] || caddy_has_cf_dns; then
      log_info "已检测到 Caddy: $("$CADDY_BIN" version)"
      return 0
    fi
    log_info "当前 Caddy 不含 Cloudflare DNS 模块，准备切换为带 cloudflare 模块的官方版本..."
  fi

  local arch url tmp_dir
  arch="$(detect_arch)"
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN

  if [ "$need_cf" = "true" ]; then
    url="https://caddyserver.com/api/download?os=linux&arch=${arch}&p=github.com/caddy-dns/cloudflare"
    log_info "下载含 Cloudflare DNS 模块的官方 Caddy (${arch})..."
    curl -fL --retry 3 --connect-timeout 20 -o "$tmp_dir/caddy" "$url" \
      || die "下载带 Cloudflare 模块的 Caddy 失败: $url"
    chmod 755 "$tmp_dir/caddy"
    if ! "$tmp_dir/caddy" list-modules 2>/dev/null | grep -q 'dns\.providers\.cloudflare'; then
      die "下载的 Caddy 二进制缺少 dns.providers.cloudflare 模块"
    fi
    install -m 755 "$tmp_dir/caddy" "$CADDY_BIN"
  else
    url="https://caddyserver.com/api/download?os=linux&arch=${arch}"
    log_info "下载官方 Caddy 2 (${arch})..."
    if curl -fL --retry 2 --connect-timeout 15 -o "$tmp_dir/caddy" "$url"; then
      chmod 755 "$tmp_dir/caddy"
      install -m 755 "$tmp_dir/caddy" "$CADDY_BIN"
    else
      log_warn "Caddy 官方下载 API 暂时不可用，回退到 GitHub Releases..."
      local tag gh_url
      tag="$(curl -fsSL https://api.github.com/repos/caddyserver/caddy/releases/latest \
        | grep -m1 '"tag_name"' | sed -E 's/.*"([^"]+)".*/\1/')"
      [ -n "$tag" ] || die "无法获取 Caddy 最新版本号"
      local ver="${tag#v}"
      gh_url="https://github.com/caddyserver/caddy/releases/download/${tag}/caddy_${ver}_linux_${arch}.tar.gz"
      curl -fL --retry 3 --connect-timeout 15 -o "$tmp_dir/caddy.tar.gz" "$gh_url" \
        || die "从 GitHub 下载 Caddy 失败: $gh_url"
      tar -xzf "$tmp_dir/caddy.tar.gz" -C "$tmp_dir" caddy
      install -m 755 "$tmp_dir/caddy" "$CADDY_BIN"
    fi
  fi

  mkdir -p /var/lib/v2rayserver/caddy /var/lib/v2rayserver/caddy-config
  log_ok "Caddy 安装完成: $("$CADDY_BIN" version)"
}

install_global_symlink() {
  ln -sf "$PROJECT_DIR/v2ray.sh" "$GLOBAL_CMD"
  chmod +x "$PROJECT_DIR/v2ray.sh"
}

# ------------------------------------------------------------------------------
# Lightsail Checks: Ports, Memory/Swap, Config Validation
# ------------------------------------------------------------------------------

check_ports() {
  if ! command -v ss >/dev/null 2>&1; then
    return 0
  fi

  local port proc
  for port in 80 443; do
    proc="$(ss -ltnp "sport = :${port}" 2>/dev/null | awk 'NR>1 {print $NF}' | head -n 1 || true)"
    if [ -n "$proc" ] && [[ "$proc" != *"caddy"* ]]; then
      die "端口 ${port} 已被其他进程占用: ${proc}。请先停止占用该端口的服务（如 nginx / apache2）后再重试。"
    fi
  done
}

check_lightsail_memory() {
  local setup_swap="${1:-false}"
  [ -r /proc/meminfo ] || return 0

  local mem_kb swap_kb mem_mb
  mem_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
  swap_kb="$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)"
  mem_mb="$(( mem_kb / 1024 ))"

  if [ "$mem_mb" -lt 1200 ] && [ "$swap_kb" -eq 0 ]; then
    if [ "$setup_swap" = "true" ]; then
      log_info "检测到低内存实例 (${mem_mb}MB) 且无 Swap，正在创建 1GB Swap..."
      if [ ! -f /swapfile ]; then
        fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null
        swapon /swapfile
        if ! grep -q '^/swapfile ' /etc/fstab; then
          echo '/swapfile none swap sw 0 0' >> /etc/fstab
        fi
        log_ok "1GB Swap 创建并启用完成"
      fi
    else
      log_warn "检测到 Lightsail 低内存实例 (${mem_mb}MB) 且未开启 Swap；如需防止系统升级时 OOM，可追加 --setup-swap"
    fi
  fi
}

validate_rendered_configs() {
  log_info "校验 Xray 与 Caddy 配置文件..."
  "$XRAY_BIN" run -test -c "$GENERATED_DIR/config.json" >/dev/null \
    || die "Xray 配置校验失败，请检查 $GENERATED_DIR/config.json"
  "$CADDY_BIN" validate --config "$GENERATED_DIR/Caddyfile" --adapter caddyfile >/dev/null \
    || die "Caddyfile 校验失败，请检查 $GENERATED_DIR/Caddyfile"
  log_ok "配置校验通过"
}

apply_and_start_services() {
  local prefer_reload="${1:-false}"

  validate_rendered_configs
  render_systemd_units

  systemctl enable "$XRAY_SERVICE" "$CADDY_SERVICE" >/dev/null 2>&1
  systemctl restart "$XRAY_SERVICE"

  if [ "$prefer_reload" = "true" ] && systemctl is-active --quiet "$CADDY_SERVICE"; then
    if ! systemctl reload "$CADDY_SERVICE" 2>/dev/null; then
      systemctl restart "$CADDY_SERVICE"
    fi
  else
    systemctl restart "$CADDY_SERVICE"
  fi

  sleep 1
  if ! systemctl is-active --quiet "$XRAY_SERVICE"; then
    journalctl -u "$XRAY_SERVICE" -n 20 --no-pager >&2 || true
    die "Xray 服务启动失败"
  fi
  if ! systemctl is-active --quiet "$CADDY_SERVICE"; then
    journalctl -u "$CADDY_SERVICE" -n 20 --no-pager >&2 || true
    die "Caddy 服务启动失败"
  fi
  log_ok "Xray 与 Caddy 服务已启动并运行正常"
}

# ------------------------------------------------------------------------------
# Subcommands
# ------------------------------------------------------------------------------

parse_common_flags() {
  RESET_SECRETS="false"
  SETUP_SWAP="false"

  while [ $# -gt 0 ]; do
    case "$1" in
      --domain)       DOMAIN="${2:?--domain 需要参数}"; shift 2 ;;
      --protocol)     PROTOCOL="${2:?--protocol 需要参数}"; shift 2 ;;
      --tls-mode)     TLS_MODE="${2:?--tls-mode 需要参数}"; shift 2 ;;
      --cdn-host)     CLIENT_HOST="${2:?--cdn-host 需要参数}"; shift 2 ;;
      --email)        ACME_EMAIL="${2:?--email 需要参数}"; shift 2 ;;
      --cf-token)     CF_API_TOKEN="${2:?--cf-token 需要参数}"; shift 2 ;;
      --health-path)  HEALTH_PATH="${2:?--health-path 需要参数}"; shift 2 ;;
      --uuid)         UUID="${2:?--uuid 需要参数}"; shift 2 ;;
      --ws-path)      WS_PATH="${2:?--ws-path 需要参数}"; shift 2 ;;
      --grpc-service) GRPC_SERVICE="${2:?--grpc-service 需要参数}"; shift 2 ;;
      --early-data)   WS_EARLY_DATA="${2:?--early-data 需要参数}"; shift 2 ;;
      --remark)       NODE_REMARK="${2:?--remark 需要参数}"; shift 2 ;;
      --port)         INTERNAL_PORT="${2:?--port 需要参数}"; shift 2 ;;
      --origin-cert)  ORIGIN_CERT_FILE="${2:?--origin-cert 需要参数}"; shift 2 ;;
      --origin-key)   ORIGIN_KEY_FILE="${2:?--origin-key 需要参数}"; shift 2 ;;
      --reset)        RESET_SECRETS="true"; shift ;;
      --setup-swap)   SETUP_SWAP="true"; shift ;;
      -h|--help)      usage; exit 0 ;;
      *)              die "未知参数: $1（使用 --help 查看用法）" ;;
    esac
  done

  if [ "$RESET_SECRETS" = "true" ]; then
    UUID="$(generate_uuid)"
    WS_PATH="/ws-$(generate_random_token 10)"
    GRPC_SERVICE="grpc-$(generate_random_token 10)"
  fi
}

cmd_up() {
  require_root "up"
  require_linux_systemd
  load_env
  parse_common_flags "$@"
  ensure_defaults
  validate_config
  validate_tls_requirements

  check_lightsail_memory "$SETUP_SWAP"
  install_system_deps
  check_ports
  install_xray "false"
  install_caddy "false"
  install_global_symlink

  save_env
  render_all
  apply_and_start_services "false"
  show_info
}

cmd_render() {
  load_env
  parse_common_flags "$@"
  ensure_defaults
  validate_config
  save_env
  render_all
  log_ok "已渲染配置文件至: $GENERATED_DIR 与 $CLIENT_INFO_FILE"
}

cmd_domain() {
  require_root "domain"
  require_linux_systemd
  local new_domain="${1:-}"
  [ -n "$new_domain" ] || die "用法: sudo v2rayserver domain <新域名>"

  load_env
  DOMAIN="$new_domain"
  ensure_defaults
  validate_config
  validate_tls_requirements

  save_env
  render_all
  apply_and_start_services "true"
  log_ok "域名已切换为: $DOMAIN"
  show_info
}

cmd_protocol() {
  require_root "protocol"
  require_linux_systemd
  local new_proto="${1:-}"
  [ -n "$new_proto" ] || die "用法: sudo v2rayserver protocol <vless-ws|vmess-ws|vless-grpc|trojan-ws>"

  load_env
  PROTOCOL="$new_proto"
  ensure_defaults
  validate_config
  validate_tls_requirements

  save_env
  render_all
  apply_and_start_services "true"
  log_ok "协议已切换为: $PROTOCOL"
  show_info
}

cmd_tls() {
  require_root "tls"
  require_linux_systemd
  local new_mode="${1:-}"
  [ -n "$new_mode" ] || die "用法: sudo v2rayserver tls <auto|origin|cf-dns> [--cf-token xxx] [--email xxx]"
  shift

  load_env
  TLS_MODE="$new_mode"
  parse_common_flags "$@"
  ensure_defaults
  validate_config
  validate_tls_requirements

  install_caddy "false"
  save_env
  render_all
  apply_and_start_services "false"
  log_ok "TLS 模式已切换为: $TLS_MODE"
  show_info
}

cmd_cdn() {
  local new_cdn="${1:-}"
  [ -n "$new_cdn" ] || die "用法: v2rayserver cdn <优选IP或域名|reset>"

  load_env
  [ -n "${DOMAIN:-}" ] || die "尚未初始化配置，请先执行 up"
  if [ "$new_cdn" = "reset" ] || [ "$new_cdn" = "clear" ]; then
    CLIENT_HOST=""
    log_ok "已清除优选地址，恢复默认使用域名: $DOMAIN"
  else
    CLIENT_HOST="$new_cdn"
    log_ok "已设置客户端连接优选地址: $CLIENT_HOST（Host/SNI 保持 $DOMAIN）"
  fi
  ensure_defaults
  validate_config
  save_env
  render_client_info
  show_info
}

cmd_status() {
  require_linux_systemd
  load_env
  printf "${C_BOLD}=== 当前配置 ===${C_RESET}\n"
  printf "  域名     : %s\n" "${DOMAIN:-未配置}"
  printf "  协议     : %s\n" "${PROTOCOL:-未配置}"
  printf "  TLS 模式 : %s\n" "${TLS_MODE:-未配置}"
  printf "  状态页   : https://%s/\n\n" "${DOMAIN:-<domain>}"

  printf "${C_BOLD}=== 服务状态 ===${C_RESET}\n"
  printf "  %-28s : %s\n" "$XRAY_SERVICE" "$(systemctl is-active "$XRAY_SERVICE" 2>/dev/null || echo inactive)"
  printf "  %-28s : %s\n" "$CADDY_SERVICE" "$(systemctl is-active "$CADDY_SERVICE" 2>/dev/null || echo inactive)"

  if command -v ss >/dev/null 2>&1; then
    printf "\n${C_BOLD}=== 端口监听 ===${C_RESET}\n"
    ss -ltnp | grep -E "(:80 |:443 |:${INTERNAL_PORT:-10000} )" || echo "  (未检测到相关监听端口)"
  fi
}

cmd_logs() {
  require_linux_systemd
  local target="${1:-all}"
  case "$target" in
    caddy) journalctl -u "$CADDY_SERVICE" -n 50 -f ;;
    xray)  journalctl -u "$XRAY_SERVICE" -n 50 -f ;;
    all)   journalctl -u "$CADDY_SERVICE" -u "$XRAY_SERVICE" -n 50 -f ;;
    *)     die "用法: v2rayserver logs [caddy|xray|all]" ;;
  esac
}

cmd_update() {
  require_root "update"
  require_linux_systemd
  load_env
  ensure_defaults

  install_xray "true"
  install_caddy "true"

  if [ -n "${DOMAIN:-}" ]; then
    validate_config
    validate_tls_requirements
    render_all
    apply_and_start_services "false"
  fi
  log_ok "内核与反向代理已更新至最新版本"
}

cmd_bbr() {
  require_root "bbr"
  require_linux_systemd

  local current
  current="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  if [ "$current" = "bbr" ]; then
    log_ok "TCP BBR 已经处于开启状态"
    return 0
  fi

  log_info "正在开启 Linux TCP BBR..."
  cat >/etc/sysctl.d/99-v2rayserver-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  sysctl --system >/dev/null

  current="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  if [ "$current" = "bbr" ]; then
    log_ok "TCP BBR 已成功开启"
  else
    log_warn "当前内核拥塞控制仍为 ${current}，可能需要升级内核或重启实例"
  fi
}

cmd_uninstall() {
  require_root "uninstall"
  require_linux_systemd

  local purge="false"
  if [ "${1:-}" = "--purge" ]; then
    purge="true"
  fi

  log_info "停止并移除 systemd 服务..."
  systemctl stop "$CADDY_SERVICE" "$XRAY_SERVICE" 2>/dev/null || true
  systemctl disable "$CADDY_SERVICE" "$XRAY_SERVICE" 2>/dev/null || true
  rm -f "$SYSTEMD_DIR/$CADDY_SERVICE" "$SYSTEMD_DIR/$XRAY_SERVICE" "$GLOBAL_CMD"
  systemctl daemon-reload

  if [ "$purge" = "true" ]; then
    log_info "清理二进制文件、证书缓存与生成配置..."
    rm -f "$XRAY_BIN" "$CADDY_BIN" /etc/sysctl.d/99-v2rayserver-bbr.conf
    rm -rf /var/lib/v2rayserver /usr/local/share/xray "$GENERATED_DIR" "$OUTPUT_DIR" "$ENV_FILE"
  fi

  log_ok "卸载完成（如需彻底删除项目目录，请手动执行 rm -rf $PROJECT_DIR）"
}

usage() {
  cat <<'EOF'
V2RayServer (AWS Lightsail + Cloudflare CDN + Caddy 2 + Xray-core)

用法:
  sudo ./v2ray.sh <command> [options]
  (安装后可在任意目录直接使用: sudo v2rayserver <command> [options])

常用命令:
  up --domain <域名> [选项]     一键安装、渲染配置、启动服务并输出 URL 和二维码
  domain <新域名>              一键更换域名并热重载 Caddy 签发新证书
  protocol <协议>              切换协议 (vless-ws | vmess-ws | vless-grpc | trojan-ws)
  tls <模式> [选项]            切换证书模式 (auto | origin | cf-dns)
  cdn <优选IP或域名|reset>     设置/重置客户端连接优选地址（Host/SNI 保持原域名）
  info                         重新显示客户端分享链接、二维码与 Clash 配置
  status                       查看服务运行状态与端口监听
  logs [caddy|xray|all]        查看实时运行日志
  update                       升级 Xray-core 与 Caddy 至最新版本
  bbr                          一键开启 Linux TCP BBR 网络加速
  render --domain <域名> [...] 仅渲染配置与客户端信息（不启动服务，可用于本地测试）
  uninstall [--purge]          停止并卸载服务（加 --purge 同步清理二进制与证书数据）

up / render 常用选项:
  --domain <host>              你的域名（必填）
  --protocol <name>            vless-ws (默认) | vmess-ws | vless-grpc | trojan-ws
  --tls-mode <mode>            auto (默认) | origin | cf-dns
  --cdn-host <host/ip>         Cloudflare 优选 IP 或优选域名（可选）
  --health-path <path>         静态页端侧探测路径（默认 /healthz）
  --email <addr>               ACME 证书通知邮箱（可选）
  --cf-token <token>           Cloudflare API Token（仅 tls-mode=cf-dns 需要）
  --early-data <bytes>         WebSocket Early Data（如 2048，默认 0 关闭）
  --remark <name>              自定义节点备注名
  --reset                      重新随机生成 UUID 与路径
  --setup-swap                 低内存 Lightsail 自动创建 1GB Swap

示例:
  sudo ./v2ray.sh up --domain proxy.example.com
  sudo ./v2ray.sh up --domain proxy.example.com --protocol vless-grpc --tls-mode origin
  sudo ./v2ray.sh up --domain proxy.example.com --cdn-host cf.example.com
  sudo v2rayserver domain new.example.com
EOF
}

main() {
  local cmd="${1:-help}"
  shift || true

  case "$cmd" in
    up)        cmd_up "$@" ;;
    domain)    cmd_domain "$@" ;;
    protocol)  cmd_protocol "$@" ;;
    tls)       cmd_tls "$@" ;;
    cdn)       cmd_cdn "$@" ;;
    info)      show_info ;;
    status)    cmd_status ;;
    logs)      cmd_logs "$@" ;;
    update)    cmd_update ;;
    bbr)       cmd_bbr ;;
    render)    cmd_render "$@" ;;
    uninstall) cmd_uninstall "$@" ;;
    help|-h|--help) usage ;;
    *)         die "未知子命令: $cmd（运行 $0 help 查看帮助）" ;;
  esac
}

main "$@"
