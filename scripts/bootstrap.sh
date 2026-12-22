#!/usr/bin/env bash
# Builds LingoSpeakCore.xcframework from the LingoSpeak runtime into Frameworks/.
#
# Usage: LINGOSPEAK_RUNTIME=/path/to/lingospeak-runtime scripts/bootstrap.sh
# The runtime checkout must be given explicitly through LINGOSPEAK_RUNTIME;
# there is no default path.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME="${LINGOSPEAK_RUNTIME:-}"
if [ -z "$RUNTIME" ]; then
    echo "error: set LINGOSPEAK_RUNTIME to a lingospeak-runtime checkout" >&2
    exit 1
fi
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
