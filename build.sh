#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# The app/bundle names live in scripts/build-app.sh, which prints the path of the
# bundle it produced. Derive APP_NAME from that instead of restating it here.
BUILD_DIR=".build/release"

echo "=== Local Model Wrangler Build Script ==="

# Install lint tools if missing
if ! command -v swiftformat >/dev/null 2>&1 || ! command -v swiftlint >/dev/null 2>&1; then
    echo "Installing swiftformat and swiftlint..."
    brew install swiftformat swiftlint
fi

echo "Linting and formatting..."
swiftformat .
swiftlint --fix --quiet

echo "Resolving dependencies..."
swift package resolve

echo "Building and packaging application..."
APP_BUNDLE="$("$SCRIPT_DIR/scripts/build-app.sh" "$BUILD_DIR")"
APP_NAME="$(basename "$APP_BUNDLE" .app)"

echo "App bundle: ${APP_BUNDLE}"

# Install to ~/Applications (app) and a PATH dir (lmw CLI)
if [ "$1" = "--install" ]; then
    INSTALL_DIR="${HOME}/Applications"
    mkdir -p "$INSTALL_DIR"
    rm -rf "${INSTALL_DIR}/${APP_NAME}.app"
    cp -R "$APP_BUNDLE" "${INSTALL_DIR}/"
    echo "Installed to ${INSTALL_DIR}/${APP_NAME}.app"

    CLI_BINARY="${BUILD_DIR}/lmw"
    if [ -f "$CLI_BINARY" ]; then
        if [ -w /opt/homebrew/bin ]; then
            CLI_INSTALL_DIR="/opt/homebrew/bin"
        else
            CLI_INSTALL_DIR="${HOME}/.local/bin"
            mkdir -p "$CLI_INSTALL_DIR"
        fi
        install -m 755 "$CLI_BINARY" "${CLI_INSTALL_DIR}/lmw"
        echo "Installed CLI to ${CLI_INSTALL_DIR}/lmw"
        if ! echo ":$PATH:" | grep -q ":${CLI_INSTALL_DIR}:"; then
            echo "NOTE: ${CLI_INSTALL_DIR} is not on your PATH"
        fi
    else
        echo "WARNING: lmw binary not found at ${CLI_BINARY}; skipped CLI install"
    fi
fi
