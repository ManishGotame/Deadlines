#!/bin/bash
# Builds Deadlines.app next to this script. Needs Xcode or the Command Line Tools
# (install with: xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"

APP="Deadlines.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"

echo "Compiling…"
swiftc -O -parse-as-library \
  -target "$(uname -m)-apple-macos13.0" \
  Sources/DeadlinesApp.swift \
  -o "$APP/Contents/MacOS/Deadlines"

# Ad-hoc signature so macOS remembers the Calendar permission.
codesign --force --sign - "$APP"

echo "Built $APP"
echo "Run it with:  open $APP"
echo "Or move it to Applications:  mv $APP /Applications/"
