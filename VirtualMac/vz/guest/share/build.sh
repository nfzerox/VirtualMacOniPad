#!/bin/bash
# Builds "$OUT/iPadAirDropShare.appex" (macOS Share menu extension).
# EXTRA_CFLAGS, ENTITLEMENTS and BUNDLE_ID are for the tests.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${OUT:-$HERE/build}"
APPEX="$OUT/iPadAirDropShare.appex"
rm -rf "${APPEX:?}"
mkdir -p "$APPEX/Contents/MacOS" "$APPEX/Contents/Resources"
cp "$HERE/Info.plist" "$APPEX/Contents/Info.plist"
if [[ -n "${BUNDLE_ID:-}" ]]; then
    plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$APPEX/Contents/Info.plist"
fi
if [[ -n "${ICON:-}" ]]; then cp "$ICON" "$APPEX/Contents/Resources/VirtualMac.icns"; fi
# An extension has no main(); Foundation supplies its entry point.
# shellcheck disable=SC2086
xcrun --sdk macosx clang -arch arm64 -fobjc-arc -fapplication-extension \
    -Wall -Wextra -Werror -mmacosx-version-min=12.0 ${EXTRA_CFLAGS:-} \
    -framework Cocoa -framework UniformTypeIdentifiers \
    -Wl,-e,_NSExtensionMain \
    "$HERE/ShareExtension.m" -o "$APPEX/Contents/MacOS/iPadAirDropShare"
xattr -cr "$APPEX"
codesign --force --sign - \
    --entitlements "${ENTITLEMENTS:-$HERE/ShareExtension.entitlements}" "$APPEX"
codesign --verify --strict "$APPEX"
