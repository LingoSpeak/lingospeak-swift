# LingoSpeak Swift SDK

Photorealistic talking avatars for macOS apps, running entirely on the device. Add the package, and
in a few lines Maria listens to the microphone, answers with a local voice agent, and speaks with
her lips in sync with her voice.

- **`LingoSpeak`**: the avatar engine (audio in, 512 x 512 frames out at 25 fps, each frame with the
  40 ms of audio it shows), the voice agent (microphone, transcription, a local language model and
  speech, with barge-in), the avatar library and metering.
- **`LingoSpeakUI`**: `AvatarView`, a SwiftUI view that draws an engine's frames into a Core
  Animation layer.

The package wraps the LingoSpeak runtime's C library, `LingoSpeakCore.xcframework`: one static
library (arm64 and x86_64) with its header and module map.

## Requirements

- macOS 14 or later, on Apple silicon.
- Xcode 27, or a Swift 6.x toolchain.
- A LingoSpeak API key or runtime token for the avatar library and metering.
- The voice models in `~/Library/Application Support/LingoSpeak/models` for `VoiceAgent`.

iOS 17 is declared in the manifest, but the runtime binary has no iOS slices yet, so iOS builds do
not link. They come in a later release.

## Install

The runtime binary is published on the GitHub release: `Package.swift` declares it as a
remote binary target (a URL with a checksum), so no runtime checkout is needed to get it
(the private-repository fetch limitation below notwithstanding).
Version 0.1.0 carries `LingoSpeakCore.xcframework.zip` (about 97 MB zipped; about 350 MB
unpacked: the whole runtime, with its on-device inference code, as one static library) on
release `v0.1.0` of this repository.

This repository is private, and so is the release asset. Known limitation, tested with
`swift build` and `xcodebuild -resolvePackageDependencies`: SwiftPM's own artifact fetch
gets a 404 for this private asset even with GitHub credentials configured for git (a `gh`
credential helper, `osxkeychain`) or a `~/.netrc` token, because GitHub returns 404 rather
than 401 for assets it will not show you. Git credentials are still needed to clone this
package itself. Fetching inside Xcode while signed in to a GitHub account was not tested.

The download that works today is an authenticated one with `gh`, verified against the
checksum in `Package.swift`:

```sh
gh release download v0.1.0 --repo LingoSpeak/lingospeak-swift \
  --pattern LingoSpeakCore.xcframework.zip --dir /tmp/lingospeak-release
shasum -a 256 /tmp/lingospeak-release/LingoSpeakCore.xcframework.zip   # must match Package.swift
```

Then unzip it into `Frameworks/` and use the local-build fallback below (point the
`LingoSpeakCore` target at `Frameworks/LingoSpeakCore.xcframework` in a local, uncommitted
edit). Until SwiftPM fetches private release assets reliably, that is the consumer path;
the remote URL and checksum stand ready for when it does, and for any future public mirror.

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
    .package(url: "https://github.com/LingoSpeak/lingospeak-swift.git", from: "0.1.0"),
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
the runtime repository carries the same version tag (`v0.1.0`) at that commit. See
[Releasing](#releasing) for how a release is cut.

## Quickstart

```swift
import LingoSpeak
import LingoSpeakUI
import SwiftUI

LingoSpeak.setCredential("lst_...")   // a runtime token from your server, or LINGOSPEAK_API_KEY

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
```

## Demo

`Examples/LingoSpeakDemo` is a macOS app: it fetches Maria, shows her with a frame rate overlay, and
talks with you through the microphone. Its project is generated with XcodeGen from `project.yml`
and built with `xcodebuild`:

```sh
cd Examples/LingoSpeakDemo
xcodegen generate
xcodebuild -project LingoSpeakDemo.xcodeproj -scheme LingoSpeakDemo \
    -derivedDataPath ~/Library/Caches/LingoSpeak/DerivedData build
```

## Releasing

Maintainers cut a release from a runtime checkout with `scripts/release.sh`. Because
`Package.swift` must carry the zip's checksum at the tagged commit, the flow is two steps:

1. Build and checksum only (publishes nothing): `scripts/release.sh --dry-run 0.1.0 out`.
   This builds `out/LingoSpeakCore.xcframework.zip` from `LINGOSPEAK_RUNTIME` (default: the
   sibling `../lingospeak-runtime`, else `~/Development/lingospeak-runtime`) and prints the
   `Package.swift` binary-target snippet with the release URL and checksum.
2. Put that snippet in `Package.swift`, merge to `main`, then publish the already-built zip:
   `scripts/release.sh --publish-only out/LingoSpeakCore.xcframework.zip 0.1.0`.
   This creates tag `v0.1.0` at the merged `main` commit and the GitHub release with the zip
   attached in one step; the tag is lightweight. Tag the runtime repository `v0.1.0` at the
   build commit the script recorded.
   Publish promptly after merging: between the merge and step 2, `main` points at an asset
   that does not exist yet (first release only; later releases can reuse a published zip).

## Tests

```sh
swift test
```

No test uses the microphone. Tests whose inputs are not installed on the machine are skipped:
Maria's package (`~/Library/Application Support/LingoSpeak/packages/maria.lsavatar` and the
shared encoder beside it), the recorded sentence the voice agent test answers, and the default voice
models. The engine tests fall back to a generated tone when the recording is missing. The tests that
check the lips against the sound play a few seconds of speech through the speakers.

## Status

Version 0.1.0, macOS only. The binary is published on this repository's `v0.1.0` release as a
remote binary target with a checksum, so consumers need no runtime checkout; see Install for
the private-repository fetch limitation and the working download path. iOS 17 is declared, but
the binary has no iOS slices yet (macOS slices only), so iOS builds do not link.
