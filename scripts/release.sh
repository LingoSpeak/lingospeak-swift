#!/usr/bin/env bash
# Cuts a Swift SDK release: builds LingoSpeakCore.xcframework from the runtime, zips it,
# prints the Package.swift binaryTarget snippet, and (unless --dry-run) dual-publishes:
# the zip goes to the public mirror (when MIRROR_BASE_URL is set) and to the GitHub
# release with gh. Package.swift points at the mirror, because SwiftPM cannot fetch
# the private GitHub release asset unauthenticated.
#
# Usage:
#   scripts/release.sh [--dry-run] <version> [out-dir]
#   scripts/release.sh --publish-only <zip> <version>
#
# The normal two-step flow, because Package.swift must carry the zip's checksum before the
# release tag can point at a commit that resolves it:
#   1. scripts/release.sh --dry-run 0.1.0 out   # builds out/LingoSpeakCore.xcframework.zip,
#                                                # prints the binaryTarget snippet
#   2. Put the snippet in Package.swift, open a PR, merge it to main.
#   3. scripts/release.sh --publish-only out/LingoSpeakCore.xcframework.zip 0.1.0
#      Uploads the zip to the mirror first (when MIRROR_BASE_URL is set), then creates
#      tag v0.1.0 at the current swift HEAD (merged main) and the GitHub release on this
#      repository with the zip attached, in one gh command.
# Running without --dry-run and without --publish-only does steps 1 and 3 in one pass; use
# it only when Package.swift already carries this zip's checksum (a re-run of a cut release).
#
# Environment:
#   LINGOSPEAK_RUNTIME       runtime checkout to build from. Default: the sibling
#                            ../lingospeak-runtime, else ~/Development/lingospeak-runtime.
#   GH_REPO                  owner/repo for the release. Default: this checkout's origin
#                            as reported by gh.
#   LINGOSPEAK_RUNTIME_COMMIT  runtime commit recorded in the release notes. The build
#                            mode fills this in from the checkout; --publish-only reads it
#                            from here (the notes say "recorded at build time" when unset).
#   MIRROR_BASE_URL          public base URL of the downloads mirror, for example
#                            https://pub-<hash>.r2.dev (bucket lingospeak-downloads).
#                            When set, the snippet points at the mirror and publishing
#                            uploads there too; when unset, the snippet points at the
#                            GitHub release asset and no mirror upload happens.
#   MIRROR_BUCKET            R2 bucket for the mirror upload. Default lingospeak-downloads.
#   WRANGLER                 wrangler binary for the mirror upload. Default: wrangler on
#                            PATH. The operator supplies CLOUDFLARE_API_TOKEN and
#                            CLOUDFLARE_ACCOUNT_ID in the environment (via Fort in this
#                            project); this script never prints them.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAME="LingoSpeakCore"
ZIP_NAME="$NAME.xcframework.zip"

usage() {
  awk 'NR == 1 { next } /^set -euo pipefail/ { exit } { sub(/^# ?/, ""); print }' \
    "${BASH_SOURCE[0]}" >&2
}

mirror_bucket() {
  printf '%s' "${MIRROR_BUCKET:-lingospeak-downloads}"
}

mirror_url() {
  printf '%s/releases/%s/%s' "${MIRROR_BASE_URL%/}" "$TAG_NAME" "$ZIP_NAME"
}

sha256() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    sha256sum "$1" | cut -d' ' -f1
  fi
}

repo_slug() {
  if [ -n "${GH_REPO:-}" ]; then
    printf '%s\n' "$GH_REPO"
  else
    (cd "$ROOT" && gh repo view --json nameWithOwner -q .nameWithOwner)
  fi
}

write_notes() {
  # $1 = zip, $2 = zip sha256, $3 = runtime commit (may be empty), $4 = swift target sha
  local size
  size="$(stat -f '%z' "$1" 2>/dev/null || stat -c '%s' "$1")"
  {
    echo "LingoSpeak Swift SDK $TAG_NAME"
    echo
    echo "- Asset: \`$ZIP_NAME\` ($size bytes, sha256 \`$2\`), consumed by the remote"
    echo "  binaryTarget in \`Package.swift\` at this tag."
    echo "- macOS 14 minimum; one universal library (arm64 and x86_64, macOS slices only)."
    echo "- Swift tag target: \`$4\`"
    if [ -n "$3" ]; then
      echo "- Runtime build commit: \`$3\`, tagged \`$TAG_NAME\` in the runtime"
      echo "  repository (alignment by version string, recorded in both releases)."
    else
      echo "- Runtime build commit: recorded at build time (see the release PR)."
    fi
    if [ -n "${MIRROR_BASE_URL:-}" ]; then
      echo "- Mirror: \`$(mirror_url)\` (same bytes, sha256 \`$2\`); Package.swift"
      echo "  fetches from the mirror, so SwiftPM needs no GitHub auth for the binary."
      echo "  This repository stays private; git credentials are only needed to clone it."
    else
      echo "- This repository is private: SwiftPM's own fetch of the GitHub asset gets"
      echo "  a 404 even with git credentials or a ~/.netrc token (tested). Download"
      echo "  the asset with gh and verify it against the Package.swift checksum;"
      echo "  see the README Install section."
    fi
  }
}

publish() {
  # $1 = zip, $2 = zip sha256, $3 = runtime commit
  local slug target notes bucket murl
  slug="$(repo_slug)"
  target="$(git -C "$ROOT" rev-parse HEAD)"
  bucket="$(mirror_bucket)"
  notes="$(mktemp)"
  write_notes "$1" "$2" "$3" "$target" >"$notes"
  if [ "$DRY_RUN" = 1 ]; then
    echo "dry run: would run from $ROOT at $target:"
    if [ -n "${MIRROR_BASE_URL:-}" ]; then
      murl="$(mirror_url)"
      echo "  ${WRANGLER:-wrangler} r2 object put $bucket/releases/$TAG_NAME/$ZIP_NAME \\"
      echo "    --file=\"$1\" --content-type=application/zip --remote -y"
      echo "  mirror: $murl (sha256 $2)"
    fi
    echo "  gh release create $TAG_NAME --repo $slug --target $target \\"
    echo "    --title \"LingoSpeak Swift SDK $TAG_NAME\" --notes-file <notes> \"$1\""
    echo "release notes would be:"
    sed 's/^/  /' "$notes"
    /bin/rm -f "$notes"
    return 0
  fi
  if [ -n "${MIRROR_BASE_URL:-}" ]; then
    murl="$(mirror_url)"
    echo "mirror: uploading $1 to $bucket/releases/$TAG_NAME/$ZIP_NAME (sha256 $2)"
    "${WRANGLER:-wrangler}" r2 object put "$bucket/releases/$TAG_NAME/$ZIP_NAME" \
      --file="$1" --content-type=application/zip --remote -y
    echo "mirror: $murl (sha256 $2)"
  fi
  (cd "$ROOT" && gh release create "$TAG_NAME" --repo "$slug" --target "$target" \
    --title "LingoSpeak Swift SDK $TAG_NAME" --notes-file "$notes" "$1")
  /bin/rm -f "$notes"
  echo "published: https://github.com/$slug/releases/tag/$TAG_NAME"
}

check_zip() {
  # $1 = zip; fails unless it contains the xcframework. The listing is captured first:
  # piping it into grep -q under pipefail races the producer's SIGPIPE.
  local listing
  listing="$(unzip -l "$1")"
  case "$listing" in
    *"$NAME.xcframework/Info.plist"*) ;;
    *)
      echo "error: $1 does not contain $NAME.xcframework/Info.plist" >&2
      exit 1
      ;;
  esac
}

DRY_RUN=0
MODE="build"
OUT_DIR=""
VERSION=""
ZIP=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --publish-only)
      MODE="publish"
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      if [ "$MODE" = "publish" ]; then
        if [ -z "$ZIP" ]; then
          ZIP="$1"
        elif [ -z "$VERSION" ]; then
          VERSION="$1"
        else
          echo "error: unexpected argument $1" >&2
          usage
          exit 2
        fi
      else
        if [ -z "$VERSION" ]; then
          VERSION="$1"
        elif [ -z "$OUT_DIR" ]; then
          OUT_DIR="$1"
        else
          echo "error: unexpected argument $1" >&2
          usage
          exit 2
        fi
      fi
      shift
      ;;
  esac
done

if [ -z "$VERSION" ]; then
  echo "error: a version argument is required (for example 0.1.0)" >&2
  usage
  exit 2
fi
case "$VERSION" in
  v[0-9]*)
    TAG_NAME="$VERSION"
    ;;
  [0-9]*)
    TAG_NAME="v$VERSION"
    ;;
  *)
    echo "error: version must look like 0.1.0 or v0.1.0" >&2
    exit 2
    ;;
esac

if [ "$MODE" = "publish" ]; then
  if [ -z "$ZIP" ] || [ ! -f "$ZIP" ]; then
    echo "error: --publish-only needs an existing zip file as its first argument" >&2
    exit 2
  fi
  ZIP="$(cd "$(dirname "$ZIP")" && pwd)/$(basename "$ZIP")"
  check_zip "$ZIP"
  CHECKSUM="$(sha256 "$ZIP")"
  echo "zip: $ZIP"
  echo "sha256: $CHECKSUM"
  publish "$ZIP" "$CHECKSUM" "${LINGOSPEAK_RUNTIME_COMMIT:-}"
  exit 0
fi

RUNTIME="${LINGOSPEAK_RUNTIME:-}"
if [ -z "$RUNTIME" ]; then
  if [ -f "$ROOT/../lingospeak-runtime/scripts/build-xcframework.sh" ]; then
    RUNTIME="$ROOT/../lingospeak-runtime"
  else
    RUNTIME="$HOME/Development/lingospeak-runtime"
  fi
fi
BUILD="$RUNTIME/scripts/build-xcframework.sh"
if [ ! -f "$BUILD" ]; then
  echo "error: $BUILD does not exist; set LINGOSPEAK_RUNTIME to a lingospeak-runtime checkout" >&2
  exit 1
fi
RUNTIME_COMMIT="$(git -C "$RUNTIME" rev-parse HEAD)"
if [ -n "$(git -C "$RUNTIME" status --porcelain)" ]; then
  echo "error: the runtime checkout at $RUNTIME_COMMIT has uncommitted changes; commit or stash them for a reproducible release build" >&2
  exit 1
fi

if [ -z "$OUT_DIR" ]; then
  OUT_DIR="$(mktemp -d)"
  echo "out-dir: $OUT_DIR (kept; pass the zip to --publish-only after merging Package.swift)"
fi
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
ZIP="$OUT_DIR/$ZIP_NAME"
/bin/rm -f "$ZIP"

echo "runtime: $RUNTIME at $RUNTIME_COMMIT"
"$BUILD" "$OUT_DIR"
FRAMEWORK="$OUT_DIR/$NAME.xcframework"
if [ ! -d "$FRAMEWORK" ]; then
  echo "error: the runtime build did not produce $FRAMEWORK" >&2
  exit 1
fi
LIB_ALL="$(find "$FRAMEWORK" -name "lib$NAME.a" -type f)"
IFS= read -r LIB <<<"$LIB_ALL"
ARCHS="$(lipo -archs "$LIB")"
echo "library: $LIB ($ARCHS)"
case " $ARCHS " in
  *" arm64 "*" x86_64 "* | *" x86_64 "*" arm64 "*) ;;
  *)
    echo "error: expected a universal arm64+x86_64 library, got: $ARCHS" >&2
    exit 1
    ;;
esac

(cd "$OUT_DIR" && zip -r -q "$ZIP" "$NAME.xcframework")
check_zip "$ZIP"
CHECKSUM="$(sha256 "$ZIP")"
SIZE="$(stat -f '%z' "$ZIP" 2>/dev/null || stat -c '%s' "$ZIP")"
echo "zip: $ZIP ($SIZE bytes)"
echo "sha256: $CHECKSUM"

SLUG="$(repo_slug)"
if [ -n "${MIRROR_BASE_URL:-}" ]; then
  SNIPPET_URL="$(mirror_url)"
else
  SNIPPET_URL="https://github.com/$SLUG/releases/download/$TAG_NAME/$ZIP_NAME"
fi
cat <<EOF

Package.swift snippet (binaryTarget for $TAG_NAME):

        .binaryTarget(
            name: "$NAME",
            url: "$SNIPPET_URL",
            checksum: "$CHECKSUM"
        ),
EOF

if [ "$DRY_RUN" = 1 ]; then
  echo "dry run: built and checksummed only; nothing published."
  echo "next: put the snippet in Package.swift, merge to main, then run:"
  echo "  scripts/release.sh --publish-only $ZIP $VERSION"
  exit 0
fi

publish "$ZIP" "$CHECKSUM" "$RUNTIME_COMMIT"
