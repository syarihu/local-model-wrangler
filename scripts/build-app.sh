#!/bin/bash
# Local Model Wrangler.app を組み立てる。
#
# 使い方:
#   scripts/build-app.sh [置き場]      置き場の既定は .build/release
#
# 進み具合は stderr、組み上がった .app のパスだけを stdout に出す。
# 呼ぶ側が APP="$(scripts/build-app.sh "$DEST")" で受け取れるようにするため。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Local Model Wrangler"
BUNDLE_NAME="local-model-wrangler"

DEST="${1:-$ROOT/.build/release}"
mkdir -p "$DEST"
DEST="$(cd "$DEST" && pwd)"
APP="$DEST/$APP_NAME.app"

echo "==> ビルド (release)" >&2
cd "$ROOT"
swift build -c release --product local-model-wrangler >&2
swift build -c release --product lmw >&2
BIN="$(swift build -c release --show-bin-path)"

echo "==> $APP を組み立て" >&2
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN/$BUNDLE_NAME" "$APP/Contents/MacOS/$BUNDLE_NAME"
cp "$ROOT/Info.plist" "$APP/Contents/"
if [ -f "$ROOT/AppIcon.icns" ]; then
    cp "$ROOT/AppIcon.icns" "$APP/Contents/Resources/"
fi

while IFS= read -r png; do
    [ -f "$png" ] && cp "$png" "$APP/Contents/Resources/"
done < <(find "$ROOT/Resources" -maxdepth 1 -name '*.png' -type f 2>/dev/null || true)

# Copy localized resources (.lproj) into the bundle. Use find (not a glob) so the
# build doesn't break when a directory is absent or named unexpectedly.
while IFS= read -r lproj; do
    cp -R "$lproj" "$APP/Contents/Resources/"
done < <(find "$ROOT/Resources" -name '*.lproj' -type d)

while IFS= read -r plist; do
    plutil -lint "$plist" >/dev/null || { echo "Invalid localization file: $plist" >&2; exit 1; }
done < <(find "$APP/Contents/Resources" \( -name '*.strings' -o -name '*.stringsdict' \) -type f)

plutil -lint "$APP/Contents/Info.plist" >/dev/null || { echo "Invalid Info.plist: $APP/Contents/Info.plist" >&2; exit 1; }

echo "App bundle: $APP" >&2
echo "$APP"
