#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="SiliconAgent"
BUNDLE_ID="com.siliconagent.personalagent"
DIST_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "[1/4] 编译 Release 版本 SiliconAgentApp (arm64 Apple Silicon)..."
cd "$PROJECT_DIR"
swift build -c release --disable-sandbox \
    --cache-path /tmp/swiftpm-cache \
    --config-path /tmp/swiftpm-config \
    --security-path /tmp/swiftpm-security \
    --product SiliconAgentApp

BIN_PATH="$(swift build -c release --disable-sandbox \
    --cache-path /tmp/swiftpm-cache \
    --config-path /tmp/swiftpm-config \
    --security-path /tmp/swiftpm-security \
    --show-bin-path)/SiliconAgentApp"

if [[ ! -f "$BIN_PATH" ]]; then
    echo "错误：未找到编译产物 $BIN_PATH"
    exit 1
fi

echo "[2/4] 组装 $APP_BUNDLE 目录结构..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

# 同时复制脑服务脚本与图标（如已生成）到 Resources 便于打包分发
cp "$PROJECT_DIR/brain/mlx_brain_server.py" "$RESOURCES_DIR/mlx_brain_server.py"
if [[ -f "$PROJECT_DIR/assets/AppIcon.icns" ]]; then
    cp "$PROJECT_DIR/assets/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi

echo "[3/4] 写入 Info.plist（含隐私权限说明与菜单栏配置）..."
cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>zh_CN</string>
        <string>en</string>
    </array>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>SiliconAgent</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
    <key>NSScreenCaptureUsageDescription</key>
    <string>SiliconAgent 需要屏幕录制权限以在本地低功耗提取屏幕记忆（严格执行隐私红线过滤，数据绝不上传云端）。</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>SiliconAgent 需要自动化权限以在你确认后创建日历日程或备忘录。</string>
    <key>NSCalendarsUsageDescription</key>
    <string>SiliconAgent 需要日历权限以在你确认后添加识别到的会议日程。</string>
</dict>
</plist>
EOF

echo "[4/4] 执行代码签名以稳定保留 TCC 权限..."
SIGN_IDENTITY="-"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "SiliconAgent Local Dev"; then
    SIGN_IDENTITY="SiliconAgent Local Dev"
    echo "      使用本地自签名证书: $SIGN_IDENTITY（重编译不会失效录屏权限）"
fi
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"

echo ""
echo "[完成] 独立应用已生成：$APP_BUNDLE"
echo "       直接双击或运行：open \"$APP_BUNDLE\""
