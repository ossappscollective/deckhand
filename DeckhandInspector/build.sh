#!/bin/sh
# Builds the view inspector that Deckhand loads into iOS simulators, and puts it, zipped, where Deckhand bundles it
# (Deckhand/DeckhandInspector.zip). Needs Xcode. It is zipped because it is built for the iOS simulator: Xcode would try to
# link a .dylib in the app's folder into the Mac app. Deckhand unpacks it into its support folder before a simulator loads
# it. The linker signs it ad hoc, which is what a simulator's dyld wants: do not sign it again (the release workflow signs it
# with the Developer ID before zipping it, for notarization, when it has the identity).
set -eu
cd "$(dirname "$0")"
mkdir -p build
xcrun --sdk iphonesimulator clang -dynamiclib -fobjc-arc -Os \
    -arch arm64 -arch x86_64 -mios-simulator-version-min=15.0 \
    -framework Foundation -framework CoreGraphics \
    -install_name @rpath/DeckhandInspector.dylib \
    -o build/DeckhandInspector.dylib inspector.m
if [ -n "${DECKHAND_INSPECTOR_SIGN_IDENTITY:-}" ]; then
    # DECKHAND_SIGN_KEYCHAIN pins the identity to one keychain: a Mac that has the certificate in its login keychain too would
    # otherwise answer "ambiguous"
    codesign --force --timestamp ${DECKHAND_SIGN_KEYCHAIN:+--keychain "$DECKHAND_SIGN_KEYCHAIN"} \
        --sign "$DECKHAND_INSPECTOR_SIGN_IDENTITY" build/DeckhandInspector.dylib
fi
rm -f ../Deckhand/DeckhandInspector.zip
(cd build && zip -q -X ../../Deckhand/DeckhandInspector.zip DeckhandInspector.dylib)
echo "Deckhand/DeckhandInspector.zip: $(wc -c < ../Deckhand/DeckhandInspector.zip) bytes"
