# Getting Started

Add the package, set a credential, open Maria, show her frames with their sound, and talk to her.

## Overview

This article walks through a macOS app that shows Maria and lets the user talk with her. Everything
runs on the Mac: the avatar, the transcription, the language model and the voice. Only the account,
the avatar library and the metering of speaking time use the LingoSpeak service.

### Install the package

The package wraps the LingoSpeak runtime, a C library that is built as
`LingoSpeakCore.xcframework`. Until releases carry a prebuilt binary, build it once from a
checkout of the runtime, then resolve the package:

```sh
git clone https://github.com/LingoSpeak/lingospeak-swift.git
cd lingospeak-swift
scripts/bootstrap.sh          # builds Frameworks/LingoSpeakCore.xcframework
swift package resolve
```

Add it to your app's `Package.swift`, or in Xcode as a local package:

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

The package needs macOS 14 or later on Apple silicon.

### Set the credential

The avatar library, downloads and metering need a credential. During development, use your API
key; a shipped app should get a short-lived runtime token from its own server instead, and never
hold the API key.

```swift
LingoSpeak.setCredential("lst_...")       // or set LINGOSPEAK_API_KEY in the environment
let account = try await LingoSpeak.account()
print(account.organization.name, account.plan.name, account.balanceCredits)
```

### Open Maria

Download Maria's package (it is cached after the first time), check it, and open an engine for it:

```swift
let url = try await Avatars.fetch(id: "maria") { progress in
    print("downloaded \(Int((progress.fractionCompleted ?? 0) * 100))%")
}
let maria = try AvatarPackage(url: url)       // 512 x 512, 25 fps
let engine = try await AvatarEngine.open(maria)
```

``AvatarEngine/open(_:options:)`` starts a metering session for the speaking time. It throws
``LingoSpeakError/refused(_:)`` when the service refuses it, for example for lack of balance. For
offline development, ``EngineOptions/metering`` can be turned off.

The engine's models load on its own thread after `open` returns; idle frames are available at once.

### Show the frames and play their audio

``AvatarEngine/frames()`` returns a stream of ``AvatarFrame`` values. Every call makes a new
subscriber, so a view and an audio player can read the same frames. In SwiftUI, `AvatarView` does
the drawing:

```swift
import LingoSpeakUI

struct MariaView: View {
    let engine: AvatarEngine

    var body: some View {
        AvatarView(engine: engine, showsFrameRate: true)
            .aspectRatio(1, contentMode: .fit)
    }
}
```

To make Maria say something, feed the engine audio. A reply starts with the first samples and ends
with ``AvatarEngine/flushTail()``:

```swift
await engine.feed(speech, sampleRate: 24_000)   // mono float32 at any rate
await engine.flushTail()
```

Each reply frame carries its 40 ms of audio in ``AvatarFrame/audio``, at the rate that was fed.
Play each frame's audio when you show the frame, and the lips and the sound stay together:

```swift
for await frame in await engine.frames() where !frame.isIdle {
    player.scheduleBuffer(frame.audio)   // after converting to the player's format
}
```

A ``VoiceAgent`` does this for you.

### Talk with the microphone

``VoiceAgent`` listens, transcribes, answers and speaks through the avatar. Its voice models live in
`~/Library/Application Support/LingoSpeak/models`.

```swift
let agent = VoiceAgent(avatar: engine)
Task {
    for await event in await agent.events() {
        switch event {
        case .finalTranscript(_, let text): print("You: \(text)")
        case .replyTextDelta(_, let text): print(text, terminator: "")
        case .timeline(let timeline):
            print("\nanswered \(timeline.speechEndToFirstAudioMs ?? 0) ms after you stopped")
        default: break
        }
    }
}
try await agent.start()     // asks for the microphone, then loads the models
```

The microphone is captured with the system's voice processing, which removes Maria's own voice
from it. That is what lets the user interrupt her by speaking, and keeps her from interrupting
herself. The app must:

- Add `NSMicrophoneUsageDescription` to its Info.plist.
- If it is sandboxed, have the `com.apple.security.device.audio-input` entitlement.

To test without a microphone, use a recording: `try await agent.start(input: .wavFile(url))`.

Stop the agent before the engine, and quiesce everything when the app quits, so that the last
usage reports are sent:

```swift
await agent.stop()
await engine.shutdown()
AvatarEngine.quiesceAll()      // in applicationWillTerminate
```

### Run the demo

The repository's `Examples/LingoSpeakDemo` is a macOS app that puts this together: it fetches Maria,
shows her with a frame rate overlay, and talks with you through the microphone. Its Xcode project
is generated from `project.yml`, and it builds with `xcodebuild`; the README has the commands.
