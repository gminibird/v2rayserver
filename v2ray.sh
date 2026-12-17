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

# Global temp dir cleanup (safe with set -u across all bash versions)
CLEANUP_DIRS=()
cleanup_tmp_dirs() {
  local d
  for d in ${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}; do
    [ -n "$d" ] && rm -rf "$d"
  done
}
trap cleanup_tmp_dirs EXIT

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
    die "Please run as root or with sudo (e.g. sudo $0 $*)"
  fi
}

require_linux_systemd() {
  if [ "$(uname -s)" != "Linux" ]; then
    die "Service installation requires Linux (use './v2ray.sh render' or './v2ray.sh info' for local testing)"
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    die "systemd not found on this host"
  fi
}

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64)   printf "amd64" ;;
    aarch64|arm64)  printf "arm64" ;;
    *)              die "Unsupported CPU architecture: $machine" ;;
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
XHTTP_PATH=""
XHTTP_MODE="auto"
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
  XHTTP_MODE="${XHTTP_MODE:-auto}"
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
  if [ -z "${XHTTP_PATH:-}" ]; then
    XHTTP_PATH="/xh-$(generate_random_token 10)"
  fi
  if [ -z "${GRPC_SERVICE:-}" ]; then
    GRPC_SERVICE="grpc-$(generate_random_token 10)"
  fi
}

validate_config() {
  if [ -z "${DOMAIN:-}" ]; then
    die "Missing domain. Pass --domain your.domain.com"
  fi
  if ! [[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]; then
    die "Invalid domain format: $DOMAIN (do not include https:// or path)"
  fi

  case "$PROTOCOL" in
    vless-xhttp|vless-ws|vmess-ws|vless-grpc|trojan-ws) ;;
    *) die "Unsupported protocol: $PROTOCOL (allowed: vless-xhttp, vless-ws, vmess-ws, vless-grpc, trojan-ws)" ;;
  esac

  case "$XHTTP_MODE" in
    auto|packet-up|stream-up|stream-one) ;;
    *) die "Unsupported XHTTP_MODE: $XHTTP_MODE (allowed: auto, packet-up, stream-up, stream-one)" ;;
  esac

  case "$TLS_MODE" in
    auto|origin|cf-dns) ;;
    *) die "Unsupported TLS mode: $TLS_MODE (allowed: auto, origin, cf-dns)" ;;
  esac

  if [[ "$WS_PATH" != /* ]] || [[ "$WS_PATH" =~ [[:space:]] ]]; then
    die "WS_PATH must start with / and contain no whitespace: $WS_PATH"
  fi
  if [[ "$XHTTP_PATH" != /* ]] || [[ "$XHTTP_PATH" =~ [[:space:]] ]]; then
    die "XHTTP_PATH must start with / and contain no whitespace: $XHTTP_PATH"
  fi
  if [[ "$HEALTH_PATH" != /* ]] || [[ "$HEALTH_PATH" =~ [[:space:]] ]]; then
    die "HEALTH_PATH must start with / and contain no whitespace: $HEALTH_PATH"
  fi
  if [ "$HEALTH_PATH" = "$WS_PATH" ] || [ "$HEALTH_PATH" = "$XHTTP_PATH" ]; then
    die "HEALTH_PATH cannot be the same as proxy path"
  fi
  if [[ ! "$GRPC_SERVICE" =~ ^[A-Za-z0-9._-]+$ ]]; then
    die "Invalid GRPC_SERVICE (letters, digits, ., _, - only): $GRPC_SERVICE"
  fi
  if ! [[ "$INTERNAL_PORT" =~ ^[0-9]+$ ]] || [ "$INTERNAL_PORT" -lt 1024 ] || [ "$INTERNAL_PORT" -gt 65535 ]; then
    die "INTERNAL_PORT must be between 1024 and 65535: $INTERNAL_PORT"
  fi
  if ! [[ "$WS_EARLY_DATA" =~ ^[0-9]+$ ]]; then
    die "WS_EARLY_DATA must be a non-negative integer: $WS_EARLY_DATA"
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
      die "TLS_MODE=origin requires Cloudflare Origin Certificate files:
  Cert: $cert_abs
  Key:  $key_abs
Generate them in Cloudflare Dashboard (SSL/TLS -> Origin Server -> Create Certificate)."
    fi
  elif [ "$TLS_MODE" = "cf-dns" ]; then
    if [ -z "${CF_API_TOKEN:-}" ]; then
      die "TLS_MODE=cf-dns requires CF_API_TOKEN (pass --cf-token or set it in .env)"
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
XHTTP_PATH=$(printf '%q' "$XHTTP_PATH")
XHTTP_MODE=$(printf '%q' "$XHTTP_MODE")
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
  [ -f "$tmpl" ] || die "Xray template not found: $tmpl"

  local line
  : >"$out"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line//__INTERNAL_PORT__/$INTERNAL_PORT}"
    line="${line//__UUID__/$UUID}"
    line="${line//__WS_PATH__/$WS_PATH}"
    line="${line//__XHTTP_PATH__/$XHTTP_PATH}"
    line="${line//__GRPC_SERVICE__/$GRPC_SERVICE}"
    printf '%s\n' "$line" >>"$out"
  done <"$tmpl"
  chmod 640 "$out"
}

render_site_html() {
  local tmpl="$PROJECT_DIR/site/index.html"
  local out="$GENERATED_SITE_DIR/index.html"
  [ -f "$tmpl" ] || die "Static page template not found: $tmpl"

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
  [ -f "$tmpl" ] || die "Caddyfile template not found: $tmpl"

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
      elif [ "$PROTOCOL" = "vless-xhttp" ]; then
        cat >>"$out" <<EOF
	@proxy {
		path ${XHTTP_PATH} ${XHTTP_PATH}/*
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
    vless-xhttp)
      local enc_path
      enc_path="$(urlencode "$XHTTP_PATH")"
      printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s&alpn=h2&fp=chrome&type=xhttp&host=%s&path=%s&mode=%s#%s' \
        "$UUID" "$host" "$DOMAIN" "$DOMAIN" "$enc_path" "$XHTTP_MODE" "$enc_remark"
      ;;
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
      printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s&alpn=h2&fp=chrome&type=grpc&serviceName=%s&mode=gun#%s' \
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
    vless-xhttp)
      cat <<EOF
# XHTTP is natively supported by Xray-core clients (v2rayN / v2rayNG / Shadowrocket).
# Import the vless:// Share URL above directly in your Xray client.
EOF
      ;;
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
  elif [ "$PROTOCOL" = "vless-xhttp" ]; then
    transport_detail="XHTTP Path/Mode:  ${XHTTP_PATH} (mode=${XHTTP_MODE})"
  else
    transport_detail="WebSocket Path:   $(effective_ws_client_path)"
  fi

  cat >"$CLIENT_INFO_FILE" <<EOF
========================================================================
V2RayServer Client Connection Info
========================================================================
Domain (Host/SNI): ${DOMAIN}
Server Address:    ${host}:443
Protocol:          ${PROTOCOL}
TLS Mode:          ${TLS_MODE}
UUID / Password:   ${UUID}
${transport_detail}
Status Page:       https://${DOMAIN}/
Health Endpoint:   https://${DOMAIN}${HEALTH_PATH}

------------------------------------------------------------------------
Share URL (v2rayN / v2rayNG / Shadowrocket / Nekoray):
------------------------------------------------------------------------
${url}

------------------------------------------------------------------------
Clash Meta (Mihomo) Proxy Snippet:
------------------------------------------------------------------------
$(build_clash_yaml)
EOF
  chmod 600 "$CLIENT_INFO_FILE"
}

print_qrcode() {
  local data="$1"
  if command -v qrencode >/dev/null 2>&1; then
    # Use ANSI background blocks so browser SSH terminals (e.g. AWS Lightsail)
    # render a clean scannable QR code without requiring UTF-8 block glyphs.
    qrencode -t ANSI -m 1 "$data"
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
  log_warn "qrencode not found; skipping QR code (install qrencode and run 'sudo v2rayserver info')"
  return 0
}

show_info() {
  load_env
  if [ -z "${DOMAIN:-}" ]; then
    die "Not initialized yet. Run: sudo $0 up --domain your.domain.com"
  fi
  ensure_defaults
  validate_config
  mkdir -p "$OUTPUT_DIR"
  render_client_info

  local url host
  url="$(build_share_url)"
  host="$(effective_client_host)"

  printf "\n${C_BOLD}${C_GREEN}================ Client Connection Info ================${C_RESET}\n"
  printf "  Domain (Host/SNI) : %s\n" "$DOMAIN"
  printf "  Server Address    : %s:443\n" "$host"
  printf "  Protocol          : %s\n" "$PROTOCOL"
  printf "  TLS Mode          : %s\n" "$TLS_MODE"
  printf "  UUID / Password   : %s\n" "$UUID"
  if [ "$PROTOCOL" = "vless-grpc" ]; then
    printf "  gRPC ServiceName  : %s\n" "$GRPC_SERVICE"
  elif [ "$PROTOCOL" = "vless-xhttp" ]; then
    printf "  XHTTP Path        : %s (mode=%s)\n" "$XHTTP_PATH" "$XHTTP_MODE"
  else
    printf "  WebSocket Path    : %s\n" "$(effective_ws_client_path)"
  fi
  printf "  Status Page       : https://%s/\n" "$DOMAIN"
  printf "  Health Endpoint   : https://%s%s\n" "$DOMAIN" "$HEALTH_PATH"
  printf "\n${C_BOLD}${C_CYAN}Share URL (copy to import):${C_RESET}\n%s\n\n" "$url"

  printf "${C_BOLD}${C_CYAN}QR Code (scan with client):${C_RESET}\n"
  print_qrcode "$url"

  printf "\n${C_BOLD}${C_CYAN}Cloudflare & AWS Lightsail Checklist:${C_RESET}\n"
  printf "  1. Lightsail Firewall : Allow TCP 80 and TCP 443 (Networking -> IPv4 Firewall)\n"
  printf "  2. Cloudflare DNS     : A record for %s -> Lightsail Static IP\n" "$DOMAIN"
  if [ "$TLS_MODE" = "auto" ]; then
    printf "  3. Cloudflare SSL/TLS : Full (do NOT use Flexible)\n"
  else
    printf "  3. Cloudflare SSL/TLS : Full (strict)\n"
  fi
  if [ "$PROTOCOL" = "vless-grpc" ]; then
    printf "  4. Cloudflare Network : Enable gRPC\n"
  elif [ "$PROTOCOL" = "vless-xhttp" ]; then
    printf "  4. Cloudflare Network : HTTP/2 (enabled by default; no gRPC required)\n"
  else
    printf "  4. Cloudflare Network : Enable WebSockets\n"
  fi
  printf "\nFull client config (incl. Clash Meta YAML) saved to: %s\n\n" "$CLIENT_INFO_FILE"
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

  log_info "Installing dependencies: ${need_pkgs[*]}"
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need_pkgs[@]}" ca-certificates || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q "${need_pkgs[@]}" ca-certificates || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q "${need_pkgs[@]}" ca-certificates || true
  fi

  command -v curl >/dev/null 2>&1 || die "curl is required; please install curl and retry"
  command -v unzip >/dev/null 2>&1 || die "unzip is required; please install unzip and retry"
}

install_xray() {
  local force="${1:-false}"
  if [ "$force" != "true" ] && [ -x "$XRAY_BIN" ]; then
    log_info "Found existing Xray: $("$XRAY_BIN" version | head -n 1)"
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
  CLEANUP_DIRS+=("$tmp_dir")

  log_info "Downloading official Xray-core (${arch})..."
  curl -fL --retry 3 --connect-timeout 15 -o "$tmp_dir/xray.zip" "$url" \
    || die "Failed to download Xray-core: $url"

  unzip -qo "$tmp_dir/xray.zip" -d "$tmp_dir/unpack"
  [ -f "$tmp_dir/unpack/xray" ] || die "xray binary missing in archive"

  install -m 755 "$tmp_dir/unpack/xray" "$XRAY_BIN"
  mkdir -p /usr/local/share/xray
  [ -f "$tmp_dir/unpack/geoip.dat" ] && install -m 644 "$tmp_dir/unpack/geoip.dat" /usr/local/share/xray/geoip.dat
  [ -f "$tmp_dir/unpack/geosite.dat" ] && install -m 644 "$tmp_dir/unpack/geosite.dat" /usr/local/share/xray/geosite.dat

  log_ok "Xray-core installed: $("$XRAY_BIN" version | head -n 1)"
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
      log_info "Found existing Caddy: $("$CADDY_BIN" version)"
      return 0
    fi
    log_info "Current Caddy lacks Cloudflare DNS module; switching to official build with cloudflare module..."
  fi

  local arch url tmp_dir
  arch="$(detect_arch)"
  tmp_dir="$(mktemp -d)"
  CLEANUP_DIRS+=("$tmp_dir")

  if [ "$need_cf" = "true" ]; then
    url="https://caddyserver.com/api/download?os=linux&arch=${arch}&p=github.com/caddy-dns/cloudflare"
    log_info "Downloading official Caddy with Cloudflare DNS module (${arch})..."
    curl -fL --retry 3 --connect-timeout 20 -o "$tmp_dir/caddy" "$url" \
      || die "Failed to download Caddy with Cloudflare DNS module: $url"
    chmod 755 "$tmp_dir/caddy"
    if ! "$tmp_dir/caddy" list-modules 2>/dev/null | grep -q 'dns\.providers\.cloudflare'; then
      die "Downloaded Caddy binary does not include dns.providers.cloudflare"
    fi
    install -m 755 "$tmp_dir/caddy" "$CADDY_BIN"
  else
    url="https://caddyserver.com/api/download?os=linux&arch=${arch}"
    log_info "Downloading official Caddy 2 (${arch})..."
    if curl -fL --retry 2 --connect-timeout 15 -o "$tmp_dir/caddy" "$url"; then
      chmod 755 "$tmp_dir/caddy"
      install -m 755 "$tmp_dir/caddy" "$CADDY_BIN"
    else
      log_warn "Caddy download API unavailable; falling back to GitHub Releases..."
      local tag gh_url
      tag="$(curl -fsSL https://api.github.com/repos/caddyserver/caddy/releases/latest \
        | grep -m1 '"tag_name"' | sed -E 's/.*"([^"]+)".*/\1/')"
      [ -n "$tag" ] || die "Failed to resolve latest Caddy version"
      local ver="${tag#v}"
      gh_url="https://github.com/caddyserver/caddy/releases/download/${tag}/caddy_${ver}_linux_${arch}.tar.gz"
      curl -fL --retry 3 --connect-timeout 15 -o "$tmp_dir/caddy.tar.gz" "$gh_url" \
        || die "Failed to download Caddy from GitHub: $gh_url"
      tar -xzf "$tmp_dir/caddy.tar.gz" -C "$tmp_dir" caddy
      install -m 755 "$tmp_dir/caddy" "$CADDY_BIN"
    fi
  fi

  mkdir -p /var/lib/v2rayserver/caddy /var/lib/v2rayserver/caddy-config
  log_ok "Caddy installed: $("$CADDY_BIN" version)"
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
      die "Port ${port} is already in use by: ${proc}. Stop that service (e.g. nginx/apache2) and retry."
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
      log_info "Low memory instance detected (${mem_mb}MB) with no swap; creating 1GB swapfile..."
      if [ ! -f /swapfile ]; then
        fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null
        swapon /swapfile
        if ! grep -q '^/swapfile ' /etc/fstab; then
          echo '/swapfile none swap sw 0 0' >> /etc/fstab
        fi
        log_ok "1GB swapfile enabled"
      fi
    else
      log_warn "Low memory instance (${mem_mb}MB) with no swap. Pass --setup-swap to create a 1GB swapfile."
    fi
  fi
}

validate_rendered_configs() {
  log_info "Validating Xray and Caddy configs..."
  "$XRAY_BIN" run -test -c "$GENERATED_DIR/config.json" >/dev/null \
    || die "Xray config validation failed: $GENERATED_DIR/config.json"
  "$CADDY_BIN" validate --config "$GENERATED_DIR/Caddyfile" --adapter caddyfile >/dev/null \
    || die "Caddyfile validation failed: $GENERATED_DIR/Caddyfile"
  log_ok "Config validation passed"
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
    die "Xray service failed to start"
  fi
  if ! systemctl is-active --quiet "$CADDY_SERVICE"; then
    journalctl -u "$CADDY_SERVICE" -n 20 --no-pager >&2 || true
    die "Caddy service failed to start"
  fi
  log_ok "Xray and Caddy services are running"
}

# ------------------------------------------------------------------------------
# Subcommands
# ------------------------------------------------------------------------------

parse_common_flags() {
  RESET_SECRETS="false"
  SETUP_SWAP="false"
  SKIP_BBR="false"

  while [ $# -gt 0 ]; do
    case "$1" in
      --domain)       DOMAIN="${2:?--domain requires a value}"; shift 2 ;;
      --protocol)     PROTOCOL="${2:?--protocol requires a value}"; shift 2 ;;
      --tls-mode)     TLS_MODE="${2:?--tls-mode requires a value}"; shift 2 ;;
      --cdn-host)     CLIENT_HOST="${2:?--cdn-host requires a value}"; shift 2 ;;
      --email)        ACME_EMAIL="${2:?--email requires a value}"; shift 2 ;;
      --cf-token)     CF_API_TOKEN="${2:?--cf-token requires a value}"; shift 2 ;;
      --health-path)  HEALTH_PATH="${2:?--health-path requires a value}"; shift 2 ;;
      --uuid)         UUID="${2:?--uuid requires a value}"; shift 2 ;;
      --ws-path)      WS_PATH="${2:?--ws-path requires a value}"; shift 2 ;;
      --xhttp-path)   XHTTP_PATH="${2:?--xhttp-path requires a value}"; shift 2 ;;
      --xhttp-mode)   XHTTP_MODE="${2:?--xhttp-mode requires a value}"; shift 2 ;;
      --grpc-service) GRPC_SERVICE="${2:?--grpc-service requires a value}"; shift 2 ;;
      --early-data)   WS_EARLY_DATA="${2:?--early-data requires a value}"; shift 2 ;;
      --remark)       NODE_REMARK="${2:?--remark requires a value}"; shift 2 ;;
      --port)         INTERNAL_PORT="${2:?--port requires a value}"; shift 2 ;;
      --origin-cert)  ORIGIN_CERT_FILE="${2:?--origin-cert requires a value}"; shift 2 ;;
      --origin-key)   ORIGIN_KEY_FILE="${2:?--origin-key requires a value}"; shift 2 ;;
      --reset)        RESET_SECRETS="true"; shift ;;
      --setup-swap)   SETUP_SWAP="true"; shift ;;
      --no-bbr)       SKIP_BBR="true"; shift ;;
      -h|--help)      usage; exit 0 ;;
      *)              die "Unknown option: $1 (run with --help)" ;;
    esac
  done

  if [ "$RESET_SECRETS" = "true" ]; then
    UUID="$(generate_uuid)"
    WS_PATH="/ws-$(generate_random_token 10)"
    XHTTP_PATH="/xh-$(generate_random_token 10)"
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
  if [ "$SKIP_BBR" != "true" ]; then
    enable_bbr
  fi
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
  log_ok "Rendered configs to $GENERATED_DIR and $CLIENT_INFO_FILE"
}

cmd_domain() {
  require_root "domain"
  require_linux_systemd
  local new_domain="${1:-}"
  [ -n "$new_domain" ] || die "Usage: sudo v2rayserver domain <new.domain.com>"

  load_env
  DOMAIN="$new_domain"
  ensure_defaults
  validate_config
  validate_tls_requirements

  save_env
  render_all
  apply_and_start_services "true"
  log_ok "Domain updated to: $DOMAIN"
  show_info
}

cmd_protocol() {
  require_root "protocol"
  require_linux_systemd
  local new_proto="${1:-}"
  [ -n "$new_proto" ] || die "Usage: sudo v2rayserver protocol <vless-xhttp|vless-ws|vmess-ws|vless-grpc|trojan-ws> [opts]"
  shift

  load_env
  PROTOCOL="$new_proto"
  parse_common_flags "$@"
  ensure_defaults
  validate_config
  validate_tls_requirements

  save_env
  render_all
  apply_and_start_services "true"
  log_ok "Protocol switched to: $PROTOCOL"
  show_info
}

cmd_tls() {
  require_root "tls"
  require_linux_systemd
  local new_mode="${1:-}"
  [ -n "$new_mode" ] || die "Usage: sudo v2rayserver tls <auto|origin|cf-dns> [--cf-token xxx] [--email xxx]"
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
  log_ok "TLS mode switched to: $TLS_MODE"
  show_info
}

cmd_cdn() {
  local new_cdn="${1:-}"
  [ -n "$new_cdn" ] || die "Usage: v2rayserver cdn <preferred-host-or-ip|reset>"

  load_env
  [ -n "${DOMAIN:-}" ] || die "Not initialized yet; run 'up' first"
  if [ "$new_cdn" = "reset" ] || [ "$new_cdn" = "clear" ]; then
    CLIENT_HOST=""
    log_ok "Cleared custom CDN host; restored default domain: $DOMAIN"
  else
    CLIENT_HOST="$new_cdn"
    log_ok "Set client CDN host to: $CLIENT_HOST (Host/SNI remains $DOMAIN)"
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
  printf "${C_BOLD}=== Current Config ===${C_RESET}\n"
  printf "  Domain      : %s\n" "${DOMAIN:-not configured}"
  printf "  Protocol    : %s\n" "${PROTOCOL:-not configured}"
  printf "  TLS Mode    : %s\n" "${TLS_MODE:-not configured}"
  printf "  Status Page : https://%s/\n\n" "${DOMAIN:-<domain>}"

  printf "${C_BOLD}=== Services ===${C_RESET}\n"
  printf "  %-28s : %s\n" "$XRAY_SERVICE" "$(systemctl is-active "$XRAY_SERVICE" 2>/dev/null || echo inactive)"
  printf "  %-28s : %s\n" "$CADDY_SERVICE" "$(systemctl is-active "$CADDY_SERVICE" 2>/dev/null || echo inactive)"

  if command -v ss >/dev/null 2>&1; then
    printf "\n${C_BOLD}=== Listening Ports ===${C_RESET}\n"
    ss -ltnp | grep -E "(:80 |:443 |:${INTERNAL_PORT:-10000} )" || echo "  (none detected)"
  fi
}

cmd_logs() {
  require_linux_systemd
  local target="${1:-all}"
  case "$target" in
    caddy) journalctl -u "$CADDY_SERVICE" -n 50 -f ;;
    xray)  journalctl -u "$XRAY_SERVICE" -n 50 -f ;;
    all)   journalctl -u "$CADDY_SERVICE" -u "$XRAY_SERVICE" -n 50 -f ;;
    *)     die "Usage: v2rayserver logs [caddy|xray|all]" ;;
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
  log_ok "Updated Xray-core and Caddy to latest versions"
}

enable_bbr() {
  if ! command -v sysctl >/dev/null 2>&1; then
    log_warn "sysctl not found; skipping TCP BBR/network tuning"
    return 0
  fi

  local conf_file="/etc/sysctl.d/99-v2rayserver-bbr.conf"
  local desired
  desired="$(cat <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
EOF
)"

  local current_cc current_ssai
  current_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  current_ssai="$(sysctl -n net.ipv4.tcp_slow_start_after_idle 2>/dev/null || echo unknown)"

  if [ -f "$conf_file" ] && [ "$(cat "$conf_file")" = "$desired" ] && [ "$current_cc" = "bbr" ] && [ "$current_ssai" = "0" ]; then
    log_ok "TCP BBR and network tuning already applied (bbr, slow_start_after_idle=0)"
    return 0
  fi

  log_info "Applying Linux TCP BBR and latency tuning..."
  printf '%s\n' "$desired" >"$conf_file"
  sysctl --system >/dev/null 2>&1 || true

  current_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  current_ssai="$(sysctl -n net.ipv4.tcp_slow_start_after_idle 2>/dev/null || echo unknown)"
  if [ "$current_cc" = "bbr" ]; then
    log_ok "TCP tuning applied (congestion=${current_cc}, slow_start_after_idle=${current_ssai})"
  else
    log_warn "Current congestion control is ${current_cc} (slow_start_after_idle=${current_ssai}); kernel upgrade or reboot may be needed"
  fi
}

cmd_bbr() {
  require_root "bbr"
  require_linux_systemd
  enable_bbr
}

cmd_uninstall() {
  require_root "uninstall"
  require_linux_systemd

  local purge="false"
  if [ "${1:-}" = "--purge" ]; then
    purge="true"
  fi

  log_info "Stopping and removing systemd services..."
  systemctl stop "$CADDY_SERVICE" "$XRAY_SERVICE" 2>/dev/null || true
  systemctl disable "$CADDY_SERVICE" "$XRAY_SERVICE" 2>/dev/null || true
  rm -f "$SYSTEMD_DIR/$CADDY_SERVICE" "$SYSTEMD_DIR/$XRAY_SERVICE" "$GLOBAL_CMD"
  systemctl daemon-reload

  if [ "$purge" = "true" ]; then
    log_info "Removing binaries, cert state, and generated configs..."
    rm -f "$XRAY_BIN" "$CADDY_BIN" /etc/sysctl.d/99-v2rayserver-bbr.conf
    rm -rf /var/lib/v2rayserver /usr/local/share/xray "$GENERATED_DIR" "$OUTPUT_DIR" "$ENV_FILE"
  fi

  log_ok "Uninstall complete (remove project dir manually if needed: rm -rf $PROJECT_DIR)"
}

usage() {
  cat <<'EOF'
V2RayServer (AWS Lightsail + Cloudflare CDN + Caddy 2 + Xray-core)

Usage:
  sudo ./v2ray.sh <command> [options]
  (After install: sudo v2rayserver <command> [options])

Commands:
  up --domain <host> [opts]    Install binaries, render configs, start services, print URL & QR
  domain <new.domain.com>      Switch domain and reload Caddy for new HTTPS cert
  protocol <proto>             Switch protocol (vless-xhttp | vless-ws | vmess-ws | vless-grpc | trojan-ws)
  tls <mode> [opts]            Switch TLS mode (auto | origin | cf-dns)
  cdn <host-or-ip|reset>       Set/reset preferred Cloudflare host/IP for client links
  info                         Show share URL, QR code, and Clash Meta YAML
  status                       Show service status and listening ports
  logs [caddy|xray|all]        Stream live service logs
  update                       Update Xray-core and Caddy binaries
  bbr                          Enable Linux TCP BBR congestion control
  render --domain <host> [...] Render configs locally without starting systemd services
  uninstall [--purge]          Stop/remove services (add --purge to remove binaries & data)

Common options:
  --domain <host>              Your domain name (required on first run)
  --protocol <name>            vless-xhttp | vless-ws (default) | vmess-ws | vless-grpc | trojan-ws
  --xhttp-mode <mode>          XHTTP client mode: auto (default) | packet-up | stream-up
  --tls-mode <mode>            auto (default) | origin | cf-dns
  --cdn-host <host/ip>         Cloudflare preferred IP or domain (optional)
  --health-path <path>         Client-side status probe path (default /healthz)
  --email <addr>               ACME email (optional)
  --cf-token <token>           Cloudflare API Token (required for tls-mode=cf-dns)
  --early-data <bytes>         WebSocket Early Data (e.g. 2048, default 0)
  --remark <name>              Custom node remark
  --reset                      Regenerate random UUID and paths
  --setup-swap                 Create 1GB swapfile on low-memory Lightsail instances
  --no-bbr                     Skip enabling TCP BBR during 'up'

Examples:
  sudo ./v2ray.sh up --domain bytefly.fyi
  sudo ./v2ray.sh up --domain proxy.bytefly.fyi --protocol vless-grpc --tls-mode origin
  sudo v2rayserver domain new.bytefly.fyi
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
    *)         die "Unknown command: $cmd (run '$0 help')" ;;
  esac
}

main "$@"
