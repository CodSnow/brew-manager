#!/usr/bin/env bash
# 打包拖拽式安装 DMG
#
# 安装内容的组装在系统临时目录进行（File Provider 同步目录会为文件附加
# com.apple.provenance 等扩展属性，破坏代码签名），打包前重新签名并校验。
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Brew Manager"
VERSION="$(tr -d '[:space:]' < VERSION)"
VOLNAME="${APP_NAME}"

STAGING=""
MNT=""
cleanup() {
    if [[ -n "$MNT" ]]; then
        hdiutil detach "$MNT" >/dev/null 2>&1 || true
        rmdir "$MNT" 2>/dev/null || true
    fi
    [[ -n "$STAGING" ]] && rm -rf "$STAGING"
    return 0
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

TMP_DMG=".temp/tmp-${VOLNAME}.dmg"
OUT_DMG="dist/${APP_NAME}-${VERSION}.dmg"

command -v hdiutil >/dev/null || { echo "需要 macOS 的 hdiutil"; exit 1; }
[ -d "dist/${APP_NAME}.app" ] || { echo "请先执行 ./build.sh"; exit 1; }
[ -f "Resources/dmg-background.png" ] || { echo "缺少 Resources/dmg-background.png"; exit 1; }
mkdir -p .temp

STAGING="$(mktemp -d)"

echo "==> 组装安装内容"
mkdir -p "$STAGING/.background"
ditto --noextattr --noqtn "dist/${APP_NAME}.app" "$STAGING/${APP_NAME}.app"
ln -sfn /Applications "$STAGING/Applications"
ditto --noextattr --noqtn "Resources/dmg-background.png" "$STAGING/.background/background.png"
# 卷自定义图标（Finder 侧边栏和挂载时显示）
ditto --noextattr --noqtn "Resources/AppIcon.icns" "$STAGING/.VolumeIcon.icns"

# dist 里的 bundle 可能已被同步目录重新附加扩展属性，签名前清理
xattr -c -r "$STAGING/${APP_NAME}.app" 2>/dev/null || true

echo "==> 重新签名（确保 DMG 内为干净签名）"
codesign --force --strip-disallowed-xattrs --sign - "$STAGING/${APP_NAME}.app" >/dev/null
codesign --verify --deep --strict "$STAGING/${APP_NAME}.app"

echo "==> 生成可写 DMG"
rm -f "$TMP_DMG"
hdiutil create -volname "$VOLNAME" -srcfolder "$STAGING" -format UDRW -ov "$TMP_DMG" >/dev/null

echo "==> 挂载并设置安装窗口布局"
MNT="$(mktemp -d)"
hdiutil attach "$TMP_DMG" -mountpoint "$MNT" -noverify -noautoopen >/dev/null

LAYOUT_RESULT=$(osascript - "$MNT" <<'APPLESCRIPT'
on run argv
    set mntPath to item 1 of argv
    tell application "Finder"
        tell folder (POSIX file mntPath as alias)
            open
            set current view of container window to icon view
            set toolbar visible of container window to false
            set statusbar visible of container window to false
            set the bounds of container window to {160, 120, 820, 548}
            set icon size of the icon view options of container window to 128
            set arrangement of the icon view options of container window to not arranged
            try
                set background picture of the icon view options of container window to file ".background:background.png"
            end try

            set position of item "Brew Manager.app" of container window to {180, 186}
            set position of item "Applications" of container window to {480, 186}

            -- 隐藏条目（.background / .VolumeIcon.icns / .DS_Store）挪出可视区，
            -- 即使用户 Finder 开启了「显示所有文件」也不会出现在安装窗口里
            try
                set position of item ".background" of container window to {2400, 2400}
            end try
            try
                set position of item ".VolumeIcon.icns" of container window to {2400, 2400}
            end try

            update without registering applications
            delay 3

            set pos1 to position of item "Brew Manager.app" of container window
            set pos2 to position of item "Applications" of container window
            set posBg to position of item ".background" of container window

            close
            return (item 1 of pos1 as string) & "," & (item 2 of pos1 as string) & " | " & (item 1 of pos2 as string) & "," & (item 2 of pos2 as string) & " | bg " & (item 1 of posBg as string) & "," & (item 2 of posBg as string)
        end tell
    end tell
end run
APPLESCRIPT
) || LAYOUT_RESULT="FAILED"

if [ "$LAYOUT_RESULT" = "FAILED" ] || [ -z "$LAYOUT_RESULT" ]; then
    echo "   布局设置失败（不影响 DMG 可用性）"
else
    echo "   图标位置读回：$LAYOUT_RESULT"
fi

echo "==> 写入卷图标并清理系统目录"
# 卷图标在挂载后写入（create-dmg 的标准做法，srcfolder 阶段不可靠）
ditto --noextattr --noqtn "Resources/AppIcon.icns" "$MNT/.VolumeIcon.icns"
rm -rf "$MNT/.fseventsd"
if command -v SetFile >/dev/null 2>&1; then
    SetFile -a C "$MNT" >/dev/null 2>&1 || true
fi

echo "==> 压缩为只读 DMG"
sync
hdiutil detach "$MNT" >/dev/null
rm -f "$OUT_DMG"
hdiutil convert "$TMP_DMG" -format UDZO -imagekey zlib-level=9 -o "$OUT_DMG" >/dev/null
rm -f "$TMP_DMG"

echo ""
echo "安装包已生成：$(pwd)/$OUT_DMG"
echo "双击打开后，把 Brew Manager 拖到 Applications 即完成安装。"