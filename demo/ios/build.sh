#!/bin/sh
# Builds ShopDemo.app for the iOS Simulator (Apple silicon) with swiftc, so there is no Xcode project to keep.
# Usage: demo/ios/build.sh [output dir]   then: xcrun simctl install booted <output>/ShopDemo.app
set -eu
cd "$(dirname "$0")"
OUT="${1:-build}"
APP="$OUT/ShopDemo.app"
rm -rf "$APP" && mkdir -p "$APP"
xcrun --sdk iphonesimulator swiftc -parse-as-library -O \
  -target arm64-apple-ios17.0-simulator \
  -o "$APP/ShopDemo" Sources/*.swift
cp Info.plist "$APP/Info.plist"
codesign --force --sign - "$APP"
echo "$APP"
