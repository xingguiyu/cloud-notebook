#!/bin/zsh
# 取回开发版 iPhone 应用写的排查日志（屏幕尺寸、安全区、竖向状态栏等），打印最后几十行。
# 用法：pnpm ios:log [设备名或 UDID]
set -euo pipefail
DEVICE="${1:-}"
if [ -z "$DEVICE" ]; then
  DEVICE=$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /paired/ && !/simulated/ { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{16}$/) { print $i; exit } }')
fi
OUT="$(mktemp -d)"
xcrun devicectl device copy from --device "$DEVICE" --domain-type appDataContainer --domain-identifier com.qxsclass.cloudnotebook \
  --source "Library/Application Support/com.qxsclass.cloudnotebook/debug.log" --destination "$OUT/debug.log" >/dev/null
tail -40 "$OUT/debug.log"
rm -rf "$OUT"
