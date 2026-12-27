#!/usr/bin/env bash
# Proves the simulator microphone lock from the sources, without booting a simulator
# or opening any device: every capture entry point in the kit and the demo must refuse
# under targetEnvironment(simulator) before the first audio-session, permission or
# input-node call, so a simulator build can never open the Mac's microphone — whatever
# the OS permission state. Run it before `swift test` (see README "Checks (run locally)");
# it is also a step in .github/workflows/swift-checks.yml.
#
# Usage: scripts/check-microphone-lock.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAILED=0

fail() {
  echo "fail: $1" >&2
  FAILED=1
}

# First 1-based line number matching $2 in $1, or 0 when absent.
line_of() {
  local n
  n="$(grep -n -- "$2" "$1" 2>/dev/null | head -n 1 | cut -d: -f1 || true)"
  printf '%s' "${n:-0}"
}

before() { # file needle-before needle-after label
  local a b
  a="$(line_of "$1" "$2")"
  b="$(line_of "$1" "$3")"
  if [ "$a" = 0 ]; then
    fail "$4: '$2' not found in $1"
  elif [ "$b" = 0 ]; then
    fail "$4: '$3' not found in $1 (cannot prove order)"
  elif [ "$a" -ge "$b" ]; then
    fail "$4: '$2' (line $a) is not before '$3' (line $b) in $1"
  else
    echo "ok: $4"
  fi
}

LOCK="$ROOT/Sources/LingoSpeak/MicrophoneLock.swift"
AUDIO="$ROOT/Sources/LingoSpeak/AudioIO.swift"
AGENT="$ROOT/Sources/LingoSpeak/VoiceAgent.swift"
DEMO="$ROOT/Examples/LingoSpeakDemo/LingoSpeakDemo/DemoModel.swift"
TESTS="$ROOT/Tests/LingoSpeakTests/MicrophoneLockTests.swift"

for f in "$LOCK" "$AUDIO" "$AGENT" "$DEMO" "$TESTS"; do
  [ -f "$f" ] || fail "missing file: $f"
done
[ "$FAILED" = 0 ] || exit 1

grep -q 'targetEnvironment(simulator)' "$LOCK" \
  || fail "MicrophoneLock.isSimulator is not decided by targetEnvironment(simulator)"
grep -q 'AudioIO(microphone: true, isSimulator: true)' "$TESTS" \
  || fail "MicrophoneLockTests does not prove the AudioIO refusal without a simulator"

# AudioIO: refusal before the session is set and before the input node is touched.
before "$AUDIO" 'refuseCaptureOnSimulator(isSimulator:' 'AVAudioSession.sharedInstance()' \
  "AudioIO refuses before setting the audio session"
before "$AUDIO" 'refuseCaptureOnSimulator(isSimulator:' 'let input = engine.inputNode' \
  "AudioIO refuses before touching the input node"
grep -q 'guard usesMicrophone, !tapInstalled, !MicrophoneLock.isSimulator' "$AUDIO" \
  || fail "AudioIO.startMicrophone does not refuse on a simulator"

# VoiceAgent: refusal before permission is asked or even looked at.
before "$AGENT" 'try MicrophoneLock.refuseCaptureOnSimulator()' 'requestAccess(for: .audio)' \
  "VoiceAgent refuses before AVCaptureDevice.requestAccess"
before "$AGENT" 'try MicrophoneLock.refuseCaptureOnSimulator()' 'AVAudioApplication.requestRecordPermission()' \
  "VoiceAgent refuses before AVAudioApplication.requestRecordPermission"

# Demo: the simulator gate returns before the agent is started with the microphone.
before "$DEMO" '#if targetEnvironment(simulator)' 'try await agent.start(input:' \
  "demo refuses microphone input on a simulator before agent.start"

# No other kit source may open an input or ask for the microphone.
OFFENDERS="$(grep -rl --include='*.swift' -E 'engine\.inputNode|requestRecordPermission|requestAccess\(for:' "$ROOT/Sources" 2>/dev/null \
  | grep -v -E '/(AudioIO|VoiceAgent|MicrophoneLock)\.swift$' || true)"
if [ -n "$OFFENDERS" ]; then
  fail "unexpected microphone entry points: $OFFENDERS"
else
  echo "ok: no other kit source opens an input or asks for the microphone"
fi

if [ "$FAILED" != 0 ]; then
  echo "result: fail" >&2
  exit 1
fi
echo "result: pass"
