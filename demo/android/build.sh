#!/bin/sh
# Builds the Android demo app: demo/android/ShopDemo.apk, then: adb install -r ShopDemo.apk
# Needs a JDK 17 or 21 (JAVA_HOME) and the Android SDK (ANDROID_HOME, or sdk.dir in local.properties).
set -eu
cd "$(dirname "$0")"
./gradlew --no-daemon -q :app:assembleRelease
cp app/build/outputs/apk/release/app-release.apk ShopDemo.apk
echo "demo/android/ShopDemo.apk: $(wc -c < ShopDemo.apk) bytes"
