#!/bin/zsh
# 把共用的 Rust 核心（core/）编成静态库，放到 apple/lib/ 给 Xcode 链接。
# 用法：scripts/apple-core.sh ios|sim|macos
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
case "${1:-}" in
  ios) TARGET=aarch64-apple-ios; export IPHONEOS_DEPLOYMENT_TARGET=26.0 ;;
  sim) TARGET=aarch64-apple-ios-sim; export IPHONEOS_DEPLOYMENT_TARGET=26.0 ;;
  macos) TARGET=aarch64-apple-darwin; export MACOSX_DEPLOYMENT_TARGET=26.0 ;;
  *) echo "用法：$0 ios|sim|macos" >&2; exit 1 ;;
esac
cd "$ROOT/core"
cargo rustc --release --lib --crate-type staticlib --target "$TARGET"
mkdir -p "$ROOT/apple/lib/$1"
cp "$ROOT/core/target/$TARGET/release/libcn_core.a" "$ROOT/apple/lib/$1/"
