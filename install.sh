#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# v2rayserver 远程一行安装引导脚本
#
# 在 AWS Lightsail 终端执行：
#   curl -fsSL https://raw.githubusercontent.com/gminibird/v2rayserver/main/install.sh \
#     | sudo bash -s -- --domain proxy.example.com
# ==============================================================================

DEFAULT_REPO="gminibird/v2rayserver"
REPO="${V2RAY_REPO:-$DEFAULT_REPO}"
BRANCH="${V2RAY_BRANCH:-main}"
INSTALL_DIR="${V2RAY_INSTALL_DIR:-/opt/v2rayserver}"

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "[ERROR] 请使用 root 或 sudo 运行，例如：" >&2
  echo "  curl -fsSL https://raw.githubusercontent.com/${REPO}/${BRANCH}/install.sh | sudo bash -s -- --domain proxy.example.com" >&2
  exit 1
fi

if [ "$REPO" = "YOUR_GITHUB_USER/v2rayserver" ]; then
  echo "[ERROR] 请先将 install.sh 中的 DEFAULT_REPO 修改为你的 GitHub 仓库（或通过环境变量 V2RAY_REPO=user/repo 传入）。" >&2
  exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
  echo "[INFO] 安装 curl..."
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates tar
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q curl ca-certificates tar
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q curl ca-certificates tar
  else
    echo "[ERROR] 未检测到 curl 且无法自动安装，请先手动安装 curl。" >&2
    exit 1
  fi
fi

mkdir -p "$INSTALL_DIR"

if command -v git >/dev/null 2>&1; then
  if [ -d "$INSTALL_DIR/.git" ]; then
    echo "[INFO] 更新已有仓库: $INSTALL_DIR"
    git -C "$INSTALL_DIR" fetch --depth 1 origin "$BRANCH"
    git -C "$INSTALL_DIR" checkout -q "$BRANCH"
    git -C "$INSTALL_DIR" reset --hard "origin/$BRANCH"
  else
    echo "[INFO] 克隆仓库 https://github.com/${REPO}.git (${BRANCH}) -> $INSTALL_DIR"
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
  echo "[INFO] 未检测到 git，通过压缩包拉取代码 -> $INSTALL_DIR"
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  TAR_URL="https://github.com/${REPO}/archive/refs/heads/${BRANCH}.tar.gz"
  curl -fL --retry 3 --connect-timeout 15 -o "$TMP_DIR/repo.tar.gz" "$TAR_URL"
  tar -xzf "$TMP_DIR/repo.tar.gz" -C "$TMP_DIR"
  EXTRACTED_DIR="$(find "$TMP_DIR" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  [ -n "$EXTRACTED_DIR" ] || { echo "[ERROR] 解压源码包失败" >&2; exit 1; }
  cp -a "$EXTRACTED_DIR/." "$INSTALL_DIR/"
fi

chmod +x "$INSTALL_DIR/v2ray.sh" "$INSTALL_DIR/install.sh"

# 若第一个参数本身就是子命令则直接透传，否则默认执行 up
case "${1:-}" in
  up|domain|protocol|tls|cdn|info|status|logs|update|bbr|render|uninstall|help|-h|--help)
    exec "$INSTALL_DIR/v2ray.sh" "$@"
    ;;
  *)
    exec "$INSTALL_DIR/v2ray.sh" up "$@"
    ;;
esac
