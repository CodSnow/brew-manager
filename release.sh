#!/usr/bin/env bash
# 一键产出发布物：通用二进制 .app → DMG → zip → SHA256 校验和
# 用法：./release.sh            仅生成到 dist/
#       ./release.sh --publish  生成后上传到当前仓库对应 tag 的 GitHub Release（需 gh 已登录）
set -euo pipefail
cd "$(dirname "$0")"

VERSION="$(tr -d '[:space:]' < VERSION)"
TAG="v${VERSION}"
APP="dist/Brew Manager.app"
ZIP="dist/BrewManager-${TAG}-macos-universal.zip"
DMG="dist/Brew Manager-${VERSION}.dmg"
DMG_OUT="dist/BrewManager-${TAG}-macos-universal.dmg"
SUMS="dist/SHA256SUMS.txt"

./build.sh

# 清理旧版本残留，避免误传
find dist -maxdepth 1 \( -name '*.dmg' -o -name '*.zip' -o -name 'SHA256SUMS.txt' \) -delete

echo "==> 打包 DMG"
./build-dmg.sh || echo "   DMG 生成失败（常见原因：无图形会话），仅发布 zip"
if [ -f "$DMG" ]; then mv "$DMG" "$DMG_OUT"; fi

echo "==> 打包 zip"
ditto -c -k --keepParent --noextattr --noqtn "$APP" "$ZIP"

echo "==> 生成 SHA256 校验和"
( cd dist && shasum -a 256 BrewManager-*.zip BrewManager-*.dmg 2>/dev/null > "$(basename "$SUMS")" )
cat "$SUMS"

if [[ "${1:-}" == "--publish" ]]; then
    command -v gh >/dev/null || { echo "需要 gh"; exit 1; }
    FILES=("$ZIP" "$SUMS")
    [ -f "$DMG_OUT" ] && FILES+=("$DMG_OUT")
    if gh release view "$TAG" >/dev/null 2>&1; then
        gh release upload "$TAG" "${FILES[@]}" --clobber
    else
        gh release create "$TAG" "${FILES[@]}" --title "Brew Manager $TAG" --generate-notes
    fi
fi

echo ""
echo "发布物位于 $(pwd)/dist/"
