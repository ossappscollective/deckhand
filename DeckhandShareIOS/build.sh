#!/bin/sh
# Builds the app that gives iOS simulators Deckhand in the share sheet and in the Files app, and puts it, zipped, where Deckhand
# bundles it (Deckhand/DeckhandShareIOS.zip). Needs Xcode, no Xcode project: the app and its two extensions (a Share extension and a
# File Provider extension) are compiled with swiftc for the simulator and put together here. They are signed ad hoc, which is
# all a simulator asks. Deckhand unpacks the zip into its support folder and installs the app with `simctl install`.
set -eu
cd "$(dirname "$0")"
rm -rf build
mkdir -p build/stage
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
min=16.0
app=build/stage/DeckhandShare.app

# one executable for each architecture, joined into a universal one
compile() { # name, module, sources..., then optional flags after "--"
    name=$1; module=$2; shift 2
    for arch in arm64 x86_64; do
        xcrun --sdk iphonesimulator swiftc -swift-version 5 -O -target "$arch-apple-ios$min-simulator" -sdk "$sdk" \
            -module-name "$module" "$@" -o "build/$name-$arch"
    done
    lipo -create "build/$name-arm64" "build/$name-x86_64" -output "build/$name"
}

mkdir -p "$app/PlugIns/Share.appex" "$app/PlugIns/Files.appex"
compile app DeckhandShare Sources/App/main.swift Sources/Common/Link.swift
compile share DeckhandShareExtension -application-extension -parse-as-library \
    -Xlinker -e -Xlinker _NSExtensionMain Sources/Share/ShareViewController.swift Sources/Common/Link.swift
compile files DeckhandFilesExtension -application-extension -parse-as-library \
    -Xlinker -e -Xlinker _NSExtensionMain -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker Info/Files.entitlements \
    Sources/Files/FileProviderExtension.swift Sources/Common/Link.swift
cp build/app "$app/DeckhandShare"
cp build/share "$app/PlugIns/Share.appex/Share"
cp build/files "$app/PlugIns/Files.appex/Files"
cp Info/App.plist "$app/Info.plist"
# the app icon: actool makes Assets.car and says in a partial plist which icon the app has
xcrun actool Info/Assets.xcassets --compile "$app" --platform iphonesimulator --minimum-deployment-target "$min" \
    --app-icon AppIcon --output-partial-info-plist build/icon.plist --target-device iphone --target-device ipad > /dev/null
/usr/libexec/PlistBuddy -c "Merge build/icon.plist" "$app/Info.plist"
cp Info/Share.plist "$app/PlugIns/Share.appex/Info.plist"
cp Info/Files.plist "$app/PlugIns/Files.appex/Info.plist"
# ad hoc is all a simulator asks; the release workflow signs with the Developer ID instead, so the notary service finds nothing
# unsigned inside the archive
# (the Files extension keeps what it opens in an app group: a simulator reads the entitlement from the binary, a device-style
# signature carries it too)
for bundle in "$app/PlugIns/Share.appex" "$app/PlugIns/Files.appex" "$app"; do
    entitlements=
    [ "$bundle" = "$app/PlugIns/Files.appex" ] && entitlements="--entitlements Info/Files.entitlements"
    if [ -n "${DECKHAND_SHARE_SIGN_IDENTITY:-}" ]; then
        # DECKHAND_SIGN_KEYCHAIN pins the identity to one keychain: a Mac that has the certificate in its login keychain too
        # would otherwise answer "ambiguous"
        codesign --force --timestamp --options runtime $entitlements ${DECKHAND_SIGN_KEYCHAIN:+--keychain "$DECKHAND_SIGN_KEYCHAIN"} \
            --sign "$DECKHAND_SHARE_SIGN_IDENTITY" "$bundle"
    else
        codesign --force $entitlements --sign - "$bundle"
    fi
done
rm -f ../Deckhand/DeckhandShareIOS.zip
(cd build/stage && ditto -c -k --keepParent DeckhandShare.app ../../../Deckhand/DeckhandShareIOS.zip)
echo "Deckhand/DeckhandShareIOS.zip: $(wc -c < ../Deckhand/DeckhandShareIOS.zip) bytes"
