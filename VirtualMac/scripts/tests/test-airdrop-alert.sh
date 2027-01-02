#!/bin/bash

set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$(mktemp -d)"
trap 'rm -rf "${OUT:?}"' EXIT

xcrun --sdk macosx clang -fno-objc-arc -fblocks -Wall -Wextra -Werror \
    -fsanitize=address,undefined -framework Foundation \
    "$ROOT/scripts/tests/test-airdrop-alert.m" \
    "$ROOT/vz/tweak/VZAirDropAlert.m" -o "$OUT/test"
"$OUT/test"
