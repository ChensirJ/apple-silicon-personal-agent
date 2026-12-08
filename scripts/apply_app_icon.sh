#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "用法: ./scripts/apply_app_icon.sh <图标图片路径(.png/.jpg)>"
    exit 1
fi

SRC_IMG="$1"
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ASSETS_DIR="$PROJECT_DIR/assets"
ICONSET_DIR="/tmp/SiliconAgent.iconset"
ICNS_PATH="$ASSETS_DIR/AppIcon.icns"
APP_BUNDLE="$PROJECT_DIR/dist/SiliconAgent.app"

if [[ ! -f "$SRC_IMG" ]]; then
    echo "错误：找不到图片文件 $SRC_IMG"
    exit 1
fi

mkdir -p "$ASSETS_DIR"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

echo "[1/3] 使用 sips 生成全尺寸 macOS AppIcon.iconset..."
sips -s format png -z 16 16     "$SRC_IMG" --out "$ICONSET_DIR/icon_16x16.png"      >/dev/null
sips -s format png -z 32 32     "$SRC_IMG" --out "$ICONSET_DIR/icon_16x16@2x.png"   >/dev/null
sips -s format png -z 32 32     "$SRC_IMG" --out "$ICONSET_DIR/icon_32x32.png"      >/dev/null
sips -s format png -z 64 64     "$SRC_IMG" --out "$ICONSET_DIR/icon_32x32@2x.png"   >/dev/null
sips -s format png -z 128 128   "$SRC_IMG" --out "$ICONSET_DIR/icon_128x128.png"    >/dev/null
sips -s format png -z 256 256   "$SRC_IMG" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
sips -s format png -z 256 256   "$SRC_IMG" --out "$ICONSET_DIR/icon_256x256.png"    >/dev/null
sips -s format png -z 512 512   "$SRC_IMG" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
sips -s format png -z 512 512   "$SRC_IMG" --out "$ICONSET_DIR/icon_512x512.png"    >/dev/null
sips -s format png -z 1024 1024 "$SRC_IMG" --out "$ICONSET_DIR/icon_512x512@2x.png" >/dev/null

echo "[2/3] 使用 iconutil 打包 $ICNS_PATH..."
iconutil -c icns "$ICONSET_DIR" -o "$ICNS_PATH"
rm -rf "$ICONSET_DIR"

if [[ -d "$APP_BUNDLE" ]]; then
    echo "[3/3] 注入 SiliconAgent.app 并重新签名..."
    cp "$ICNS_PATH" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c "Delete :CFBundleIconFile" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP_BUNDLE/Contents/Info.plist"
    codesign --force --deep --sign - "$APP_BUNDLE"
    touch "$APP_BUNDLE"
    echo "[完成] 图标已应用到 $APP_BUNDLE"
else
    echo "[完成] 已生成 $ICNS_PATH（运行 ./scripts/build_app_bundle.sh 时会自动打包进 App）"
fi
