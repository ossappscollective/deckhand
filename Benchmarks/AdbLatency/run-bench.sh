#!/bin/bash
# The adb latency benchmark: runs it against every attached device (or the serials given),
# adds simulated USB and Wi-Fi profiles on emulators, and writes results/report.{html,md}.
set -euo pipefail
cd "$(dirname "$0")"

ADB="${DECKHAND_ADB:-$HOME/Library/Android/sdk/platform-tools/adb}"
if [ ! -x "$ADB" ]; then ADB="$(command -v adb)"; fi
export DECKHAND_ADB="$ADB"

swift build -c release 1>&2
BIN=.build/release/AdbLatencyBench

mkdir -p results
rm -f results/*.json

SERIALS=("$@")
if [ ${#SERIALS[@]} -eq 0 ]; then
    SERIALS=($("$ADB" devices | awk '$2 == "device" { print $1 }'))
fi
if [ ${#SERIALS[@]} -eq 0 ]; then
    echo "No devices are attached. Plug in a phone or start an emulator, then run this again." >&2
    exit 1
fi

for SERIAL in "${SERIALS[@]}"; do
    MODEL="$("$ADB" -s "$SERIAL" shell getprop ro.product.model | tr -d '\r')"
    echo "▸ $MODEL ($SERIAL), direct"
    "$BIN" bench --serial "$SERIAL" --label "$MODEL direct" --out "results/direct-$SERIAL.json"
    if [[ "$SERIAL" == emulator-* ]]; then
        echo "▸ $MODEL ($SERIAL), simulated USB (rtt +1 ms)"
        "$BIN" bench --serial "$SERIAL" --label "$MODEL sim USB" --rtt-ms 1 --out "results/sim-usb-$SERIAL.json"
        echo "▸ $MODEL ($SERIAL), simulated Wi-Fi (rtt +12 ms, 15 MiB/s)"
        "$BIN" bench --serial "$SERIAL" --label "$MODEL sim Wi-Fi" --rtt-ms 12 --bw-mibps 15 --out "results/sim-wifi-$SERIAL.json"
    else
        echo "  (simulated profiles skipped: a real link beats a simulated one)"
    fi
done

"$BIN" report results/*.json --html results/report.html --markdown results/report.md
echo
echo "Report: results/report.html (open it), results/report.md"
