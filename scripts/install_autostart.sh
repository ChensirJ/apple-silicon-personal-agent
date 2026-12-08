#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BIN="$PROJECT_DIR/dist/SiliconAgent.app/Contents/MacOS/SiliconAgent"
VENV_PYTHON="$PROJECT_DIR/.venv/bin/python3"
BRAIN_SCRIPT="$PROJECT_DIR/brain/mlx_brain_server.py"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
LOG_DIR="$HOME/Library/Logs/SiliconAgent"

mkdir -p "$LAUNCH_AGENTS_DIR" "$LOG_DIR"

if [[ ! -x "$APP_BIN" ]]; then
    echo "错误：未找到 $APP_BIN，请先运行 ./scripts/build_app_bundle.sh"
    exit 1
fi

APP_PLIST="$LAUNCH_AGENTS_DIR/com.siliconagent.app.plist"
cat > "$APP_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.siliconagent.app</string>
    <key>ProgramArguments</key>
    <array>
        <string>${APP_BIN}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/app.out.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/app.err.log</string>
</dict>
</plist>
EOF

BRAIN_PLIST="$LAUNCH_AGENTS_DIR/com.siliconagent.brain.plist"
if [[ -x "$VENV_PYTHON" ]]; then
    cat > "$BRAIN_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.siliconagent.brain</string>
    <key>ProgramArguments</key>
    <array>
        <string>${VENV_PYTHON}</string>
        <string>${BRAIN_SCRIPT}</string>
        <string>--model</string>
        <string>mlx-community/Qwen2.5-7B-Instruct-4bit</string>
        <string>--idle-unload</string>
        <string>60</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/brain.out.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/brain.err.log</string>
</dict>
</plist>
EOF
fi

launchctl unload "$APP_PLIST" 2>/dev/null || true
launchctl load "$APP_PLIST"
echo "[Autostart] 已注册 SiliconAgent.app 开机自启：$APP_PLIST"

if [[ -f "$BRAIN_PLIST" ]]; then
    launchctl unload "$BRAIN_PLIST" 2>/dev/null || true
    launchctl load "$BRAIN_PLIST"
    echo "[Autostart] 已注册 MLX 潮汐大脑服务开机自启：$BRAIN_PLIST"
fi
