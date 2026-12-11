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

The runtime binary is built locally for now. Clone this repository next to a checkout of the
runtime (`~/Development/lingospeak-runtime`, or set `LINGOSPEAK_RUNTIME`), build the binary, then
resolve the package:

```sh
scripts/bootstrap.sh      # builds Frameworks/LingoSpeakCore.xcframework from the runtime
swift package resolve
```

`scripts/bootstrap.sh` runs the runtime's `scripts/build-xcframework.sh`, from any directory, and
prints where the binary is and its size (about 350 MB: the whole runtime, with its on-device
inference code, as one static library). The first build compiles the runtime in release mode and takes a while; later ones
reuse the runtime's build. The system frameworks and libraries the binary needs are already in
`Package.swift`; the build also lists them in `Frameworks/link-flags.txt`.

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

Releases will carry the binary as a URL with a checksum, so that the package resolves without the
runtime checkout. Until then, `Frameworks/` is built by `scripts/bootstrap.sh` and is not in git.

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

## Tests

```sh
scripts/bootstrap.sh
swift test
```

No test uses the microphone. Tests whose inputs are not installed on the machine are skipped:
Maria's package (`~/Library/Application Support/LingoSpeak/packages/maria.lsavatar` and the
shared encoder beside it), the recorded sentence the voice agent test answers, and the default voice
models. The engine tests fall back to a generated tone when the recording is missing. The tests that
check the lips against the sound play a few seconds of speech through the speakers.

## Status

Version 0.1.0, macOS only. The binary is built from the runtime checkout rather than downloaded;
releases will carry it as a URL with a checksum. iOS 17 is declared, but the binary has no iOS slices
yet, so iOS builds do not link.
