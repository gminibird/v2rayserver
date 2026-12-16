#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_WORK="$(mktemp -d)"
trap 'rm -rf "$TMP_WORK"' EXIT

fail() {
  echo "[FAIL] $*" >&2
  exit 1
}

pass() {
  echo "[PASS] $*"
}

echo "==> 1. Checking bash syntax..."
bash -n "$ROOT_DIR/v2ray.sh"
bash -n "$ROOT_DIR/install.sh"
bash -n "$ROOT_DIR/tests/test_local.sh"
pass "All shell scripts passed bash -n syntax check"

# Copy repo to isolated temp workspace so tests leave repository clean
cp -R "$ROOT_DIR/." "$TMP_WORK/repo"
chmod +x "$TMP_WORK/repo/v2ray.sh" "$TMP_WORK/repo/install.sh"
rm -rf "$TMP_WORK/repo/.env" "$TMP_WORK/repo/generated" "$TMP_WORK/repo/output"

SCRIPT="$TMP_WORK/repo/v2ray.sh"

echo "==> 2. Testing all 5 protocols x 3 TLS modes..."
for proto in vless-xhttp vless-ws vmess-ws vless-grpc trojan-ws; do
  for tls in auto origin cf-dns; do
    extra_args=()
    if [ "$tls" = "cf-dns" ]; then
      extra_args+=(--cf-token "dummy-token-123")
    fi

    "$SCRIPT" render \
      --domain "node.example.com" \
      --protocol "$proto" \
      --tls-mode "$tls" \
      --health-path "/api/ping" \
      --cdn-host "cf.preferred.example" \
      --early-data 2048 \
      ${extra_args[@]+"${extra_args[@]}"} >/dev/null

    cfg="$TMP_WORK/repo/generated/config.json"
    caddy="$TMP_WORK/repo/generated/Caddyfile"
    html="$TMP_WORK/repo/generated/site/index.html"
    info="$TMP_WORK/repo/output/client-info.txt"

    # Validate Xray JSON
    jq empty "$cfg" || fail "Invalid JSON for $proto / $tls"
    listen_addr="$(jq -r '.inbounds[0].listen' "$cfg")"
    [ "$listen_addr" = "127.0.0.1" ] || fail "Expected listen 127.0.0.1, got $listen_addr"
    grep -q '__' "$cfg" && fail "Unreplaced placeholder in $cfg"

    # Validate Caddyfile
    grep -q 'node.example.com' "$caddy" || fail "Domain missing in Caddyfile"
    grep -q 'read_body_idle -1s' "$caddy" || fail "Missing read_body_idle disable in Caddyfile"
    grep -q 'write_idle -1s' "$caddy" || fail "Missing write_idle disable in Caddyfile"
    grep -q 'handle /api/ping' "$caddy" || fail "Health path missing in Caddyfile"
    grep -q '__' "$caddy" && fail "Unreplaced placeholder in $caddy"
    case "$tls" in
      origin) grep -q 'certs/origin.pem' "$caddy" || fail "Missing origin cert directive" ;;
      cf-dns) grep -q 'dns cloudflare {env.CF_API_TOKEN}' "$caddy" || fail "Missing cf-dns directive" ;;
      auto)   grep -q 'dns cloudflare' "$caddy" && fail "Unexpected cf-dns in auto mode" ;;
    esac
    if [ "$proto" = "vless-grpc" ] || [ "$proto" = "vless-xhttp" ]; then
      grep -q 'reverse_proxy h2c://127.0.0.1:' "$caddy" || fail "Missing h2c reverse_proxy for $proto"
    else
      grep -q 'reverse_proxy 127.0.0.1:' "$caddy" || fail "Missing WS reverse_proxy"
    fi

    # Validate static status page
    grep -q 'var RAW_PATH = "/api/ping";' "$html" || fail "Health path not injected into index.html"
    grep -q 'window.location.origin' "$html" || fail "index.html must use window.location.origin"
    grep -q 'node.example.com' "$html" && fail "index.html must not hardcode domain"

    # Validate share URL & CDN host separation
    case "$proto" in
      vless-xhttp)
        grep -qE '^vless://.+@cf\.preferred\.example:443\?.*sni=node\.example\.com.*alpn=h2.*type=xhttp.*host=node\.example\.com.*mode=auto' "$info" \
          || fail "Invalid vless-xhttp URL"
        ;;
      vless-ws)
        grep -qE '^vless://.+@cf\.preferred\.example:443\?.*sni=node\.example\.com.*host=node\.example\.com.*%3Fed%3D2048' "$info" \
          || fail "Invalid vless-ws URL"
        ;;
      vmess-ws)
        vmess_line="$(grep -E '^vmess://' "$info")"
        [ -n "$vmess_line" ] || fail "Missing vmess:// URL"
        vmess_json="$(printf '%s' "${vmess_line#vmess://}" | base64 --decode 2>/dev/null || printf '%s' "${vmess_line#vmess://}" | base64 -D)"
        echo "$vmess_json" | jq -e '.add == "cf.preferred.example" and .host == "node.example.com" and .sni == "node.example.com" and .tls == "tls"' >/dev/null \
          || fail "Invalid decoded vmess JSON: $vmess_json"
        ;;
      vless-grpc)
        grep -qE '^vless://.+@cf\.preferred\.example:443\?.*sni=node\.example\.com.*type=grpc.*serviceName=.*mode=gun' "$info" \
          || fail "Invalid vless-grpc URL"
        ;;
      trojan-ws)
        grep -qE '^trojan://.+@cf\.preferred\.example:443\?.*sni=node\.example\.com.*host=node\.example\.com' "$info" \
          || fail "Invalid trojan-ws URL"
        ;;
    esac
  done
  pass "Protocol $proto passed across all 3 TLS modes"
done

echo "==> 3. Testing cdn reset and info command..."
"$SCRIPT" cdn reset >/dev/null
grep -q 'Server Address:    node.example.com:443' "$TMP_WORK/repo/output/client-info.txt" \
  || fail "cdn reset did not restore DOMAIN"
"$SCRIPT" info >/dev/null
pass "cdn reset and info output succeeded"

echo ""
echo "ALL LOCAL TESTS PASSED!"
