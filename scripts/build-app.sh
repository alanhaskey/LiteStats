#!/bin/bash
# 组装 LiteStats.app（本机没有可用 Xcode 工具链，所以不能用 xcodebuild）
#
#   ./scripts/build-app.sh            # release
#   ./scripts/build-app.sh debug      # debug
#   ./scripts/build-app.sh release --preview  # separate dist/AI-Preview build
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

CONFIG="${1:-release}"
APP="$LITESTATS_ROOT/dist/LiteStats.app"
if [[ "${2:-}" == "--preview" ]]; then
  APP="$LITESTATS_ROOT/dist/AI-Preview/LiteStats.app"
fi
cd "$LITESTATS_ROOT"

echo "==> 编译 ($CONFIG)"
swift build "${LITESTATS_FLAGS[@]}" -c "$CONFIG" --product LiteStatsFanHelper
BIN_DIR="$(litestats_bin_dir "$CONFIG")"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp "$BIN_DIR/LiteStatsFanHelper" "$STAGE/LiteStatsFanHelper"
codesign --force --sign - --options runtime "$STAGE/LiteStatsFanHelper"
HASH="$(/usr/bin/shasum -a 256 < "$STAGE/LiteStatsFanHelper" | cut -d' ' -f1)"
# 把授权辅助程序的摘要固定到已链接的主程序，而不是从可替换的旁表读取。
printf '%s' "$HASH" > "$STAGE/helper.sha256"
swift build "${LITESTATS_FLAGS[@]}" -c "$CONFIG" --product LiteStats \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __fan_sha256 -Xlinker "$STAGE/helper.sha256"
if [[ ! -x "$BIN_DIR/LiteStats" ]]; then
  echo "找不到可执行文件：$BIN_DIR/LiteStats" >&2
  exit 1
fi

echo "==> 组装 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
cp "$STAGE/LiteStatsFanHelper" "$APP/Contents/Helpers/LiteStatsFanHelper"
cp "$BIN_DIR/LiteStats" "$APP/Contents/MacOS/LiteStats"
cp -R "$LITESTATS_ROOT/Resources/AIIcons" "$APP/Contents/Resources/"
# Ship as an opt-in local bundle. Building LiteStats never changes a DSH profile.
mkdir -p "$APP/Contents/Resources/dsh-balance"
for file in index.js cordis.patch.yml package.json README.md; do
  cp "$LITESTATS_ROOT/tools/dsh-balance/$file" "$APP/Contents/Resources/dsh-balance/"
done
cp "$LITESTATS_ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
if [[ -f "$LITESTATS_ROOT/Resources/AppIcon.icns" ]]; then
  cp "$LITESTATS_ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> 临时签名（ad-hoc）"
codesign --force --sign - "$APP"
codesign --verify --deep --strict --verbose=1 "$APP"

echo
echo "完成：$APP"
echo "启动：open \"$APP\""
echo "退出：pkill -f 'LiteStats.app/Contents/MacOS/LiteStats'（或点菜单栏图标 → 退出）"
echo "自检：\"$APP/Contents/MacOS/LiteStats\" --selftest --dump-render /tmp/litestats.png"
