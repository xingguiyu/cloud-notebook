#!/bin/zsh
# 原生 iPhone 版（apple/，SwiftUI 外壳 + 嵌入的编辑器）：打包并装到连在这台 Mac 上的 iPhone。
# 用法：pnpm apple:install [设备名或 UDID]
# 它和 Tauri 的 iPhone 版是两个应用（包名不同），可以同时装着对比；读写的是同一个 iCloud 笔记库。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEVICE="${1:-}"
if [ -z "$DEVICE" ]; then
  DEVICE=$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /paired/ && !/simulated/ { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{16}$/) { print $i; exit } }')
fi
[ -n "$DEVICE" ] || { echo "没有找到已配对的 iPhone" >&2; exit 1; }
cd "$ROOT"
./scripts/apple-core.sh ios
pnpm vite build -c vite.editor.config.ts
cd "$ROOT/apple"
xcodegen generate
xcodebuild -project CloudNotebook.xcodeproj -scheme CloudNotebook -configuration Debug -destination "id=$DEVICE" \
  -derivedDataPath build -allowProvisioningUpdates -allowProvisioningDeviceRegistration build | grep -E "error:|BUILD" || true
APP="build/Build/Products/Debug-iphoneos/Cloud Notebook.app"
[ -d "$APP" ] || { echo "没有打出应用包" >&2; exit 1; }
echo "==> 安装到 $DEVICE（手机需要处于解锁状态）"
xcrun devicectl device install app --device "$DEVICE" "$APP"
