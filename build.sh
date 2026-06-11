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

echo "App bundle: ${APP_BUNDLE}"

# Install to ~/Applications
if [ "$1" = "--install" ]; then
    INSTALL_DIR="${HOME}/Applications"
    mkdir -p "$INSTALL_DIR"
    rm -rf "${INSTALL_DIR}/${APP_NAME}.app"
    cp -R "$APP_BUNDLE" "${INSTALL_DIR}/"
    echo "Installed to ${INSTALL_DIR}/${APP_NAME}.app"
fi
