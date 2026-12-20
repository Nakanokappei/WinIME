#!/bin/bash
# Build WinIME and install it to ~/Applications/WinIME.app
set -euo pipefail
cd "$(dirname "$0")"

APP="build/WinIME.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"

swiftc -O -swift-version 5 -target arm64-apple-macos13 \
  -framework Cocoa -framework Carbon -framework IOKit -framework ServiceManagement \
  main.swift -o "$APP/Contents/MacOS/WinIME"

# Sign with a stable identity so Accessibility / Input Monitoring grants survive rebuilds.
# An ad-hoc signature's designated requirement is its cdhash, which changes on every build,
# so macOS silently stops honouring the grants. A certificate-based signature's requirement
# names the certificate and identifier instead, which stay the same across builds.
# Identity: $WINIME_SIGN_IDENTITY if set, else the first "Developer ID Application" (or
# "Apple Development") identity in the keychain, else ad-hoc as a last resort.
IDENTITY="${WINIME_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  IDENTITY=$(security find-identity -v -p codesigning \
    | grep -E '"(Developer ID Application|Apple Development):' | head -1 | awk '{print $2}' || true)
fi
if [ -z "$IDENTITY" ]; then
  echo "warning: no signing identity found; signing ad-hoc. Permission grants will reset on every rebuild." >&2
  IDENTITY="-"
fi
# --timestamp=none keeps local builds working offline; this build is not for notarized distribution.
codesign --force --sign "$IDENTITY" --timestamp=none --identifier local.kappei.WinIME "$APP"

mkdir -p "$HOME/Applications"
pkill -x WinIME 2>/dev/null || true
rm -rf "$HOME/Applications/WinIME.app"
cp -R "$APP" "$HOME/Applications/"
echo "Installed: $HOME/Applications/WinIME.app"
