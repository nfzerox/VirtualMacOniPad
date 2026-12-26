#!/bin/bash
# Run inside the macOS guest with Command Line Tools. No host access needed.
# Default: fail on a broken round trip or wrong bitstream profile.
# --require-hardware: also fail if any strict encode or decode fails.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -O2 \
    -framework Foundation -framework VideoToolbox -framework CoreVideo \
    -framework CoreMedia "$root/tests/guest-video.m" -o "$out/guest-video"
"$out/guest-video" "$@"
