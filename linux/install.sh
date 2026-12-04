#!/usr/bin/env bash
set -euo pipefail

REPO="${DEVBOX_REPO:-changeforan/devbox-pty}"
BRANCH="${DEVBOX_BRANCH:-main}"
BIN_DIR="${HOME}/.local/bin"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"

mkdir -p "$BIN_DIR"

# 1. Install `devbox` CLI
if [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/devbox" ]; then
    cp "$SCRIPT_DIR/devbox" "$BIN_DIR/devbox"
else
    echo "==> Downloading devbox client..."
    curl -fsSL "https://raw.githubusercontent.com/${REPO}/${BRANCH}/linux/devbox" -o "$BIN_DIR/devbox"
fi
chmod +x "$BIN_DIR/devbox"
echo "    Installed $BIN_DIR/devbox"

# 2. Install `devtunnel` CLI if missing
if ! command -v devtunnel >/dev/null 2>&1 && [ ! -x "$BIN_DIR/devtunnel" ]; then
    OS="$(uname -s)"
    ARCH="$(uname -m)"
    case "${OS}:${ARCH}" in
        Linux:x86_64)   URL="https://aka.ms/TunnelsCliDownload/linux-x64" ;;
        Linux:aarch64)  URL="https://aka.ms/TunnelsCliDownload/linux-arm64" ;;
        Darwin:arm64)   URL="https://aka.ms/TunnelsCliDownload/osx-arm64" ;;
        Darwin:x86_64)  URL="https://aka.ms/TunnelsCliDownload/osx-x64" ;;
        *)
            echo "Unsupported platform ${OS}:${ARCH}; install devtunnel manually from https://learn.microsoft.com/azure/developer/dev-tunnels/get-started" >&2
            exit 1
            ;;
    esac
    echo "==> Installing devtunnel CLI ($OS/$ARCH)..."
    curl -fsSL "$URL" -o "$BIN_DIR/devtunnel"
    chmod +x "$BIN_DIR/devtunnel"
    echo "    Installed $BIN_DIR/devtunnel"
else
    echo "    devtunnel already available: $(command -v devtunnel || echo "$BIN_DIR/devtunnel")"
fi

if [[ ":$PATH:" != *":$BIN_DIR:"* ]]; then
    echo ""
    echo "NOTE: Add $BIN_DIR to your PATH (e.g. export PATH=\"\$HOME/.local/bin:\$PATH\")."
fi

echo ""
echo "Done! Next steps:"
echo "  1. Sign in with the same account used on Windows:  devtunnel user login"
echo "  2. Pair a Windows devbox (printed by install.ps1): devbox add <name> --tunnel <id> --port 2222"
echo "  3. Connect anytime:                                devbox"
