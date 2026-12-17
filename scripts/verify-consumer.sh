#!/usr/bin/env bash
# Verifies the published Swift SDK the way a fresh consumer gets it: the pinned
# LingoSpeakCore zip is fetched and checked against the checksum in Package.swift,
# its slices are recorded, and a scratch consumer package is built against this
# checkout and run offline (no device, microphone, speaker, credential or avatar
# package). The probe only reads the SDK and runtime versions and clears the
# credential through the C library; it never opens an engine or a voice agent.
#
# Usage:
#   scripts/verify-consumer.sh [--offline] [--keep-work] [--work-dir DIR]
#                              [--zip FILE] [--report FILE] [--probe-timeout SECONDS]
#
# The work dir is a scratch directory (a fresh mktemp dir unless --work-dir is
# given). It holds the fetched zip, the unpacked xcframework, the report's slice
# data and the consumer package; it is removed on exit unless --keep-work or
# --work-dir is given. The JSON report is written outside the work dir so it
# survives cleanup (default: a fresh mktemp file under ${TMPDIR:-/tmp}, so a
# pre-planted symlink at a predictable /tmp name cannot redirect the write).
# The exit status is non-zero when any step fails; the report is written either
# way and names every failed step.
#
# Environment:
#   LINGOSPEAK_CORE_ZIP       existing zip file to verify instead of downloading
#                             (same effect as --zip). Its sha256 must still equal
#                             the checksum pinned in Package.swift.
#   LINGOSPEAK_CONSUMER_WORK  scratch work dir (same effect as --work-dir).
#   LINGOSPEAK_CONSUMER_REPORT report file (same effect as --report).
#
# Offline runs: with --offline the script never downloads. It uses --zip (or
# LINGOSPEAK_CORE_ZIP), a zip already fetched into the work dir, and then builds
# the consumer with swift build --skip-update. The remote binary target still
# resolves through SwiftPM's shared artifact cache, so a fully cold machine
# needs one online run (or a seeded cache) before --offline can build. The zip
# fetch and checksum check themselves are cache-independent.
#
# Prerequisites: swift, curl (unless --offline or --zip), unzip, lipo, python3
# (stdlib only, for the plist and report steps). No network, device, microphone,
# speaker, credential, voice model or avatar package is needed to run the probe.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
  awk 'NR == 1 { next } /^set -euo pipefail/ { exit } { sub(/^# ?/, ""); print }' \
    "${BASH_SOURCE[0]}" >&2
}

sha256() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    sha256sum "$1" | cut -d' ' -f1
  fi
}

file_size() {
  stat -f '%z' "$1" 2>/dev/null || stat -c '%s' "$1"
}

iso_now() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

OFFLINE=0
KEEP_WORK=0
WORK_DIR_ARG="${LINGOSPEAK_CONSUMER_WORK:-}"
ZIP_ARG="${LINGOSPEAK_CORE_ZIP:-}"
REPORT_ARG="${LINGOSPEAK_CONSUMER_REPORT:-}"
PROBE_TIMEOUT=60

while [ $# -gt 0 ]; do
  case "$1" in
    --offline)
      OFFLINE=1
      shift
      ;;
    --keep-work)
      KEEP_WORK=1
      shift
      ;;
    --work-dir)
      [ $# -ge 2 ] || { echo "error: --work-dir needs a directory" >&2; exit 2; }
      WORK_DIR_ARG="$2"
      shift 2
      ;;
    --zip)
      [ $# -ge 2 ] || { echo "error: --zip needs a file" >&2; exit 2; }
      ZIP_ARG="$2"
      shift 2
      ;;
    --report)
      [ $# -ge 2 ] || { echo "error: --report needs a file" >&2; exit 2; }
      REPORT_ARG="$2"
      shift 2
      ;;
    --probe-timeout)
      [ $# -ge 2 ] || { echo "error: --probe-timeout needs seconds" >&2; exit 2; }
      PROBE_TIMEOUT="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "error: unexpected argument $1" >&2
      usage
      exit 2
      ;;
  esac
done

case "$PROBE_TIMEOUT" in
  *[!0-9]* | "")
    echo "error: --probe-timeout must be a whole number of seconds" >&2
    exit 2
    ;;
esac

if [ -n "$WORK_DIR_ARG" ]; then
  WORK="$WORK_DIR_ARG"
  KEEP_WORK=1
else
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/lingospeak-consumer-verify.XXXXXXXX")"
fi
mkdir -p "$WORK"

if [ -n "$REPORT_ARG" ]; then
  REPORT="$REPORT_ARG"
else
  REPORT="$(mktemp "${TMPDIR:-/tmp}/lingospeak-consumer-report-XXXXXXXX")"
fi

FAILED_STEPS=""

record_fail() {
  if [ -z "$FAILED_STEPS" ]; then
    FAILED_STEPS="$1"
  else
    FAILED_STEPS="$FAILED_STEPS|$1"
  fi
  echo "fail: $1" >&2
}

# Report fields, filled in as the steps run.
PINNED_URL=""
PINNED_SUM=""
ZIP_SOURCE="none"
ZIP_FILE=""
ZIP_SHA=""
ZIP_SIZE=""
ZIP_OK=""
SLICES_JSON="$WORK/slices.json"
SLICE_CHECK="not-run"
BUILD_OK=""
BUILD_EXIT=""
BUILD_SECS=""
BUILD_LOG="$WORK/consumer-build.log"
PROBE_EXIT=""
PROBE_SECS=""
PROBE_OUT="$WORK/probe.stdout.txt"
PROBE_ERR="$WORK/probe.stderr.txt"
STARTUP_OK=""
TEARDOWN_OK=""
REPORT_WRITTEN=0

write_report() {
  [ "$REPORT_WRITTEN" = 1 ] && return 0
  REPORT_WRITTEN=1
  local result="pass"
  [ -n "$FAILED_STEPS" ] && result="fail"
  mkdir -p "$(dirname "$REPORT")"
  if command -v python3 >/dev/null 2>&1; then
    R_GENERATED_AT="$(iso_now)" \
    R_RESULT="$result" \
    R_FAILED_STEPS="$FAILED_STEPS" \
    R_OFFLINE="$OFFLINE" \
    R_WORK="$WORK" \
    R_PINNED_URL="$PINNED_URL" \
    R_PINNED_SUM="$PINNED_SUM" \
    R_ZIP_SOURCE="$ZIP_SOURCE" \
    R_ZIP_FILE="$ZIP_FILE" \
    R_ZIP_SHA="$ZIP_SHA" \
    R_ZIP_SIZE="$ZIP_SIZE" \
    R_ZIP_OK="$ZIP_OK" \
    R_SLICES_JSON="$SLICES_JSON" \
    R_SLICE_CHECK="$SLICE_CHECK" \
    R_BUILD_OK="$BUILD_OK" \
    R_BUILD_EXIT="$BUILD_EXIT" \
    R_BUILD_SECS="$BUILD_SECS" \
    R_BUILD_LOG="$BUILD_LOG" \
    R_PROBE_EXIT="$PROBE_EXIT" \
    R_PROBE_SECS="$PROBE_SECS" \
    R_PROBE_OUT="$PROBE_OUT" \
    R_PROBE_ERR="$PROBE_ERR" \
    R_STARTUP_OK="$STARTUP_OK" \
    R_TEARDOWN_OK="$TEARDOWN_OK" \
    python3 - <<'PYEOF'
import json
import os


def env(name):
    return os.environ.get(name, "")


def as_bool(value):
    if value == "1" or value == "true":
        return True
    if value == "" or value == "0" or value == "false":
        return False
    return value


def as_int(value):
    try:
        return int(value)
    except ValueError:
        return None


slices = []
slices_path = env("R_SLICES_JSON")
if slices_path and os.path.isfile(slices_path):
    with open(slices_path, encoding="utf-8") as handle:
        slices = json.load(handle)

probe = {}
probe_out = env("R_PROBE_OUT")
if probe_out and os.path.isfile(probe_out):
    with open(probe_out, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            line = line.strip()
            if line.startswith("probe ") and "=" in line:
                key, _, value = line[len("probe "):].partition("=")
                probe[key.strip()] = value.strip()

failed = [step for step in env("R_FAILED_STEPS").split("|") if step]

report = {
    "schema_version": 1,
    "generated_at": env("R_GENERATED_AT"),
    "offline": as_bool(env("R_OFFLINE")),
    "work_dir": env("R_WORK"),
    "result": env("R_RESULT"),
    "failed_steps": failed,
    "pinned": {
        "url": env("R_PINNED_URL"),
        "checksum": env("R_PINNED_SUM"),
    },
    "zip": {
        "source": env("R_ZIP_SOURCE"),
        "path": env("R_ZIP_FILE"),
        "sha256": env("R_ZIP_SHA"),
        "size_bytes": as_int(env("R_ZIP_SIZE")),
        "checksum_ok": as_bool(env("R_ZIP_OK")),
    },
    "slices": slices,
    "slice_check": env("R_SLICE_CHECK"),
    "consumer": {
        "build_ok": as_bool(env("R_BUILD_OK")),
        "build_exit_code": as_int(env("R_BUILD_EXIT")),
        "build_seconds": as_int(env("R_BUILD_SECS")),
        "build_log": env("R_BUILD_LOG"),
    },
    "probe": {
        "startup_ok": as_bool(env("R_STARTUP_OK")),
        "teardown_ok": as_bool(env("R_TEARDOWN_OK")),
        "exit_code": as_int(env("R_PROBE_EXIT")),
        "seconds": as_int(env("R_PROBE_SECS")),
        "sdk_version": probe.get("sdk_version", ""),
        "runtime_version": probe.get("runtime_version", ""),
        "credential_clear_call": probe.get("credential_clear_call", ""),
        "ui_type": probe.get("ui_type", ""),
        "options_metering": probe.get("options_metering", ""),
        "stdout": env("R_PROBE_OUT"),
        "stderr": env("R_PROBE_ERR"),
    },
}

with open(os.environ["REPORT_PATH"], "w", encoding="utf-8") as handle:
    json.dump(report, handle, indent=2, sort_keys=False)
    handle.write("\n")
PYEOF
  else
    {
      echo "result=$result"
      echo "failed_steps=$FAILED_STEPS"
      echo "pinned_url=$PINNED_URL"
      echo "pinned_checksum=$PINNED_SUM"
      echo "zip_source=$ZIP_SOURCE"
      echo "zip_sha256=$ZIP_SHA"
      echo "zip_size_bytes=$ZIP_SIZE"
      echo "zip_checksum_ok=$ZIP_OK"
      echo "slice_check=$SLICE_CHECK"
      echo "consumer_build_ok=$BUILD_OK"
      echo "consumer_build_exit_code=$BUILD_EXIT"
      echo "probe_startup_ok=$STARTUP_OK"
      echo "probe_teardown_ok=$TEARDOWN_OK"
      echo "probe_exit_code=$PROBE_EXIT"
    } >"$REPORT"
  fi
}

cleanup() {
  write_report
  echo "report: $REPORT"
  if [ -n "$FAILED_STEPS" ]; then
    echo "result: fail (steps: $(echo "$FAILED_STEPS" | tr '|' ' '))"
  else
    echo "result: pass"
  fi
  if [ "$KEEP_WORK" = 1 ]; then
    echo "work dir kept: $WORK"
  else
    /bin/rm -rf "$WORK"
  fi
}

trap cleanup EXIT
export REPORT_PATH="$REPORT"

# --- prerequisites -----------------------------------------------------------
MISSING=""
for tool in swift unzip lipo python3; do
  command -v "$tool" >/dev/null 2>&1 || MISSING="$MISSING $tool"
done
if [ "$OFFLINE" = 0 ] && [ -z "$ZIP_ARG" ] && [ ! -f "$WORK/LingoSpeakCore.xcframework.zip" ]; then
  command -v curl >/dev/null 2>&1 || MISSING="$MISSING curl"
fi
if [ -n "$MISSING" ]; then
  record_fail "prerequisites_missing:$MISSING"
fi

# --- pinned url and checksum from Package.swift ------------------------------
PACKAGE_SWIFT="$ROOT/Package.swift"
if [ -z "$FAILED_STEPS" ] && [ -f "$PACKAGE_SWIFT" ]; then
  PINNED_URL="$(grep -o 'url: "[^"]*LingoSpeakCore\.xcframework\.zip"' "$PACKAGE_SWIFT" | head -n 1 | sed 's/.*url: "//; s/"$//' || true)"
  PINNED_SUM="$(grep -o 'checksum: "[0-9a-f]*"' "$PACKAGE_SWIFT" | head -n 1 | sed 's/.*checksum: "//; s/"$//' || true)"
fi
if ! grep -Eq '^[0-9a-f]{64}$' <<<"$PINNED_SUM"; then
  [ -z "$FAILED_STEPS" ] && record_fail "parse_pinned_checksum"
fi
[ -n "$PINNED_URL" ] || { [ -z "$FAILED_STEPS" ] && record_fail "parse_pinned_url"; }
case "$PINNED_URL" in
  https://*) ;;
  *)
    if [ -z "$FAILED_STEPS" ]; then
      record_fail "parse_pinned_url_scheme"
    fi
    ;;
esac
ZIP_NAME="$(basename "$PINNED_URL" 2>/dev/null || true)"
[ -n "$ZIP_NAME" ] || ZIP_NAME="LingoSpeakCore.xcframework.zip"

# --- fetch the zip by its pinned checksum ------------------------------------
if [ -z "$FAILED_STEPS" ]; then
  if [ -n "$ZIP_ARG" ]; then
    if [ -f "$ZIP_ARG" ]; then
      ZIP_FILE="$(cd "$(dirname "$ZIP_ARG")" && pwd)/$(basename "$ZIP_ARG")"
      ZIP_SOURCE="local"
    else
      record_fail "zip_local_missing"
    fi
  elif [ -f "$WORK/$ZIP_NAME" ]; then
    ZIP_FILE="$WORK/$ZIP_NAME"
    ZIP_SOURCE="work-dir"
  elif [ "$OFFLINE" = 1 ]; then
    record_fail "fetch_offline_no_zip"
  else
    echo "fetch: $PINNED_URL"
    if curl -fL --proto '=https' --proto-redir '=https' --max-redirs 3 \
      --connect-timeout 15 --max-time 900 --retry 3 -o "$WORK/$ZIP_NAME.tmp" "$PINNED_URL"; then
      mv "$WORK/$ZIP_NAME.tmp" "$WORK/$ZIP_NAME"
      ZIP_FILE="$WORK/$ZIP_NAME"
      ZIP_SOURCE="downloaded"
    else
      /bin/rm -f "$WORK/$ZIP_NAME.tmp"
      record_fail "fetch_download"
    fi
  fi
fi

if [ -n "$ZIP_FILE" ] && [ -f "$ZIP_FILE" ]; then
  ZIP_SHA="$(sha256 "$ZIP_FILE")"
  ZIP_SIZE="$(file_size "$ZIP_FILE")"
  if [ "$ZIP_SHA" = "$PINNED_SUM" ]; then
    ZIP_OK="true"
    echo "checksum: ok ($ZIP_SHA)"
  else
    ZIP_OK="false"
    record_fail "checksum_mismatch"
  fi
fi

# --- record the slices --------------------------------------------------------
if [ -z "$FAILED_STEPS" ]; then
  UNPACKED="$WORK/unpacked"
  mkdir -p "$UNPACKED"
  if unzip -q -o "$ZIP_FILE" -d "$UNPACKED" && [ -f "$UNPACKED/LingoSpeakCore.xcframework/Info.plist" ]; then
    SLICE_VERDICT=""
    if SLICE_VERDICT="$(XCFRAMEWORK="$UNPACKED/LingoSpeakCore.xcframework" \
    SLICES_OUT="$SLICES_JSON" \
      python3 - <<'PYEOF'
import json
import os
import plistlib
import subprocess
import sys

xcframework = os.environ["XCFRAMEWORK"]
with open(os.path.join(xcframework, "Info.plist"), "rb") as handle:
    info = plistlib.load(handle)

slices = []
all_match = True
for library in info.get("AvailableLibraries", []):
    identifier = library.get("LibraryIdentifier", "")
    library_path = library.get("LibraryPath", "")
    binary_path = os.path.join(xcframework, identifier, library_path)
    lipo_archs = []
    if os.path.isfile(binary_path):
        result = subprocess.run(
            ["lipo", "-archs", binary_path], capture_output=True, text=True)
        if result.returncode == 0:
            lipo_archs = result.stdout.split()
    plist_archs = list(library.get("SupportedArchitectures", []))
    match = sorted(plist_archs) == sorted(lipo_archs)
    all_match = all_match and match
    headers_path = library.get("HeadersPath", "")
    slices.append({
        "identifier": identifier,
        "platform": library.get("SupportedPlatform", ""),
        "variant": library.get("SupportedPlatformVariant", ""),
        "library_path": library_path,
        "architectures_plist": plist_archs,
        "architectures_lipo": lipo_archs,
        "architectures_match": match,
        "headers_present": bool(headers_path) and os.path.isdir(
            os.path.join(xcframework, identifier, headers_path)),
    })

with open(os.environ["SLICES_OUT"], "w", encoding="utf-8") as handle:
    json.dump(slices, handle, indent=2)
    handle.write("\n")

sys.stdout.write("pass" if all_match and slices else "fail")
PYEOF
)"; then
      SLICE_CHECK="$SLICE_VERDICT"
    else
      SLICE_CHECK="fail"
    fi
    if [ "$SLICE_CHECK" = "pass" ]; then
      echo "slices: $(SLICES_JSON_PATH="$SLICES_JSON" python3 -c '
import json
import os

with open(os.environ["SLICES_JSON_PATH"], encoding="utf-8") as handle:
    slices = json.load(handle)
print(", ".join(
    "{}={}".format(s["identifier"], "+".join(s["architectures_lipo"]))
    for s in slices))
')"
    else
      record_fail "slice_architectures"
    fi
  else
    SLICE_CHECK="fail"
    record_fail "unzip_xcframework"
  fi
fi

# --- scratch consumer package -------------------------------------------------
if [ -z "$FAILED_STEPS" ]; then
  CONSUMER="$WORK/consumer"
  mkdir -p "$CONSUMER/Sources/ConsumerProbe"
  PACKAGE_IDENTITY="$(basename "$ROOT" | tr '[:upper:]' '[:lower:]')"

  cat >"$CONSUMER/Package.swift" <<EOF
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ConsumerProbe",
    platforms: [
        .macOS(.v14),
    ],
    dependencies: [
        .package(path: "$ROOT"),
    ],
    targets: [
        .executableTarget(
            name: "ConsumerProbe",
            dependencies: [
                .product(name: "LingoSpeak", package: "$PACKAGE_IDENTITY"),
                .product(name: "LingoSpeakUI", package: "$PACKAGE_IDENTITY"),
            ]
        ),
    ]
)
EOF

  cat >"$CONSUMER/Sources/ConsumerProbe/main.swift" <<'SWIFTEOF'
import Foundation
import LingoSpeak
import LingoSpeakUI

print("probe sdk_version=\(LingoSpeak.version)")
print("probe runtime_version=\(LingoSpeak.runtimeVersion)")

LingoSpeak.setCredential(nil)
print("probe credential_clear_call=returned")

print("probe ui_type=\(String(describing: LingoSpeakUI.AvatarView.self))")

var options = EngineOptions()
options.metering = false
print("probe options_metering=\(options.metering)")

print("probe done")
SWIFTEOF

  echo "consumer: $CONSUMER (depends on $ROOT)"
  BUILD_START="$(date +%s)"
  if (cd "$CONSUMER" && swift build --skip-update) >"$BUILD_LOG" 2>&1; then
    BUILD_OK="true"
    BUILD_EXIT="0"
  else
    BUILD_OK="false"
    BUILD_EXIT="1"
    record_fail "consumer_build"
  fi
  BUILD_SECS="$(( $(date +%s) - BUILD_START ))"
  echo "consumer build: ok=$BUILD_OK exit=$BUILD_EXIT seconds=$BUILD_SECS"
fi

# --- startup and teardown probe (offline: no credential in the environment) ---
if [ -z "$FAILED_STEPS" ]; then
  PROBE_BIN="$CONSUMER/.build/debug/ConsumerProbe"
  if [ -x "$PROBE_BIN" ]; then
    TIMEOUT_CMD=""
    if command -v timeout >/dev/null 2>&1; then
      TIMEOUT_CMD="timeout"
    elif command -v gtimeout >/dev/null 2>&1; then
      TIMEOUT_CMD="gtimeout"
    fi
    PROBE_START="$(date +%s)"
    : >"$PROBE_OUT"
    : >"$PROBE_ERR"
    set +e
    if [ -n "$TIMEOUT_CMD" ]; then
      env -u LINGOSPEAK_API_KEY "$TIMEOUT_CMD" -k 5 "$PROBE_TIMEOUT" "$PROBE_BIN" \
        >"$PROBE_OUT" 2>"$PROBE_ERR"
    else
      env -u LINGOSPEAK_API_KEY "$PROBE_BIN" >"$PROBE_OUT" 2>"$PROBE_ERR"
    fi
    PROBE_EXIT="$?"
    set -e
    PROBE_SECS="$(( $(date +%s) - PROBE_START ))"

    STARTUP_OK="true"
    grep -q '^probe runtime_version=.\+' "$PROBE_OUT" || STARTUP_OK="false"
    if grep -q '^probe runtime_version=unknown$' "$PROBE_OUT"; then
      STARTUP_OK="false"
    fi
    grep -q '^probe credential_clear_call=returned$' "$PROBE_OUT" || STARTUP_OK="false"
    grep -q '^probe ui_type=.\+' "$PROBE_OUT" || STARTUP_OK="false"
    grep -q '^probe options_metering=false$' "$PROBE_OUT" || STARTUP_OK="false"
    [ "$PROBE_EXIT" = 0 ] || STARTUP_OK="false"
    [ "$STARTUP_OK" = "true" ] || record_fail "probe_startup"

    if [ "$PROBE_EXIT" = 0 ] && grep -q '^probe done$' "$PROBE_OUT"; then
      TEARDOWN_OK="true"
    else
      TEARDOWN_OK="false"
      record_fail "probe_teardown"
    fi
    echo "probe: startup=$STARTUP_OK teardown=$TEARDOWN_OK exit=$PROBE_EXIT seconds=$PROBE_SECS"
  else
    record_fail "probe_binary_missing"
  fi
fi

if [ -n "$FAILED_STEPS" ]; then
  exit 1
fi
exit 0
