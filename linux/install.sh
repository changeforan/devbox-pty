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

# 2. Install `devtunnel` CLI if missing (or broken)
DEVTUNNEL_BIN=""
for candidate in "$(command -v devtunnel 2>/dev/null || true)" "$BIN_DIR/devtunnel"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ] && "$candidate" --version >/dev/null 2>&1; then
        DEVTUNNEL_BIN="$candidate"
        break
    fi
done

if [ -z "$DEVTUNNEL_BIN" ]; then
    OS="$(uname -s)"
    ARCH="$(uname -m)"
    ARCHIVE=""
    case "${OS}:${ARCH}" in
        Linux:x86_64)              URL="https://aka.ms/TunnelsCliDownload/linux-x64" ;;
        Linux:aarch64|Linux:arm64) URL="https://aka.ms/TunnelsCliDownload/linux-arm64" ;;
        Darwin:arm64)              URL="https://aka.ms/TunnelsCliDownload/osx-arm64-zip"; ARCHIVE="zip" ;;
        Darwin:x86_64)             URL="https://aka.ms/TunnelsCliDownload/osx-x64-zip"; ARCHIVE="zip" ;;
        *)
            echo "Unsupported platform ${OS}:${ARCH}; install devtunnel manually from https://learn.microsoft.com/azure/developer/dev-tunnels/get-started" >&2
            exit 1
            ;;
    esac
    echo "==> Installing devtunnel CLI ($OS/$ARCH)..."
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "${TMP_DIR:-}"' EXIT
    if [ "$ARCHIVE" = "zip" ]; then
        curl -fsSL "$URL" -o "$TMP_DIR/devtunnel.zip"
        if ! unzip -oq "$TMP_DIR/devtunnel.zip" -d "$TMP_DIR" || [ ! -f "$TMP_DIR/devtunnel" ]; then
            echo "Failed to extract devtunnel from $URL. Install manually via 'brew install --cask devtunnel' or https://learn.microsoft.com/azure/developer/dev-tunnels/get-started" >&2
            exit 1
        fi
    else
        curl -fsSL "$URL" -o "$TMP_DIR/devtunnel"
    fi
    chmod +x "$TMP_DIR/devtunnel"
    if ! "$TMP_DIR/devtunnel" --version >/dev/null 2>&1; then
        echo "Downloaded devtunnel binary failed verification ($URL). Install manually from https://learn.microsoft.com/azure/developer/dev-tunnels/get-started" >&2
        exit 1
    fi
    mv -f "$TMP_DIR/devtunnel" "$BIN_DIR/devtunnel"
    echo "    Installed $BIN_DIR/devtunnel"
else
    echo "    devtunnel already available: $DEVTUNNEL_BIN"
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
