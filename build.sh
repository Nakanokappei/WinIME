#!/bin/bash
# WinIME をビルドして ~/Applications/WinIME.app に配置する
set -euo pipefail
cd "$(dirname "$0")"

APP="build/WinIME.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"

swiftc -O -swift-version 5 -target arm64-apple-macos13 \
  -framework Cocoa -framework Carbon -framework IOKit -framework ServiceManagement \
  main.swift -o "$APP/Contents/MacOS/WinIME"

# アドホック署名（権限の付与に必要）
codesign --force --sign - --identifier local.kappei.WinIME "$APP"

mkdir -p "$HOME/Applications"
pkill -x WinIME 2>/dev/null || true
rm -rf "$HOME/Applications/WinIME.app"
cp -R "$APP" "$HOME/Applications/"
echo "Installed: $HOME/Applications/WinIME.app"
