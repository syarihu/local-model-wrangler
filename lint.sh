#!/bin/bash
# local-agent-base/lint.sh

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

echo "=== Running SwiftFormat (Auto-formatting) ==="
if command -v swiftformat >/dev/null 2>&1; then
    swiftformat .
else
    echo "Error: swiftformat is not installed. Run 'brew install swiftformat'."
    exit 1
fi

echo "=== Running SwiftLint (Linting) ==="
if command -v swiftlint >/dev/null 2>&1; then
    swiftlint --fix # 軽微な違反は自動修正
    swiftlint
else
    echo "Error: swiftlint is not installed. Run 'brew install swiftlint'."
    exit 1
fi

echo "=== Linting and formatting complete! ==="
