#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# v2rayserver remote one-command installer
#
# Run on AWS Lightsail:
#   curl -fsSL https://raw.githubusercontent.com/gminibird/v2rayserver/main/install.sh \
#     | sudo bash -s -- --domain your.domain.com
# ==============================================================================

DEFAULT_REPO="gminibird/v2rayserver"
REPO="${V2RAY_REPO:-$DEFAULT_REPO}"
BRANCH="${V2RAY_BRANCH:-main}"
INSTALL_DIR="${V2RAY_INSTALL_DIR:-/opt/v2rayserver}"

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "[ERROR] Please run with root or sudo, e.g.:" >&2
  echo "  curl -fsSL https://raw.githubusercontent.com/${REPO}/${BRANCH}/install.sh | sudo bash -s -- --domain your.domain.com" >&2
  exit 1
fi

if [ "$REPO" = "YOUR_GITHUB_USER/v2rayserver" ]; then
  echo "[ERROR] Set DEFAULT_REPO in install.sh or pass V2RAY_REPO=user/repo." >&2
  exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
  echo "[INFO] Installing curl..."
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates tar
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q curl ca-certificates tar
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q curl ca-certificates tar
  else
    echo "[ERROR] curl not found and could not be installed automatically." >&2
    exit 1
  fi
fi

mkdir -p "$INSTALL_DIR"

if command -v git >/dev/null 2>&1; then
  if [ -d "$INSTALL_DIR/.git" ]; then
    echo "[INFO] Updating existing repo: $INSTALL_DIR"
    git -C "$INSTALL_DIR" fetch --depth 1 origin "$BRANCH"
    git -C "$INSTALL_DIR" checkout -q "$BRANCH"
    git -C "$INSTALL_DIR" reset --hard "origin/$BRANCH"
  else
    echo "[INFO] Cloning https://github.com/${REPO}.git (${BRANCH}) -> $INSTALL_DIR"
    if [ -z "$(ls -A "$INSTALL_DIR" 2>/dev/null || true)" ]; then
      git clone --depth 1 --branch "$BRANCH" "https://github.com/${REPO}.git" "$INSTALL_DIR"
    else
      TMP_DIR="$(mktemp -d)"
      trap 'rm -rf "$TMP_DIR"' EXIT
      git clone --depth 1 --branch "$BRANCH" "https://github.com/${REPO}.git" "$TMP_DIR/repo"
      cp -a "$TMP_DIR/repo/." "$INSTALL_DIR/"
    fi
  fi
else
  echo "[INFO] git not found; downloading archive -> $INSTALL_DIR"
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  TAR_URL="https://github.com/${REPO}/archive/refs/heads/${BRANCH}.tar.gz"
  curl -fL --retry 3 --connect-timeout 15 -o "$TMP_DIR/repo.tar.gz" "$TAR_URL"
  tar -xzf "$TMP_DIR/repo.tar.gz" -C "$TMP_DIR"
  EXTRACTED_DIR="$(find "$TMP_DIR" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  [ -n "$EXTRACTED_DIR" ] || { echo "[ERROR] Failed to extract repository archive." >&2; exit 1; }
  cp -a "$EXTRACTED_DIR/." "$INSTALL_DIR/"
fi

chmod +x "$INSTALL_DIR/v2ray.sh" "$INSTALL_DIR/install.sh"

case "${1:-}" in
  up|domain|protocol|tls|cdn|info|status|logs|update|bbr|render|uninstall|help|-h|--help)
    exec "$INSTALL_DIR/v2ray.sh" "$@"
    ;;
  *)
    exec "$INSTALL_DIR/v2ray.sh" up "$@"
    ;;
esac
