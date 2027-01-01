# LingoSpeak Swift SDK

Photorealistic talking avatars for macOS apps, running entirely on the device. Add the package, and
in a few lines the avatar listens to the microphone, answers with a local voice agent, and speaks
with its lips in sync with its voice.

- **`LingoSpeak`**: talking avatars (speech audio in, video frames out), the voice agent
  (microphone, transcription and spoken replies, with barge-in), narration (a text spoken whole
  from a voice folder, with every word's time), the avatar library and metering.
- **`LingoSpeakUI`**: `AvatarView`, a view that draws avatar frames for display in an app.

Status, plainly:

- **The engine is a closed binary.** This repository is the Swift wrapper. The engine itself
  (`LingoSpeakCore.xcframework`) is a prebuilt, closed-source binary that SwiftPM downloads and
  checksum-verifies; its source is not in this package.
- **macOS has the full voice agent**: microphone in, on-device transcription and spoken reply,
  lip-synced avatar video out.
- **iOS is avatar-only** (no voice agent surface), for device and simulator slices, and iOS
  support is **not yet proven on a physical device**.

The package runs entirely on the device on macOS and iOS.

## Requirements

- macOS 14 or later. The shipped binary is universal (arm64 and x86_64); the engine's default
  visual compute uses the Neural Engine, so on a Mac without one set
  `EngineOptions.visualCompute` to `.cpuOnly` or `.cpuAndGPU`.
- Xcode 27, or a Swift 6.x toolchain.
- A LingoSpeak API key or runtime token for the avatar library and metering.
- The voice models for `VoiceAgent` (macOS only), pre-installed in
  `~/Library/Application Support/LingoSpeak/models` before the first `agent.start()`. The models
  are not part of this package. Install them with `VoiceModels.install()` from the SDK, or, if you
  have been given the LingoSpeak runtime CLI, run `lingospeak models pull default`
  (about 3.3 GB to download, plus unpacking and checksum checking; how long it takes depends on
  your connection, and re-running it keeps files that are already correct). Verify the result with
  `ls ~/Library/Application\ Support/LingoSpeak/models`. Without the voice models, `VoiceAgent`
  cannot start; the avatar-only engine surface does not need them. See
  [Quickstart](#quickstart) below.

iOS 17 or later slices are shipped by the binary (device and simulator). The voice agent surface
is macOS only; on iOS, use the engine surface. iOS support is not yet proven on a physical device.

## Install

The engine is a closed-source binary. It is a remote binary target in `Package.swift` (a URL
with a checksum), so no runtime checkout is needed to get it: SwiftPM downloads
`LingoSpeakCore.xcframework.zip` (about 145 MB zipped; about 485 MB unpacked: the whole runtime,
with its on-device inference code, as static libraries per platform) from the URL in
`Package.swift`, unauthenticated, and verifies its checksum against `Package.swift`. No GitHub
authentication is needed for the binary.

The system frameworks and libraries the binary needs are already in `Package.swift`.

### Building the binary locally (runtime developers)

Runtime developers can build the binary from a checkout of the runtime instead of downloading
it. Set `LINGOSPEAK_RUNTIME` to that checkout (there is no default path), then:

```sh
LINGOSPEAK_RUNTIME=/path/to/runtime-checkout scripts/bootstrap.sh
```

`scripts/bootstrap.sh` runs the runtime's `scripts/build-xcframework.sh`, from any directory, and
prints where the binary is and its size. The first build compiles the runtime in release mode and takes a while; later ones
reuse the runtime's build. The build also lists the needed system frameworks and libraries in
`Frameworks/link-flags.txt`. This only takes effect if you point the `LingoSpeakCore` binary
target back at `Frameworks/LingoSpeakCore.xcframework` in a local, uncommitted edit to
`Package.swift`; the committed manifest always uses the downloaded release binary.

Then depend on it from your app:

```swift
dependencies: [
    .package(url: "https://github.com/LingoSpeak/lingospeak-swift.git", from: "0.7.2"),
],
targets: [
    .executableTarget(
        name: "MyApp",
        dependencies: [
            .product(name: "LingoSpeak", package: "lingospeak-swift"),
            .product(name: "LingoSpeakUI", package: "lingospeak-swift"),
        ]
    ),
]
```

Binary releases are cut by the maintainers; see the GitHub Releases page for what changed in each version.

## Quickstart

Before the first `agent.start()` (macOS only), install the voice models. They are not part of the
package. Install them from the SDK, into the default folder or one you choose:

```swift
try await VoiceModels.install()   // or VoiceModels.install(into: someModelsFolder)
```

If you have been given the LingoSpeak runtime CLI, it can pull the same default models:

```sh
lingospeak models pull default                # installs the default voice models (checksums checked)
ls ~/Library/Application\ Support/LingoSpeak/models   # verify the models are there
```

Without the voice models, `VoiceAgent` cannot start. Install them before using the voice agent;
the avatar-only engine surface below does not need them.

The default preset downloads about 3.3 GB, plus unpacking and checksum checking. How long that
takes depends on your connection; it is a one-time install, and re-running the install
keeps files that are already right. `VoiceAgent` loads the models
from `~/Library/Application\ Support/LingoSpeak/models` by default (or from
`VoiceAgent.Config.modelsDirectory`, if you set one).

```swift
import LingoSpeak
import LingoSpeakUI
import SwiftUI

LingoSpeak.setCredential("lst_...")   // short-lived token from your server; see Getting Started

let maria = try AvatarPackage(url: try await Avatars.fetch(id: "maria"))
let engine = try await AvatarEngine.open(maria)
let agent = VoiceAgent(avatar: engine)
try await agent.start()               // microphone with echo cancellation, local models

struct ContentView: View {
    let engine: AvatarEngine
    var body: some View { AvatarView(engine: engine, showsFrameRate: true) }
}
```

Without the voice agent, feed the engine your own audio and read its frames:

```swift
for await frame in await engine.frames() {
    // frame.pixelBuffer: 512 x 512 BGRA, IOSurface-backed
    // frame.audio: the 40 ms this frame shows, at frame.audioRate
}
await engine.feed(samples, sampleRate: 24_000)
await engine.flushTail()
```

When a reader falls behind, its oldest pictures are dropped to keep its picture memory bounded
and those frames arrive carrying the last kept picture repeated instead, with their own audio.
A frame carrying such a repeated picture says so in `frame.isRepeat`, and
`await engine.stats.repeatedPictures` counts how many repeated pictures delivery has made since
the engine opened.

`AvatarView` can also report when each picture goes on screen. Pass `onShow` to be told, on the
main actor and once for every frame shown, the frame shown and the host time in seconds
(`CACurrentMediaTime()`, taken as the picture is assigned to the view's layer) at which it goes
on screen. The frame's `index`, `filmIndex`, `isRepeat`, `isIdle`, `isSpeech` and `audio` are those of the
picture on the screen. Keep the closure brief, and do not keep the frame longer than you need
it: its picture comes from a pool of reusable buffers, and a frame you keep holds its buffer
out of reuse while the engine makes fresh buffers for the frames after it.

```swift
AvatarView(engine: engine, showsFrameRate: false, onShow: { frame, hostTime in
    // frame: the frame shown (frame.index, frame.filmIndex, frame.isRepeat, frame.isIdle, frame.isSpeech,
    // frame.audio); hostTime: seconds on the host's elapsed-time clock, meaningful only as
    // a difference from another host time in the same process
})
```

An app that plays a frame's `audio` itself hears that audio only after the loudspeaker's
latency (over 100 ms on some Bluetooth loudspeakers), while the picture is already on screen.
`AvatarView` can wait for the sound: pass `pictureDelay`, the seconds between handing a
frame's audio to your player and hearing it, and each picture is shown that long after it
arrives, so the lips stay with the voice. The delay may change while a call runs, when the
loudspeaker changes; pass the new value and the view adopts it for the pictures still waiting.

```swift
player.play()
let delay = player.outputPresentationLatency
AvatarView(engine: engine, pictureDelay: delay)
```

On iPhone, an app that plays to the device's output can take `AVAudioSession.outputLatency`
instead. The default delay is 0, and then pictures are shown as they arrive.

The models load after `open` returns, on the engine's own thread. Audio fed before they are
ready is kept and drawn as soon as they are, so the first reply can wait for the load, a few
seconds and longer on a first launch. An app that must know when the models are ready can poll
`await engine.stats.ready`.

An app that uses the microphone needs `NSMicrophoneUsageDescription` in its Info.plist and, when
sandboxed, the `com.apple.security.device.audio-input` entitlement.

## How the lips stay in sync

Every frame carries the 40 ms of audio it shows. When a `VoiceAgent` speaks through an engine, the
agent's audio player is the avatar's clock: each reply frame's audio is scheduled at an exact time
on the player's timeline, a little ahead, and the frame is handed to the view when the player is
heard reaching that time. The picture and the sound come from one timeline, so they cannot drift;
the tests measure a frame within a few milliseconds of its sound. An app that plays the audio
itself shows each frame and plays its `audio` together.

## Documentation

The package's DocC catalog documents every public symbol, with the article "Getting Started"
(install, the credential, opening Maria, frames and their audio, the voice agent with the
microphone, and the demo). Build it in Xcode with Product > Build Documentation, or:

```sh
xcodebuild docbuild -scheme LingoSpeak -destination 'platform=macOS'
xcodebuild docbuild -scheme LingoSpeakUI -destination 'platform=macOS'
```

`LingoSpeakUI` has its own catalog, with `AvatarView` as its topic.

## Demo

`Examples/LingoSpeakDemo` is a macOS-only app: it shows an avatar with a frame rate overlay and
talks with you through the microphone. By default it opens Maria's local package if one is
already installed on this Mac (pass `--avatar <package path>` for another local package), or you
can pick and download an avatar from your organization's library in the app when a credential is
set. It does not bundle any avatar package, encoder, or voice models. Its project is generated
with XcodeGen from `project.yml` and built with `xcodebuild`; it is ad-hoc signed
(`CODE_SIGN_IDENTITY: "-"` in `project.yml`), which is fine for running it locally — set your
own signing identity in Xcode before distributing it.

To run it you also need:

- XcodeGen (`xcodegen`), to generate the project; the `.xcodeproj` is not committed.
- An avatar package and the shared encoder beside it. By default the demo looks for Maria's
  package at `~/Library/Application Support/LingoSpeak/packages/maria.lsavatar` with
  its encoder resource (an `.lsres` file) in the same folder; neither is bundled, so install them there
  first, or pass `--avatar <package path>` for a local package elsewhere. The demo is sandboxed
  and reads the real `~/Library/Application Support/LingoSpeak` through a read-only entitlement
  exception, passing those paths to the SDK explicitly.
- The voice models in `~/Library/Application Support/LingoSpeak/models`, the folder
  `VoiceAgent` loads by default. If they are not there yet, install them before running the
  demo, as in [Quickstart](#quickstart): `VoiceModels.install()` from the SDK, or
  `lingospeak models pull default` with the runtime CLI supplied by LingoSpeak (about 3.3 GB).
  The demo cannot pull the models by itself, so arranging the install beforehand is a
  prerequisite.
- A credential: an `ls_` API key or an `lst_` runtime token, set in the demo's Settings sheet
  (kept in the keychain) or with `LINGOSPEAK_API_KEY` in the environment, which wins over the
  keychain. It covers the avatar library, downloads and metering; without one the demo still
  opens a local avatar package with metering off, but cannot list or download avatars. The demo
  keeps the credential with `KeychainCredentialStore` and
  `LingoSpeak.saveCredential(_:to:)` / `loadCredential(from:)` / `clearCredential(from:)`.
- Microphone permission, or a WAV file instead of the microphone. The demo's Info.plist
  already carries `NSMicrophoneUsageDescription`, so pressing the microphone button asks for
  permission. Launching with `--input-wav <file>` plays that file as the user's voice and
  never starts the microphone. The demo is sandboxed, so the file must be one it may read:
  inside `~/Library/Application Support/LingoSpeak/` (the folder its read-only entitlement
  exception covers) or in the app's own container. A WAV elsewhere fails with "the WAV file
  cannot be read". The same applies to a package passed with `--avatar <package path>`.

```sh
cd Examples/LingoSpeakDemo
xcodegen generate
xcodebuild -project LingoSpeakDemo.xcodeproj -scheme LingoSpeakDemo \
    -derivedDataPath ~/Library/Caches/LingoSpeak/DerivedData build
```

## Tests

```sh
swift test
```

No test uses the microphone. A simulator build refuses microphone capture at compile time
(`MicrophoneLock`, in `AudioIO` and `VoiceAgent`, and again in the demo), before any audio
session, permission request or input is opened; `scripts/check-microphone-lock.sh` proves that
order from the sources and `MicrophoneLockTests` proves the refusal, both without booting a
simulator. Tests whose inputs are not installed on the machine are skipped:
Maria's package (`~/Library/Application Support/LingoSpeak/packages/maria.lsavatar` and the
shared encoder beside it), the recorded sentence the voice agent test answers, and the default voice
models. The engine tests fall back to a generated tone when the recording is missing. The tests that
check the lips against the sound play a few seconds of speech through the speakers.

The same suite also runs on a booted iOS simulator, which proves the iOS slice links and runs
(the voice agent surface remains macOS-only, so its test is not compiled there):

```sh
xcrun simctl boot "iPhone 18 Pro"   # any installed iOS simulator
xcodebuild test -scheme LingoSpeak-Package \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro'
```

Xcode's simulator components must match the installed Xcode (`sudo xcodebuild -runFirstLaunch`
when `xcodebuild` reports CoreSimulator is out of date; without them `simctl` stalls waiting for
authorization and no simulator destinations are offered). In the simulator the tests look for
Maria and the shared encoder under the simulator's home folder (`Library/Application Support/
LingoSpeak/packages/` inside the simulator device's data folder), the root the runtime itself
reads, so copying the host's `~/Library/Application Support/LingoSpeak` packages there makes the
engine tests run on the simulator too. Where the inputs are not installed the engine and package
tests skip, exactly as on macOS, and never fail for a missing input. The exception is the
credential-store accessibility proof: package tests run inside Xcode's `xctest` agent rather than
an app, and on the iOS 27 simulator that agent has no keychain entitlement, so every keychain call
returns `errSecMissingEntitlement` there and that one test skips. `Tests/iOSHost` is a minimal,
test-only host app carrying a keychain access group; it compiles the same test sources, unchanged,
into a unit-test bundle injected into the host, so the proof executes inside an entitled app
process there:

```sh
cd Tests/iOSHost
xcodegen generate
xcodebuild test -project LingoSpeakTestHost.xcodeproj -scheme LingoSpeakTestHost \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -only-testing:LingoSpeakIOSHostTests/CredentialStoreTests
```

The host is not a package product, so `swift test` on macOS and consumer builds are unchanged. The
frame-copier tests run on the simulator exactly as on macOS.

## Checks (run locally)

This repository has a GitHub Actions workflow (`.github/workflows/swift-checks.yml`). Run every
check locally as well before pushing or merging:

```sh
scripts/check-microphone-lock.sh
swift package resolve
swift build
swift test
xcodebuild docbuild -scheme LingoSpeak -destination 'platform=macOS'
xcodebuild docbuild -scheme LingoSpeakUI -destination 'platform=macOS'
xcodebuild build -scheme LingoSpeak-Package -destination 'generic/platform=iOS Simulator'
xcodebuild build -scheme LingoSpeak-Package -destination 'generic/platform=iOS'
```

The demo app is not a package target, so `swift build` and `swift test`
do not compile it. Build it as part of the checks too:

```sh
cd Examples/LingoSpeakDemo
xcodegen generate
xcodebuild -project LingoSpeakDemo.xcodeproj -scheme LingoSpeakDemo \
    -derivedDataPath ~/Library/Caches/LingoSpeak/DerivedData build
```

The iOS test host is not a package target either, so `swift build` and
`swift test` do not compile it. Run the credential-store tests inside it
as part of the checks too (see Tests above for why it exists):

```sh
cd Tests/iOSHost
xcodegen generate
xcodebuild test -project LingoSpeakTestHost.xcodeproj -scheme LingoSpeakTestHost \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -only-testing:LingoSpeakIOSHostTests/CredentialStoreTests
```

Prerequisites: Xcode 27 (the `xcodebuild` commands above need it; the
three `swift` commands also run under a Swift 6.x toolchain alone,
`swift-tools-version 6.0` in `Package.swift`) and XcodeGen (`xcodegen`,
for the demo and test-host builds). `swift package resolve` downloads
`LingoSpeakCore` on a machine without the SwiftPM artifact cache and
SwiftPM verifies its checksum. `swift build` and `swift test` exercise
the macOS target only: the two generic iOS builds prove the iOS
simulator and device slices link (iOS support is not yet proven on a
physical device), and the documentation builds prove the DocC catalogs
build. Tests that need inputs not installed on the machine are skipped
(see Tests above); with Maria's package and the default voice models
installed, `swift test` also runs the engine and voice agent tests,
which play a few seconds of speech through the speakers.
`scripts/bootstrap.sh` is a build tool, not a check, and stays out of
this list.

## Status

Version 0.7.2, macOS and iOS. The engine is a closed-source binary, fetched by SwiftPM as a
remote binary target with a checksum, so consumers need no runtime checkout and no GitHub
authentication for the binary; see Install. macOS has the full voice agent. iOS is avatar-only
(device and simulator slices, no voice agent surface), and iOS support is not yet proven on a
physical device.
