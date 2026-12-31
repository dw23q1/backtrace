#!/bin/zsh
# Builds Backtrace.app and installs it in ~/Applications. Usage: ./build.sh [install folder]
set -euo pipefail
cd "${0:A:h}"
dest="${1:-$HOME/Applications}"; work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
app="$work/Backtrace.app"; mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$work/i.iconset"
swiftc -O -swift-version 5 Sources/*.swift -lsqlite3 -o "$app/Contents/MacOS/backtrace"
swiftc icon.swift -o "$work/icon" && "$work/icon" "$work/i.iconset" && iconutil -c icns "$work/i.iconset" -o "$app/Contents/Resources/icon.icns"
cat > "$app/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.daniel.backtrace</string>
<key>CFBundleName</key><string>Backtrace</string>
<key>CFBundleDisplayName</key><string>Backtrace</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string><string>zh-Hant</string></array>
<key>CFBundleExecutable</key><string>backtrace</string>
<key>CFBundleIconFile</key><string>icon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>2.7</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSDocumentsFolderUsageDescription</key><string>Backtrace lists file names so you can find them as you type, reads the text in documents your agents made so you can search it, and shows a preview of the one you select.</string>
<key>NSDesktopFolderUsageDescription</key><string>Backtrace lists file names so you can find them as you type, reads the text in documents your agents made so you can search it, and shows a preview of the one you select.</string>
<key>NSDownloadsFolderUsageDescription</key><string>Backtrace lists file names so you can find them as you type, reads the text in documents your agents made so you can search it, and shows a preview of the one you select.</string>
</dict></plist>
P
for l in zh-Hans zh-Hant; do
  mkdir -p "$app/Contents/Resources/$l.lproj"
  for k in Documents Desktop Downloads; do echo "NS${k}FolderUsageDescription = \"Backtrace 会列出文件名，让你边打边找；读取 AI 助手做的文档里的文字，方便搜索；并预览你选中的文件。\";"; done > "$app/Contents/Resources/$l.lproj/InfoPlist.strings"
done
codesign --force --sign - "$app" 2>/dev/null
mkdir -p "$dest"; rm -rf "$dest/Backtrace.app"; ditto "$app" "$dest/Backtrace.app"
echo "Installed: $dest/Backtrace.app"
