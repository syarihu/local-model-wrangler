#!/bin/bash
# migrate-from-local-agent-base.sh
#
# User-data migration script from local-agent-base → local-model-wrangler.
# Safe to run any number of times (idempotent). Each step checks the current
# state before acting.
#
# What it does:
#   1. Abort if the app is running
#   2. Move directory ~/.local-agent-base → ~/.local-model-wrangler
#   3. Rewrite old dot-dir paths (.local-agent-base) inside config/*.yaml
#      Note: leaves Git repository paths (~/git/.../local-agent-base) untouched
#   4. Remove CMake build caches with the old path baked in
#   5. Copy Keychain API keys to the new service name
#   6. Remove the old app bundle (~/Applications/Local Agent Base.app)
set -euo pipefail

OLD_DIR="$HOME/.local-agent-base"
NEW_DIR="$HOME/.local-model-wrangler"
OLD_SERVICE="net.syarihu.local-agent-base"
NEW_SERVICE="net.syarihu.local-model-wrangler"
OLD_APP="$HOME/Applications/Local Agent Base.app"
KEYCHAIN_ACCOUNTS=("gemini_api_key")

info()  { printf '\033[1;34m[migrate]\033[0m %s\n' "$1"; }
warn()  { printf '\033[1;33m[migrate]\033[0m %s\n' "$1"; }
skip()  { printf '\033[0;90m[migrate]\033[0m %s\n' "$1"; }

# --- 1. Check whether the app is running -------------------------------------
for proc in local-agent-base local-model-wrangler; do
    if pgrep -x "$proc" > /dev/null 2>&1; then
        warn "$proc が起動中です。アプリを終了してから再実行してください。"
        exit 1
    fi
done

# --- 2. Move the data directory ----------------------------------------------
if [[ -d "$OLD_DIR" && ! -e "$NEW_DIR" ]]; then
    mv "$OLD_DIR" "$NEW_DIR"
    info "ディレクトリを移動しました: $OLD_DIR → $NEW_DIR"
elif [[ -d "$OLD_DIR" && -d "$NEW_DIR" ]]; then
    warn "新旧ディレクトリが両方存在します。マージは行いません。"
    warn "  旧: $OLD_DIR"
    warn "  新: $NEW_DIR"
    warn "中身を確認して旧ディレクトリを手動で整理してください。"
else
    skip "ディレクトリ移動: 不要 (旧ディレクトリなし)"
fi

if [[ ! -d "$NEW_DIR" ]]; then
    warn "$NEW_DIR が存在しません。先にアプリを一度起動するか、移行対象を確認してください。"
    exit 1
fi

# --- 3. Rewrite old dot-dir paths in config ----------------------------------
# Replace only ".local-agent-base"; don't touch "local-agent-base" as a Git
# repository name (e.g. ~/git/local-llm/local-agent-base).
rewrote=0
for f in "$NEW_DIR"/config/*.yaml; do
    [[ -f "$f" ]] || continue
    if grep -q '\.local-agent-base' "$f"; then
        sed -i '' 's/\.local-agent-base/.local-model-wrangler/g' "$f"
        info "旧パスを書き換えました: $f"
        rewrote=1
    fi
done
[[ $rewrote -eq 0 ]] && skip "config 書き換え: 不要 (旧パスなし)"

# --- 4. Remove old CMake build caches ----------------------------------------
# CMakeCache.txt bakes in the absolute path of the source directory, so a
# cache containing the old path causes build errors. Remove the whole build
# directory.
removed=0
while IFS= read -r cache; do
    if grep -q "$OLD_DIR" "$cache" 2>/dev/null; then
        build_dir="$(dirname "$cache")"
        rm -rf "$build_dir"
        info "古い CMake キャッシュを削除しました: $build_dir (要リビルド)"
        removed=1
    fi
done < <(find "$NEW_DIR/repos" -maxdepth 3 -name CMakeCache.txt 2>/dev/null)
[[ $removed -eq 0 ]] && skip "CMake キャッシュ削除: 不要"

# --- 5. Migrate Keychain API keys --------------------------------------------
for account in "${KEYCHAIN_ACCOUNTS[@]}"; do
    if security find-generic-password -s "$NEW_SERVICE" -a "$account" > /dev/null 2>&1; then
        skip "Keychain ($account): 移行済み"
        continue
    fi
    if value="$(security find-generic-password -s "$OLD_SERVICE" -a "$account" -w 2>/dev/null)"; then
        security add-generic-password -s "$NEW_SERVICE" -a "$account" -w "$value" -U
        info "Keychain ($account): 新サービス名へコピーしました (旧エントリは残しています)"
    else
        skip "Keychain ($account): 旧エントリなし"
    fi
done

# --- 6. Remove the old app bundle --------------------------------------------
if [[ -d "$OLD_APP" ]]; then
    rm -rf "$OLD_APP"
    info "旧アプリバンドルを削除しました: $OLD_APP"
else
    skip "旧アプリバンドル削除: 不要"
fi

echo ""
info "移行完了。残りの手動ステップ:"
echo "  1. ./build.sh --install で新アプリをインストール"
echo "  2. アプリのサーバー管理画面から llama.cpp をリビルド (CMake キャッシュを消した場合)"
echo "  3. Git リポジトリ自体をリネームする場合:"
echo "       gh repo rename local-model-wrangler -R syarihu/local-agent-base"
echo "       mv ~/git/local-llm/local-agent-base ~/git/local-llm/local-model-wrangler"
echo "       git -C ~/git/local-llm/local-model-wrangler remote set-url origin git@github.com:syarihu/local-model-wrangler.git"
echo "     その後 exploration_targets.yaml の path も新パスに更新"
