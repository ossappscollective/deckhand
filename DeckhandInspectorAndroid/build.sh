#!/bin/sh
# Builds the view inspector that Deckhand loads into debuggable Android apps, zipped where Deckhand bundles it
# (Deckhand/DeckhandAndroidInspector.zip): a dex (the inspector, in Java) and an agent library for each ABI (the few lines of
# C++ that `cmd activity attach-agent` loads, which load the dex). The zip also has the dex of the screen reader that Deckhand
# runs on a device while it records a flow (java/com/deckhand/hierarchy). Needs the Android SDK (ANDROID_HOME) with an NDK and
# build-tools; no Gradle. Nothing is installed in an app: Deckhand attaches it to a running one.
set -eu
cd "$(dirname "$0")"

sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [ -z "$sdk" ] && [ -f ../DeckhandHelper/local.properties ]; then
    sdk=$(sed -n 's/^sdk.dir=//p' ../DeckhandHelper/local.properties)
fi
: "${sdk:=$HOME/Library/Android/sdk}"
latest() { ls -1 "$1" 2>/dev/null | sort -V | tail -1; }
ndk="${ANDROID_NDK_HOME:-$sdk/ndk/$(latest "$sdk/ndk")}"
tools="$sdk/build-tools/$(latest "$sdk/build-tools")"
jar="$sdk/platforms/$(ls -1 "$sdk/platforms" | grep -E '^android-[0-9]+$' | sort -V | tail -1)/android.jar"
host=$(ls -1 "$ndk/toolchains/llvm/prebuilt" | head -1)
bin="$ndk/toolchains/llvm/prebuilt/$host/bin"
test -d "$ndk" && test -x "$tools/d8" && test -f "$jar" || { echo "Needs an Android SDK with an NDK, build-tools and a platform (ANDROID_HOME)" >&2; exit 1; }

rm -rf build
mkdir -p build/classes build/dex build/stage/lib
javac --release 8 -Xlint:-options -cp "$jar" -d build/classes java/com/deckhand/inspector/*.java
"$tools/d8" --lib "$jar" --min-api 26 --output build/dex build/classes/com/deckhand/inspector/*.class
cp build/dex/classes.dex build/stage/inspector.dex

# the screen reader: its own dex, because it is not loaded into an app but run by `app_process` as the shell
mkdir -p build/hierarchy-classes build/hierarchy-dex
javac --release 8 -Xlint:-options -cp "$jar" -d build/hierarchy-classes java/com/deckhand/hierarchy/*.java
"$tools/d8" --lib "$jar" --min-api 26 --output build/hierarchy-dex build/hierarchy-classes/com/deckhand/hierarchy/*.class
cp build/hierarchy-dex/classes.dex build/stage/hierarchy.dex

for target in arm64-v8a:aarch64-linux-android29 x86_64:x86_64-linux-android29 armeabi-v7a:armv7a-linux-androideabi29 x86:i686-linux-android29; do
    abi=${target%%:*}
    triple=${target##*:}
    mkdir -p "build/stage/lib/$abi"
    # no C++ runtime: the app has not got ours, and the agent needs none
    "$bin/$triple-clang++" -shared -fPIC -Os -fno-exceptions -fno-rtti -Wl,-z,max-page-size=16384 \
        -o "build/stage/lib/$abi/libdeckhand_agent.so" agent/agent.cpp -llog
done

rm -f ../Deckhand/DeckhandAndroidInspector.zip
(cd build/stage && zip -q -r -X ../../../Deckhand/DeckhandAndroidInspector.zip inspector.dex hierarchy.dex lib)
echo "Deckhand/DeckhandAndroidInspector.zip: $(wc -c < ../Deckhand/DeckhandAndroidInspector.zip) bytes"
