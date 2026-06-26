#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

if ! command -v swiftformat >/dev/null 2>&1 || ! command -v swiftlint >/dev/null 2>&1; then
    echo "Installing swiftformat and swiftlint..."
    brew install swiftformat swiftlint
fi

echo "=== Running SwiftFormat (Auto-formatting) ==="
swiftformat .

echo "=== Running SwiftLint (Linting) ==="
swiftlint --fix
swiftlint

echo "=== Checking i18n catalog (en/ja parity, specifiers, key refs) ==="
./scripts/check-i18n.sh

echo "=== Linting and formatting complete! ==="
