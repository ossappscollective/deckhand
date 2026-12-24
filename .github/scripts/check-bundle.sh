#!/bin/bash
# Checks a built Deckhand.app, so that a build with a broken or unsigned File Provider extension is never published.
#
#   check-bundle.sh Deckhand.app                      structure, versions and entitlements (any build, signed or not)
#   check-bundle.sh Deckhand.app --signed [TEAMID]    and the signatures of a release: Developer ID, hardened runtime, secure
#                                                     timestamp, the same team on the app and the extension, no get-task-allow
#
# The extension (Contents/PlugIns/DeckhandFileProvider.appex) is what Finder starts for the drive locations; the notary service
# rejects an archive in which any nested code is unsigned, signed without the hardened runtime or signed with get-task-allow.
set -euo pipefail

app="${1:?usage: check-bundle.sh <Deckhand.app> [--signed [TEAMID]]}"
signed=false
team="${3:-}"
[ "${2:-}" = "--signed" ] && signed=true

appex="$app/Contents/PlugIns/DeckhandFileProvider.appex"
failures=0
fail() { echo "::error::$*"; failures=$((failures + 1)); }
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }
# "true" when a signed bundle has that boolean entitlement switched on
entitlement() { codesign -d --entitlements :- "$1" 2>/dev/null | grep -aq "<key>$2</key><true/>" && echo true || true; }
details() { codesign -dvv "$1" 2>&1 || true; }

[ -d "$app" ] || { echo "::error::$app is not a folder"; exit 1; }
[ -d "$appex" ] || { echo "::error::The File Provider extension is not embedded: $appex is missing"; exit 1; }

# --- structure -------------------------------------------------------------------------------------------------------------
app_id=$(plist "$app" CFBundleIdentifier)
[ "$(plist "$appex" CFBundleIdentifier)" = "$app_id.FileProvider" ] \
  || fail "The extension's bundle identifier is '$(plist "$appex" CFBundleIdentifier)', not '$app_id.FileProvider' (the app only trusts that one)"
[ "$(plist "$appex" CFBundlePackageType)" = "XPC!" ] || fail "The extension's CFBundlePackageType is not XPC!"
[ "$(plist "$appex" NSExtension:NSExtensionPointIdentifier)" = "com.apple.fileprovider-nonui" ] \
  || fail "The extension's NSExtensionPointIdentifier is not com.apple.fileprovider-nonui"
principal=$(plist "$appex" NSExtension:NSExtensionPrincipalClass)
case "$principal" in
  ''|*'$('*) fail "The extension's principal class is '$principal' (an unresolved build setting?)" ;;
esac
executable="$appex/Contents/MacOS/$(plist "$appex" CFBundleExecutable)"
[ -x "$executable" ] || fail "The extension's executable is missing: $executable"
if [ -f "$executable" ] && ! grep -aq 'FileProviderExtension' "$executable"; then
  fail "The extension's executable does not contain its principal class"
fi
for key in CFBundleShortVersionString CFBundleVersion; do
  [ "$(plist "$app" "$key")" = "$(plist "$appex" "$key")" ] \
    || fail "$key differs: the app has '$(plist "$app" "$key")', the extension '$(plist "$appex" "$key")'"
done

# --- signatures and entitlements -------------------------------------------------------------------------------------------
codesign --verify --deep --strict --verbose=2 "$app" || fail "codesign --verify --deep --strict failed for the app"
codesign --verify --strict --verbose=2 "$appex" || fail "codesign --verify --strict failed for the extension"

# an extension has to be sandboxed, the app is not (it runs adb, a proxy and a loopback server)
[ "$(entitlement "$appex" com.apple.security.app-sandbox)" = "true" ] || fail "The extension is not signed with com.apple.security.app-sandbox"
[ "$(entitlement "$app" com.apple.security.app-sandbox)" != "true" ] || fail "The app is signed with com.apple.security.app-sandbox"

if [ "$signed" = true ]; then
  for bundle in "$app" "$appex"; do
    name=$(basename "$bundle")
    info=$(details "$bundle")
    grep -q '^Authority=Developer ID Application' <<< "$info" || fail "$name is not signed with a Developer ID Application identity"
    grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<< "$info" || fail "$name is signed without the hardened runtime"
    grep -q '^Timestamp=' <<< "$info" || fail "$name has no secure timestamp"
    [ "$(entitlement "$bundle" com.apple.security.get-task-allow)" != "true" ] || fail "$name is signed with com.apple.security.get-task-allow"
    found=$(sed -n 's/^TeamIdentifier=//p' <<< "$info")
    if [ -z "$found" ] || [ "$found" = "not set" ]; then
      fail "$name has no team identifier"
    elif [ -n "$team" ] && [ "$found" != "$team" ]; then
      fail "$name is signed by team $found, not $team"
    fi
    echo "$name: team $found"
  done
  [ "$(sed -n 's/^TeamIdentifier=//p' <<< "$(details "$app")")" = "$(sed -n 's/^TeamIdentifier=//p' <<< "$(details "$appex")")" ] \
    || fail "The app and the extension are signed by different teams (they only talk to a peer of their own team)"

  # any other loose Mach-O file would be unsigned code for the notary service
  while IFS= read -r file; do
    [ "$file" = "$app/Contents/MacOS/$(plist "$app" CFBundleExecutable)" ] && continue
    [ "$file" = "$executable" ] && continue
    file -b "$file" | grep -q 'Mach-O' || continue
    codesign --verify --strict "$file" 2>/dev/null || fail "${file#"$app"/} is Mach-O code that is not signed"
  done < <(find "$app" -type f -not -path '*/_CodeSignature/*')
fi

if [ "$failures" -gt 0 ]; then
  echo "::error::$failures problem(s) in $app"
  exit 1
fi
echo "$app: the File Provider extension is embedded$([ "$signed" = true ] && echo ' and signed for release') ($(plist "$app" CFBundleShortVersionString), build $(plist "$app" CFBundleVersion))"
