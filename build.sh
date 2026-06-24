#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

APP_NAME="Local Model Wrangler"
BUNDLE_NAME="local-model-wrangler"
BUILD_DIR=".build/release"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"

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

echo "Building..."
swift build -c release

BINARY="${BUILD_DIR}/${BUNDLE_NAME}"

if [ ! -f "$BINARY" ]; then
    echo "Build failed!"
    exit 1
fi

echo "Build successful!"

echo "Creating ${APP_NAME}.app bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

cp "$BINARY" "${APP_BUNDLE}/Contents/MacOS/${BUNDLE_NAME}"
cp "${SCRIPT_DIR}/Info.plist" "${APP_BUNDLE}/Contents/"
cp "${SCRIPT_DIR}/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/"
cp "${SCRIPT_DIR}/Resources/"*.png "${APP_BUNDLE}/Contents/Resources/"

# Copy localized resources (.lproj) into the bundle. Use find (not a glob) so the
# build doesn't break when a directory is absent or named unexpectedly, and so a
# malformed .strings is caught here rather than silently falling back at runtime.
while IFS= read -r lproj; do
    cp -R "$lproj" "${APP_BUNDLE}/Contents/Resources/"
done < <(find "${SCRIPT_DIR}/Resources" -name '*.lproj' -type d)

while IFS= read -r plist; do
    plutil -lint "$plist" >/dev/null || { echo "Invalid localization file: $plist"; exit 1; }
done < <(find "${APP_BUNDLE}/Contents/Resources" \( -name '*.strings' -o -name '*.stringsdict' \) -type f)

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
