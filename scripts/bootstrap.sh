#!/usr/bin/env bash
# Builds LingoSpeakCore.xcframework from the LingoSpeak runtime into Frameworks/.
#
# Usage: scripts/bootstrap.sh            (from any directory)
# The runtime checkout defaults to ~/Development/lingospeak-runtime; set LINGOSPEAK_RUNTIME to use
# another one.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME="${LINGOSPEAK_RUNTIME:-$HOME/Development/lingospeak-runtime}"
BUILD="$RUNTIME/scripts/build-xcframework.sh"
OUTPUT="$ROOT/Frameworks/LingoSpeakCore.xcframework"

if [ ! -f "$BUILD" ]; then
    echo "error: $BUILD does not exist; set LINGOSPEAK_RUNTIME to a lingospeak-runtime checkout" >&2
    exit 1
fi

mkdir -p "$ROOT/Frameworks"
"$BUILD" "$ROOT/Frameworks"

if [ ! -d "$OUTPUT" ]; then
    echo "error: the runtime build did not produce $OUTPUT" >&2
    exit 1
fi

echo "LingoSpeakCore.xcframework: $OUTPUT"
echo "size: $(du -sh "$OUTPUT" | cut -f1)"
