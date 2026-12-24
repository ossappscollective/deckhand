#!/bin/sh
# Compiles the shared XPC file and the extension's plumbing with the self-test and runs it.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -swift-version 5 -O "$here/../Shared/DriveProviderXPC.swift" "$here/../AppLink.swift" "$here/../ControlService.swift" \
    "$here/../Errors.swift" "$here/../ItemAdapter.swift" "$here/../../Deckhand/Drive/DriveProviderHostError.swift" "$here/../../Deckhand/Drive/EndpointHandoutThrottle.swift" "$here/main.swift" -o "$out/xpc-selftest"
# the extension only talks to a peer that is Deckhand: this process is signed as it, so that it is
app=$(sed -n 's/.*appBundleIdentifier = "\(.*\)"/\1/p' "$here/../Shared/DriveProviderXPC.swift")
codesign --force --sign - --identifier "$app" "$out/xpc-selftest" 2>/dev/null
"$out/xpc-selftest"
