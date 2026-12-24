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
#   scripts/release.sh --self-test-archs
#     Checks the universal-architecture parser against real lipo output:
#     a cc-built universal binary must pass and its thin arm64 slice must fail.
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
#                            https://downloads.lingospeak.ai (bucket lingospeak-downloads).
#                            When set, the snippet points at the mirror and publishing
#                            uploads there too; when unset, the snippet points at the
#                            GitHub release asset and no mirror upload happens.
#   MIRROR_BUCKET            R2 bucket for the mirror upload. Default lingospeak-downloads.
#   LSW_DOWNLOADS_R2_ACCESS_KEY_ID, LSW_DOWNLOADS_R2_SECRET_ACCESS_KEY
#                            Bucket-scoped R2 credentials for the mirror upload,
#                            supplied via Fort at runtime (names only here; values are
#                            never printed, logged, or committed). The script maps them
#                            to AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY for the aws cli
#                            call only. LSW_DOWNLOADS_R2_ACCESS_KEY_SECRET is accepted
#                            as an alias for the secret name.
#   LSW_DOWNLOADS_R2_ENDPOINT  S3 endpoint of the R2 account, for example
#                            https://<account-id>.r2.cloudflarestorage.com. Required for
#                            a mirror upload; set LSW_DOWNLOADS_R2_ACCOUNT_ID instead and
#                            the endpoint is built from it. The endpoint is non-secret
#                            configuration kept beside the credentials in Fort; it is
#                            deliberately not derived from any account token, so a
#                            mirror upload never needs account-level credentials.
#   AWS_CLI                  aws binary for the mirror upload. Default: aws on PATH.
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

mirror_endpoint() {
  if [ -n "${LSW_DOWNLOADS_R2_ENDPOINT:-}" ]; then
    printf '%s' "$LSW_DOWNLOADS_R2_ENDPOINT"
  elif [ -n "${LSW_DOWNLOADS_R2_ACCOUNT_ID:-}" ]; then
    printf 'https://%s.r2.cloudflarestorage.com' "$LSW_DOWNLOADS_R2_ACCOUNT_ID"
  else
    echo "error: a mirror upload needs LSW_DOWNLOADS_R2_ENDPOINT (https://<account-id>.r2.cloudflarestorage.com) or LSW_DOWNLOADS_R2_ACCOUNT_ID in the environment" >&2
    return 1
  fi
}

check_mirror_env() {
  # Fails naming the missing variable; prints nothing secret. Used before any
  # network call, including on --dry-run, so a misconfigured shell stops here.
  if ! command -v "${AWS_CLI:-aws}" >/dev/null 2>&1; then
    echo "error: aws cli not found (${AWS_CLI:-aws}); install aws-cli or set AWS_CLI" >&2
    return 1
  fi
  if [ -z "${LSW_DOWNLOADS_R2_ACCESS_KEY_ID:-}" ] || { [ -z "${LSW_DOWNLOADS_R2_SECRET_ACCESS_KEY:-}" ] && [ -z "${LSW_DOWNLOADS_R2_ACCESS_KEY_SECRET:-}" ]; }; then
    echo "error: a mirror upload needs LSW_DOWNLOADS_R2_ACCESS_KEY_ID and LSW_DOWNLOADS_R2_SECRET_ACCESS_KEY in the environment (via Fort)" >&2
    return 1
  fi
  mirror_endpoint >/dev/null
}

mirror_upload() {
  # $1 = zip, $2 = s3 uri. Credentials reach the aws cli only through its
  # environment; they are never echoed or written to a file.
  local endpoint
  check_mirror_env || return 1
  endpoint="$(mirror_endpoint)"
  AWS_ACCESS_KEY_ID="$LSW_DOWNLOADS_R2_ACCESS_KEY_ID" \
  AWS_SECRET_ACCESS_KEY="${LSW_DOWNLOADS_R2_SECRET_ACCESS_KEY:-${LSW_DOWNLOADS_R2_ACCESS_KEY_SECRET:-}}" \
  AWS_DEFAULT_REGION=auto \
  "${AWS_CLI:-aws}" --endpoint-url "$endpoint" s3 cp "$1" "$2" \
    --content-type=application/zip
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
    echo "- macOS 14 and iOS 17 minimums; the XCFramework carries macOS universal (arm64 and x86_64) plus iOS device (arm64) and simulator (arm64 and x86_64) slices, avatar-only on iOS; the voice agent remains macOS-only."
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

pinned_checksum() {
  # The binary checksum committed at HEAD, where the release tag will point.
  # The working tree is not read here: an uncommitted Package.swift edit must
  # not bless a zip that the tagged commit would reject, or the reverse.
  git -C "$ROOT" show HEAD:Package.swift 2>/dev/null \
    | grep -o 'checksum: "[0-9a-f]*"' | head -n 1 | sed 's/.*checksum: "//; s/"$//'
}

verify_pinned_checksum() {
  # $1 = zip sha256. Fails unless Package.swift at HEAD pins exactly this zip,
  # so a stale or wrong zip is refused before the mirror upload (which
  # overwrites the public object) and before any tag or release is created.
  local expected
  expected="$(pinned_checksum || true)"
  if ! printf '%s' "$expected" | grep -Eq '^[0-9a-f]{64}$'; then
    echo "error: Package.swift at HEAD carries no 64-hex binary checksum; merge the snippet before publishing" >&2
    return 1
  fi
  if [ "$1" != "$expected" ]; then
    echo "error: zip sha256 $1 does not match the Package.swift checksum at HEAD ($expected); refusing to publish" >&2
    return 1
  fi
}

publish() {
  # $1 = zip, $2 = zip sha256, $3 = runtime commit
  local slug target notes bucket murl
  # The build-mode dry run is step 1 of the flow: it builds and prints the
  # snippet for a Package.swift that still pins the previous zip, so only a
  # run that would actually publish (or preview a publish) is verified.
  if [ "$DRY_RUN" = 0 ] || [ "$MODE" = "publish" ]; then
    verify_pinned_checksum "$2"
  fi
  slug="$(repo_slug)"
  target="$(git -C "$ROOT" rev-parse HEAD)"
  bucket="$(mirror_bucket)"
  notes="$(mktemp)"
  write_notes "$1" "$2" "$3" "$target" >"$notes"
  if [ "$DRY_RUN" = 1 ]; then
    echo "dry run: would run from $ROOT at $target:"
    if [ -n "${MIRROR_BASE_URL:-}" ]; then
      check_mirror_env
      murl="$(mirror_url)"
      echo "  ${AWS_CLI:-aws} --endpoint-url $(mirror_endpoint) s3 cp \"$1\" \\"
      echo "    s3://$bucket/releases/$TAG_NAME/$ZIP_NAME --content-type=application/zip"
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
    mirror_upload "$1" "s3://$bucket/releases/$TAG_NAME/$ZIP_NAME"
    echo "mirror: $murl (sha256 $2)"
  fi
  (cd "$ROOT" && gh release create "$TAG_NAME" --repo "$slug" --target "$target" \
    --title "LingoSpeak Swift SDK $TAG_NAME" --notes-file "$notes" "$1")
  /bin/rm -f "$notes"
  echo "published: https://github.com/$slug/releases/tag/$TAG_NAME"
}

arch_list_is_universal() {
  # $1 = whitespace-separated architecture list as printed by `lipo -archs`.
  # Returns 0 only when both arm64 and x86_64 appear as whole words, in any
  # order and with any spacing. lipo separates architectures with single
  # spaces; parse the words instead of matching a literal string so the
  # check does not depend on that spacing.
  local arch have_arm64=0 have_x86_64=0
  # Word splitting of $1 is the parse.
  for arch in $1; do
    case "$arch" in
      arm64) have_arm64=1 ;;
      x86_64) have_x86_64=1 ;;
    esac
  done
  [ "$have_arm64" = 1 ] && [ "$have_x86_64" = 1 ]
}

self_test_archs() {
  # Exercises arch_list_is_universal on hand-written lists (either order,
  # irregular spacing, thin lists) and on real lipo output: a universal
  # binary built with cc for both architectures, and the thin arm64 slice
  # lipo extracts from it. Exits non-zero if any case disagrees.
  local failures=0 tmp universal thin archs
  expect_universal() {
    if arch_list_is_universal "$1"; then
      echo "self-test: ok, universal: [$1]"
    else
      echo "self-test: FAIL, expected universal: [$1]" >&2
      failures=$((failures + 1))
    fi
  }
  expect_not_universal() {
    if arch_list_is_universal "$1"; then
      echo "self-test: FAIL, expected not universal: [$1]" >&2
      failures=$((failures + 1))
    else
      echo "self-test: ok, not universal: [$1]"
    fi
  }
  expect_universal "x86_64 arm64"
  expect_universal "arm64 x86_64"
  expect_universal "arm64  x86_64"
  expect_not_universal "arm64"
  expect_not_universal "x86_64"
  expect_not_universal "arm64 arm64"
  expect_not_universal ""
  if ! command -v cc >/dev/null 2>&1; then
    echo "self-test: FAIL, cc not found; cannot build a real universal binary" >&2
    return 1
  fi
  tmp="$(mktemp -d)"
  universal="$tmp/universal"
  thin="$tmp/thin"
  printf 'int main(void) { return 0; }\n' >"$tmp/main.c"
  if ! cc -arch arm64 -arch x86_64 "$tmp/main.c" -o "$universal" 2>"$tmp/cc.log"; then
    echo "self-test: FAIL, cc could not build a universal binary:" >&2
    cat "$tmp/cc.log" >&2
    /bin/rm -rf "$tmp"
    return 1
  fi
  archs="$(lipo -archs "$universal")"
  echo "self-test: lipo -archs on the universal binary: $archs"
  expect_universal "$archs"
  if ! lipo "$universal" -thin arm64 -output "$thin"; then
    echo "self-test: FAIL, lipo could not extract the thin arm64 slice" >&2
    /bin/rm -rf "$tmp"
    return 1
  fi
  archs="$(lipo -archs "$thin")"
  echo "self-test: lipo -archs on the thin slice: $archs"
  expect_not_universal "$archs"
  /bin/rm -rf "$tmp"
  if [ "$failures" -gt 0 ]; then
    echo "self-test: $failures case(s) failed" >&2
    return 1
  fi
  echo "self-test: all cases passed"
  return 0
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
SELF_TEST_ARCHS=0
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
    --self-test-archs)
      SELF_TEST_ARCHS=1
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

if [ "$SELF_TEST_ARCHS" = 1 ]; then
  self_test_archs
  exit $?
fi

if [ -z "$VERSION" ]; then
  echo "error: a version argument is required (for example 0.1.0)" >&2
  usage
  exit 2
fi
BARE_VERSION="${VERSION#v}"
if ! printf '%s' "$BARE_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  echo "error: version must look like 0.1.0 or v0.1.0" >&2
  usage
  exit 2
fi
TAG_NAME="v$BARE_VERSION"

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
if ! arch_list_is_universal "$ARCHS"; then
  echo "error: expected a universal arm64+x86_64 library, got: $ARCHS" >&2
  exit 1
fi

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
