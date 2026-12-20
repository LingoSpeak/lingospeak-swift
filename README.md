# LingoSpeak Swift SDK

Photorealistic talking avatars for macOS apps, running entirely on the device. Add the package, and
in a few lines the avatar listens to the microphone, answers with a local voice agent, and speaks
with its lips in sync with its voice.

- **`LingoSpeak`**: talking avatars (speech audio in, video frames out), the voice agent
  (microphone, transcription and spoken replies, with barge-in), the avatar library and metering.
- **`LingoSpeakUI`**: `AvatarView`, a view that draws avatar frames for display in an app.

The package runs entirely on the device on macOS and iOS, for both device and simulator.

## Requirements

- macOS 14 or later. The shipped binary is universal (arm64 and x86_64); the engine's default
  visual compute uses the Neural Engine, so on a Mac without one set
  `EngineOptions.visualCompute` to `.cpuOnly` or `.cpuAndGPU`.
- Xcode 27, or a Swift 6.x toolchain.
- A LingoSpeak API key or runtime token for the avatar library and metering.
- The voice models for `VoiceAgent`, pre-installed in
  `~/Library/Application Support/LingoSpeak/models` before the first `agent.start()`. The Swift
  SDK has no in-SDK model installer yet: install the runtime CLI from the runtime repository
  (`cargo install --path crates/lingospeak-cli`; see its
  [README](https://github.com/LingoSpeak/lingospeak-runtime/blob/main/README.md) and
  [docs/VOICE.md](https://github.com/LingoSpeak/lingospeak-runtime/blob/main/docs/VOICE.md)),
  then run `lingospeak models pull default` (about 3.3 GB to download, plus unpacking and
  checksum checking; how long it takes depends on your connection, and re-running it keeps files
  that are already correct). Verify the result with
  `ls ~/Library/Application\ Support/LingoSpeak/models`. See [Quickstart](#quickstart) below.

iOS 17 or later is supported by the binary's iOS device and simulator slices. The voice agent
surface is macOS only; on iOS, use the engine surface.

## Install

The runtime binary is a remote binary target in `Package.swift` (a URL with a checksum), so
no runtime checkout is needed to get it. Version 0.3.1's
`LingoSpeakCore.xcframework.zip` (about 143 MB zipped; about 505 MB unpacked: the whole
runtime, with its on-device inference code, as static libraries per platform) is published in two
places with identical bytes:

- the public mirror `Package.swift` points at:
  `https://pub-17189915983c46f9a0dc3af5bccb7eac.r2.dev/releases/v0.3.1/LingoSpeakCore.xcframework.zip`
- release `v0.3.1` of this repository, as the same-named asset.

SwiftPM downloads the binary from the public mirror unauthenticated and verifies the
checksum from `Package.swift`; no GitHub authentication is needed for the binary. This
repository itself is private, so git credentials are still needed to clone or depend on
the package source. The mirror exists because SwiftPM's fetch of the private GitHub
release asset returned 404 in testing (`swift build` and
`xcodebuild -resolvePackageDependencies`, even with a `gh` git credential helper or a
`~/.netrc` token), while the mirror fetch returned the identical zip (sha256
`bbf06fcbc313e3f94893c096990215d9d8ff859ef9d210325e67ecf54d8a8450`, matching
`Package.swift`).

Fallback only: the GitHub copy can also be downloaded with `gh`, verified against the
checksum in `Package.swift`, unzipped into `Frameworks/`, and used through the
local-build fallback below:

```sh
gh release download v0.3.1 --repo LingoSpeak/lingospeak-swift \
  --pattern LingoSpeakCore.xcframework.zip --dir /tmp/lingospeak-release
shasum -a 256 /tmp/lingospeak-release/LingoSpeakCore.xcframework.zip   # must match Package.swift
```

The system frameworks and libraries the binary needs are already in `Package.swift`.

### Building the binary locally (developer fallback)

Runtime developers can build the binary from a checkout of the runtime
(`~/Development/lingospeak-runtime` by default, or set `LINGOSPEAK_RUNTIME`) instead of
downloading it:

```sh
scripts/bootstrap.sh      # builds Frameworks/LingoSpeakCore.xcframework from the runtime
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
    .package(url: "https://github.com/LingoSpeak/lingospeak-swift.git", from: "0.3.1"),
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

The release binary is built from the runtime at the commit recorded in the release notes;
the runtime repository carries the helper tag (`helper-0.2.37`) at that commit. See
[Releasing](#releasing) for how a release is cut.

## Quickstart

Before the first `agent.start()`, install the voice models. The Swift SDK has no in-SDK model
installer yet, so install the runtime CLI from the sibling runtime repository (its
[README](https://github.com/LingoSpeak/lingospeak-runtime/blob/main/README.md) describes the CLI,
and [docs/VOICE.md](https://github.com/LingoSpeak/lingospeak-runtime/blob/main/docs/VOICE.md)
describes the voice stacks and the model catalogue), then pull the default models:

```sh
cargo install --path crates/lingospeak-cli   # in a runtime checkout; puts `lingospeak` on your PATH
lingospeak models pull default                # installs the default voice models (checksums checked)
ls ~/Library/Application\ Support/LingoSpeak/models   # verify the models are there
```

The default preset downloads about 3.3 GB, plus unpacking and checksum checking. How long that
takes depends on your connection; it is a one-time install, and re-running
`lingospeak models pull default` keeps files that are already right. `VoiceAgent` loads the models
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

`Examples/LingoSpeakDemo` is a macOS app: it fetches Maria, shows her with a frame rate overlay, and
talks with you through the microphone. Its project is generated with XcodeGen from `project.yml`
and built with `xcodebuild`.

To run it you also need:

- XcodeGen (`xcodegen`), to generate the project; the `.xcodeproj` is not committed.
- Maria's package and the shared encoder beside it:
  `~/Library/Application Support/LingoSpeak/packages/maria.lsavatar` and
  `feathertalk-encoder.lsres` in the same folder. The demo is sandboxed and reads the real
  `~/Library/Application Support/LingoSpeak` through a read-only entitlement exception,
  passing those paths to the SDK explicitly.
- The voice models in `~/Library/Application Support/LingoSpeak/models`, the folder
  `VoiceAgent` loads by default. If they are not there yet, install them before running the
  demo, as in [Quickstart](#quickstart): `lingospeak models pull default` from the runtime CLI
  (about 3.3 GB; the Swift SDK has no in-SDK model installer yet).
- A credential: an `ls_` API key or an `lst_` runtime token, set in the demo's Settings sheet
  (kept in the keychain) or with `LINGOSPEAK_API_KEY` in the environment, which wins over the
  keychain. It covers the avatar library, downloads and metering; without one the demo still
  opens the local Maria with metering off, but cannot list or download avatars. The demo on
  `main` keeps the credential with `KeychainCredentialStore` and
  `LingoSpeak.saveCredential(_:to:)` / `loadCredential(from:)` / `clearCredential(from:)`: those
  APIs are available on main, included in release 0.3.1, so an app pinning 0.3.1 uses them directly. An app pinning 0.2.0
  should use `LingoSpeak.setCredential(_:)` instead.
- Microphone permission, or a WAV file instead of the microphone. The demo's Info.plist
  already carries `NSMicrophoneUsageDescription`, so pressing the microphone button asks for
  permission. Launching with `--input-wav <file>` plays that file as the user's voice and
  never starts the microphone.

```sh
cd Examples/LingoSpeakDemo
xcodegen generate
xcodebuild -project LingoSpeakDemo.xcodeproj -scheme LingoSpeakDemo \
    -derivedDataPath ~/Library/Caches/LingoSpeak/DerivedData build
```

## Releasing

Maintainers cut a release from a runtime checkout with `scripts/release.sh`. Because
`Package.swift` must carry the zip's checksum at the tagged commit, the flow is two steps:

Dual publish: every release zip goes both to the GitHub release and to the public mirror
(bucket `lingospeak-downloads`, public base URL in `Package.swift`), because SwiftPM
cannot fetch the private GitHub asset unauthenticated. Set `MIRROR_BASE_URL` to that
base URL and give the operator's shell the bucket-scoped R2 credentials
(`LSW_DOWNLOADS_R2_ACCESS_KEY_ID`, `LSW_DOWNLOADS_R2_SECRET_ACCESS_KEY`) and the
non-secret `LSW_DOWNLOADS_R2_ENDPOINT` (the account's
`https://<account-id>.r2.cloudflarestorage.com` S3 endpoint) via Fort, never committed;
the script uploads with the `aws` cli over the S3 API and never prints the credentials.

1. Build and checksum only (publishes nothing): `scripts/release.sh --dry-run <version> out`.
   This builds `out/LingoSpeakCore.xcframework.zip` from `LINGOSPEAK_RUNTIME` (default: the
   sibling `../lingospeak-runtime`, else `~/Development/lingospeak-runtime`) and prints the
   `Package.swift` binary-target snippet (mirror URL when `MIRROR_BASE_URL` is set, else
   the GitHub release URL) with the checksum.
2. Put that snippet in `Package.swift`, merge to `main`, then publish the already-built zip:
   `scripts/release.sh --publish-only out/LingoSpeakCore.xcframework.zip <version>`.
   With `MIRROR_BASE_URL` set this uploads the zip to the mirror first (`aws s3 cp` to
   `s3://lingospeak-downloads/releases/v<version>/...` at `LSW_DOWNLOADS_R2_ENDPOINT`), then
   creates tag `v<version>` at the merged `main` commit and the GitHub
   release with the zip attached in one step; the tag is lightweight. Tag the runtime
   repository `v<version>` at the build commit the script recorded.
   Publish promptly after merging: between the merge and step 2, `main` points at a mirror
   URL whose object does not exist yet (first release only; later releases can reuse a
   published zip).

## Tests

```sh
swift test
```

Setting `LINGOSPEAK_EVAL_SNAPSHOT_PATH` makes the snapshot test also write its JSONL evaluation
snapshot there: one line for the versions and core binary checksum, one for the engine stats,
one per voice timeline, and one per pulled frame stamped with the host's monotonic clock.
Values that were not measured are omitted from the snapshot, never written as zero.

No test uses the microphone. Tests whose inputs are not installed on the machine are skipped:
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

This repository uses no GitHub Actions. Run every check locally before
pushing or merging:

```sh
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
`LingoSpeakCore` from the public mirror on a machine without the
SwiftPM artifact cache and SwiftPM verifies its checksum; this is the
same path the former CI workflow proved on every change for the
`swift` commands. `swift build` and `swift test` exercise the macOS
target only: the two generic iOS builds prove the iOS simulator and
device slices link, and the documentation builds prove the DocC
catalogs build. Tests that need inputs not installed on the machine
are skipped (see Tests above); with Maria's package and the default
voice models installed, `swift test` also runs the engine and voice
agent tests, which play a few seconds of speech through the speakers.
`scripts/bootstrap.sh` and `scripts/release.sh` are build and release
tools, not checks, and stay out of this list.

## Status

Version 0.3.1, macOS and iOS. Note: the runtime workspace version reported by `ls_version()` is
0.2.37 in this release, which does not match the SDK version; the two version lines are
separate. The binary is a remote binary target with a checksum, fetched by
SwiftPM from a public mirror (identical copy on this repository's `v0.3.1` release), so
consumers need no runtime checkout and no GitHub authentication for the binary; see Install.
The iOS slices cover device and simulator; the voice agent surface remains macOS only.
