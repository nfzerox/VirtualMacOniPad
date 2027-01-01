#!/bin/bash
# Shares files to the real Share menu extension through macOS's own sharing
# service, with the real iPad-side code. Needs no iPad or VM. Registers a test
# copy of the extension while it runs; a small panel appears on screen.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d /private/tmp/vmshare.XXXXXX)"
ID=local.vmtest.share
APP="$T/Host.app"
APPEX="$APP/Contents/PlugIns/iPadAirDropShare.appex"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
host=
cleanup() {
    [[ -z "$host" ]] || kill "$host" 2>/dev/null || true
    pluginkit -r "$APPEX" 2>/dev/null || true
    "$LSREGISTER" -u "$APP" 2>/dev/null || true
    rm -rf "${T:?}"
}
trap cleanup EXIT
pass=0
check() {
    local name="$1"; shift
    if "$@"; then pass=$((pass + 1)); echo "ok   $name"
    else echo "FAIL $name" >&2; cat "$T/result" "$T/log" >&2 || true; exit 1; fi
}

mkdir -p "$T/share/Locked" "$T/share/Public" "$T/src/My Folder" "$APP/Contents/MacOS" "$APP/Contents/PlugIns"
printf hello > "$T/src/a file.txt"
mkdir "$T/src/other"; printf second > "$T/src/other/A File.txt"
printf inside > "$T/src/My Folder/inner.txt"
cp "$ROOT/assets/VirtualMacGuest.png" "$T/src/pic.png"
xcrun clang -fobjc-arc -Wall -Wextra -Werror -framework Cocoa \
    "$ROOT/scripts/tests/share-extension-driver.m" -o "$T/driver" & a=$!
xcrun clang -fblocks -Wall -Werror -framework Foundation -I "$ROOT/vz/host" \
    "$ROOT/scripts/tests/test-guest-share.m" "$ROOT/vz/host/VZGuestShare.m" -o "$T/host" & b=$!
wait $a; wait $b

# The shipped entitlements with the path moved.
python3 -I - "$T" "$ROOT/vz/guest/share/ShareExtension.entitlements" <<'PY'
import plistlib, sys
t, source = sys.argv[1:]
with open(source, "rb") as f: e = plistlib.load(f)
k = "com.apple.security.temporary-exception."
assert e[k + "files.absolute-path.read-write"] == ["/Volumes/My Shared Files/"]
e[k + "files.absolute-path.read-write"] = [t + "/share/"]
with open(t + "/test.entitlements", "wb") as f: plistlib.dump(e, f)
PY
printf '#define VM_SHARED_FILES "%s"\n' "$T/share" > "$T/test.h"
OUT="$APP/Contents/PlugIns" BUNDLE_ID=$ID.ext ENTITLEMENTS="$T/test.entitlements" \
    EXTRA_CFLAGS="-include $T/test.h" "$ROOT/vz/guest/share/build.sh"
printf 'int main(void){return 0;}' | xcrun clang -x c - -o "$APP/Contents/MacOS/Host"
plutil -create xml1 "$APP/Contents/Info.plist"
for pair in CFBundleIdentifier=$ID CFBundleExecutable=Host CFBundlePackageType=APPL \
    CFBundleName=VMShareTest CFBundleVersion=1 CFBundleShortVersionString=1.0; do
    plutil -insert "${pair%%=*}" -string "${pair#*=}" "$APP/Contents/Info.plist"
done
codesign --force --sign - "$APP"
"$LSREGISTER" -f "$APP"; pluginkit -a "$APPEX"; sleep 1
pluginkit -e use -i $ID.ext; sleep 1

STAGING="$T/share/Public/.VirtualMac-AirDrop"
# A link left in the folder's place must not be followed.
mkdir "$T/elsewhere"; touch "$T/elsewhere/keep"; ln -s "$T/elsewhere" "$STAGING"
"$T/host" "$T/log" "$T/share/Public" > "$T/host.out" & host=$!
for _ in $(seq 50); do [[ -d "$STAGING" && ! -L "$STAGING" ]] && break; sleep 0.1; done
check "folder made, link not followed" test -d "$STAGING" -a ! -L "$STAGING" -a -e "$T/elsewhere/keep"
send() { : > "$T/log"; "$T/driver" "Send with iPad AirDrop" "$T/result" "$@" > "$T/out"; }
result() { [[ "$(cat "$T/result")" == "$1" ]]; }
requests() { [[ "$(find "$STAGING" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" == "$1" ]]; }

send "$T/src/a file.txt" "$T/src/other/A File.txt" "$T/src/My Folder" "$T/src/pic.png"
check "files and a folder are shared" result shared
check "file arrives" grep -qx 'item a file.txt 5' "$T/log"
check "same name arrives under another" grep -qx 'item A File 2.txt 6' "$T/log"
check "folder arrives as a zip" grep -q '^item My Folder.zip ' "$T/log"
check "zip holds the folder" grep -q 'My Folder/inner.txt' \
    <(unzip -l "$(find "$STAGING" -name 'My Folder.zip')")
check "picture file arrives unchanged" grep -qx "item pic.png $(stat -f %z "$T/src/pic.png")" "$T/log"
check "sent files stay for a while" requests 1
send --image "$T/src/pic.png"
check "picture without a file is shared" result shared
check "it arrives as a PNG" grep -q 'PNG image data' <(file "$(find "$STAGING" -name Image.png)")
printf cancel > "$T/log.mode"
send "$T/src/a file.txt"; sleep 0.5
check "cancelled files are removed" requests 2
printf busy > "$T/log.mode"
send "$T/src/a file.txt"
check "a failure stays on screen" result timeout
check "and leaves nothing behind" requests 2

# Requests the extension never makes.
rm "$T/log.mode"; : > "$T/log"
bad() {
    local id; id="$(uuidgen)"
    mkdir "$STAGING/$id.tmp"; "$@" "$STAGING/$id.tmp"; mv "$STAGING/$id.tmp" "$STAGING/$id"
    for _ in $(seq 30); do [[ -e "$STAGING/$id.reply" ]] && break; sleep 0.1; done
    [[ "$(cat "$STAGING/$id.reply")" == bad_request && ! -e "$STAGING/$id" && ! -s "$T/log" ]]
}
link() { ln -s /etc/hosts "$1/hosts"; }
nested() { mkdir "$1/folder"; }
check "a symbolic link is refused" bad link
check "a folder inside is refused" bad nested
check "an empty request is refused" bad true
mkdir "$STAGING/not-a-request"; sleep 0.5
check "other names are ignored" test ! -s "$T/log" -a ! -e "$STAGING/not-a-request.reply"

kill "$host"; wait "$host" || true; host=
check "stopping keeps only files being sent" requests 2
send "$T/src/a file.txt"
check "without the iPad nothing is sent" result timeout
echo "PASS $pass checks"
