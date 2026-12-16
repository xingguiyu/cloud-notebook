#!/bin/zsh
# 打正式版 iPhone 包（App Store / TestFlight 用的签名），产物在 release/ios/。只打包，不上传。
# 用法：pnpm apple:archive [构建号]   同一个版本号每次上传都要换一个更大的构建号，默认用当前时间
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="${1:-$(date +%y%m%d%H%M)}"
OUT="$ROOT/release/ios"
cd "$ROOT"
./scripts/apple-core.sh ios
pnpm vite build -c vite.editor.config.ts
node scripts/apple-templates.mjs --check
cd apple
xcodegen generate
rm -rf "$OUT" && mkdir -p "$OUT"
xcodebuild -project CloudNotebook.xcodeproj -scheme CloudNotebook -configuration Release -destination "generic/platform=iOS" \
  -derivedDataPath build -archivePath "$OUT/CloudNotebook.xcarchive" CURRENT_PROJECT_VERSION="$BUILD" -allowProvisioningUpdates archive | grep -E "error:|ARCHIVE" || true
cat > "$OUT/options.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>app-store-connect</string>
<key>destination</key><string>export</string>
<key>teamID</key><string>X3444CFQHD</string>
<key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$OUT/CloudNotebook.xcarchive" -exportPath "$OUT" -exportOptionsPlist "$OUT/options.plist" -allowProvisioningUpdates | grep -E "error:|EXPORT" || true
ls -lh "$OUT"/*.ipa
