#!/bin/bash
# Receives files through the real iPad and macOS code. Needs no iPad or VM.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d /private/tmp/vminbox.XXXXXX)"
trap 'rm -rf "${T:?}"' EXIT
xcrun clang -fblocks -Wall -Wextra -Werror -Wno-deprecated-declarations \
    "-DVM_AIRDROP_INBOX=\"$T/transfer/.VirtualMac-Inbox\"" \
    "-DVM_AIRDROP_DOWNLOADS=\"$T/Downloads\"" \
    -I "$ROOT/vz/host" -I "$ROOT/vz/guest" -framework AppKit -framework UserNotifications \
    "$ROOT/scripts/tests/test-guest-inbox.m" "$ROOT/vz/host/VZGuestInbox.m" \
    "$ROOT/vz/guest/VMAirDropInbox.m" -o "$T/test"
"$T/test" "$T"
