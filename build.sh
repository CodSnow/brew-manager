#!/usr/bin/env bash
# 构建 Brew Manager.app
#
# 组装与签名在系统临时目录进行：项目位于 ~/Documents 下，
# 受 File Provider 管辖的文件会带上 com.apple.provenance 等扩展属性，
# 这些 xattr 会破坏代码签名。签名前统一清理，签名后严格校验。
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Brew Manager"
EXEC_NAME="BrewManager"
BUILD_DIR=".build"
DIST_DIR="dist"
APP="$DIST_DIR/$APP_NAME.app"

# 版本单一真源：VERSION 文件（语义化版本：主.次.修订）
VERSION="$(tr -d '[:space:]' < VERSION)"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "✗ VERSION 文件格式错误：$VERSION（应为如 1.2.0 或 1.2.0.1）" >&2
    exit 1
fi
# 构建号：分钟级时间戳，保证每次构建递增
BUILD_NUMBER="$(date +%Y%m%d%H%M)"
echo "==> 版本 $VERSION (build $BUILD_NUMBER)"

WORK_TMP=""
cleanup() {
    [[ -n "$WORK_TMP" ]] && rm -rf "$WORK_TMP"
    return 0
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

WORK_TMP="$(mktemp -d)"
STAGE="$WORK_TMP/$APP_NAME.app"

mkdir -p "$BUILD_DIR" "$DIST_DIR"

echo "==> 编译 Swift（通用二进制：arm64 + x86_64，源文件自动收集 src/**/*.swift）"
SOURCES=()
while IFS= read -r f; do
    SOURCES+=("$f")
done < <(find src -name '*.swift' | sort)
ARCH_BINS=()
for ARCH in arm64 x86_64; do
    OUT_BIN="$BUILD_DIR/$EXEC_NAME-$ARCH"
    swiftc -O -swift-version 5 -target "$ARCH-apple-macos13.0" \
      -framework Cocoa -framework WebKit \
      "${SOURCES[@]}" \
      -o "$OUT_BIN"
    ARCH_BINS+=("$OUT_BIN")
done
lipo -create "${ARCH_BINS[@]}" -output "$BUILD_DIR/$EXEC_NAME"
rm -f "${ARCH_BINS[@]}"
echo "   架构：$(lipo -archs "$BUILD_DIR/$EXEC_NAME")"

echo "==> 在临时目录组装 App Bundle（避开 File Provider 扩展属性）"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
ditto --noextattr --noqtn "$BUILD_DIR/$EXEC_NAME" "$STAGE/Contents/MacOS/$EXEC_NAME"
ditto --noextattr --noqtn src/Resources/index.html src/Resources/app.css src/Resources/app.js "$STAGE/Contents/Resources/"

# Info.plist 由模板 + 版本注入生成（plist 是产物，不手工维护）
PLIST="$WORK_TMP/Info.plist"
sed -e "s/@VERSION@/$VERSION/" -e "s/@BUILD@/$BUILD_NUMBER/" Resources/Info.plist > "$PLIST"
ditto --noextattr --noqtn "$PLIST" "$STAGE/Contents/Info.plist"
if [ -f Resources/AppIcon.icns ]; then
    ditto --noextattr --noqtn Resources/AppIcon.icns "$STAGE/Contents/Resources/AppIcon.icns"
fi
printf 'APPL????' > "$STAGE/Contents/PkgInfo"

# 签名前清空全部扩展属性，保证 seal 稳定
xattr -c -r "$STAGE" 2>/dev/null || true

echo "==> Ad-hoc 签名"
codesign --force --strip-disallowed-xattrs --sign - "$STAGE" >/dev/null

echo "==> 校验签名"
if ! codesign --verify --deep --strict "$STAGE" >/dev/null 2>&1; then
    echo "   首次校验失败，清理后重签…"
    xattr -c -r "$STAGE" 2>/dev/null || true
    codesign --force --strip-disallowed-xattrs --sign - "$STAGE" >/dev/null
    codesign --verify --deep --strict "$STAGE"
fi
echo "   签名校验通过"

echo "==> 发布到 dist/"
rm -rf "$APP"
ditto --noextattr --noqtn "$STAGE" "$APP"

codesign --verify --strict "$APP/Contents/MacOS/$EXEC_NAME"

echo ""
echo "构建完成：$(pwd)/$APP"
echo "启动方式：open \"$APP\""