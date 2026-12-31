#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if ! command -v xcrun >/dev/null || ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "请先安装 Xcode Command Line Tools：xcode-select --install"
  exit 1
fi
TARGET="$HOME/Applications/SelectionGPT.app"
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT
APP="$BUILD/SelectionGPT.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
if [[ ! -f "AppIcon.icns" ]]; then
  if [[ -f "generate_icon.swift" ]]; then
    ICONSET="$BUILD/AppIcon.iconset"
    swift generate_icon.swift "$ICONSET"
    iconutil -c icns "$ICONSET" -o "AppIcon.icns"
  else
    echo "缺少 AppIcon.icns 且未找到 generate_icon.swift"
    exit 1
  fi
fi
cp "AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>SelectionGPT</string>
<key>CFBundleDisplayName</key><string>SelectionGPT</string>
<key>CFBundleIdentifier</key><string>local.selectiongpt.mac</string>
<key>CFBundleExecutable</key><string>SelectionGPT</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.7.1</string>
<key>CFBundleVersion</key><string>20</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
xcrun swiftc -swift-version 5 -O -target "$(uname -m)-apple-macos12.0" SelectionGPT.swift -o "$APP/Contents/MacOS/SelectionGPT" -framework AppKit -framework ApplicationServices -framework Carbon
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
if [[ "${1:-}" == "--build-only" ]]; then
  [[ -n "${2:-}" && ! -e "$2" ]]
  ditto "$APP" "$2"
  exit
fi
mkdir -p "$HOME/Applications"
if [[ -e "$TARGET" ]]; then
  if pgrep -x SelectionGPT >/dev/null 2>&1; then
    echo "请先从菜单栏退出 SelectionGPT，再重新运行安装脚本。"
    exit 1
  fi
  BACKUP_DIR="$HOME/Library/Application Support/SelectionGPT/Backups"
  mkdir -p "$BACKUP_DIR"
  BACKUP="$BACKUP_DIR/SelectionGPT-$(date +%Y%m%d-%H%M%S)-$$.app"
  mv "$TARGET" "$BACKUP"
  if ! mv "$APP" "$TARGET"; then
    mv "$BACKUP" "$TARGET"
    exit 1
  fi
  echo "旧版备份：$BACKUP"
else
  mv "$APP" "$TARGET"
fi
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET" >/dev/null 2>&1 || true
open "$TARGET"
echo "已安装：$TARGET"
