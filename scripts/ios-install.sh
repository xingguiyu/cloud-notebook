#!/bin/zsh
# 打一个开发版 iPhone 包，装到连在这台 Mac 上的 iPhone。
# 用法：pnpm ios:install            装到第一台已配对的 iPhone
#      pnpm ios:install <设备名或 UDID>
#      SKIP_BUILD=1 pnpm ios:install  不重新编译，只安装上次打好的包
# 手机要先解锁；第一次还要在「设置 → 隐私与安全性 → 开发者模式」里打开开发者模式。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IPA="$ROOT/src-tauri/gen/apple/build/arm64/Cloud Notebook.ipa"
DEVICE="${1:-}"
if [ -z "$DEVICE" ]; then
  DEVICE=$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /paired/ && !/simulated/ { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{16}$/) { print $i; exit } }')
fi
[ -n "$DEVICE" ] || { echo "没有找到已配对的 iPhone" >&2; exit 1; }
if [ -z "${SKIP_BUILD:-}" ]; then
  # gen/ 是生成出来的，不进版本库；iCloud 权限以 src-tauri/ios/ 里这份为准，每次打包前放进去
  cp "$ROOT/src-tauri/ios/app_iOS.entitlements" "$ROOT/src-tauri/gen/apple/app_iOS/app_iOS.entitlements"
  (cd "$ROOT" && pnpm tauri ios build --debug --export-method debugging --ci)
fi
[ -f "$IPA" ] || { echo "没有找到安装包：$IPA" >&2; exit 1; }
echo "==> 安装到 $DEVICE（手机需要处于解锁状态）"
xcrun devicectl device install app --device "$DEVICE" "$IPA"
