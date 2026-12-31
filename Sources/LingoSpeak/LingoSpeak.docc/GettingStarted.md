# Getting Started

Add the package, set a credential, open Maria, show her frames with their sound, and talk to her.

## Overview

This article walks through a macOS app that shows Maria and lets the user talk with her. Everything
runs on the Mac: the avatar, the transcription, the language model and the voice. Only the account,
the avatar library and the metering of speaking time use the LingoSpeak service.

### Install the package

Add the package to your app's `Package.swift`, or in Xcode as a package dependency:

```swift
dependencies: [
    .package(url: "https://github.com/LingoSpeak/lingospeak-swift.git", from: "0.7.0"),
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

The package wraps the LingoSpeak runtime, a C library built as `LingoSpeakCore.xcframework`.
The engine is a closed-source binary: its source is not part of this package. The
`LingoSpeakCore` target in `Package.swift` is a remote binary target, so SwiftPM downloads the
prebuilt binary from the URL in `Package.swift` and verifies its checksum against
`Package.swift`. No runtime checkout and no GitHub authentication are needed for the binary.

#### Build the binary locally (development)

Runtime developers can build the binary from a checkout of the runtime instead of downloading
it. `scripts/bootstrap.sh` builds `Frameworks/LingoSpeakCore.xcframework` from the runtime named
by the required `LINGOSPEAK_RUNTIME` environment variable (there is no default path):

```sh
LINGOSPEAK_RUNTIME=/path/to/runtime-checkout scripts/bootstrap.sh
```

That only takes effect if you point the `LingoSpeakCore` binary target back at
`Frameworks/LingoSpeakCore.xcframework` in a local, uncommitted edit to `Package.swift`; the
committed manifest always uses the downloaded binary.

The package needs macOS 14 or later. The shipped `LingoSpeakCore.xcframework` is a universal
library (arm64 and x86_64). The engine defaults in ``EngineOptions`` are nevertheless oriented to Apple silicon: the
visual model defaults to ``ComputeUnits/cpuAndNeuralEngine``. On a Mac without a Neural Engine,
set `EngineOptions.visualCompute` to ``ComputeUnits/cpuOnly`` or ``ComputeUnits/cpuAndGPU``.

### Set the credential

The avatar library, downloads and metering need a credential.

During development, set `LINGOSPEAK_API_KEY` in the environment and you are done. That fallback
is development-only: it is only as secret as the shell it runs in, so never ship it.

A shipped app never holds the API key (`ls_...`): anyone can extract it from the app binary and
spend against the account. Instead, the app's own server mints a short-lived runtime token
(`lst_...`) for the signed-in user — the server holds the API key and requests a token from the
service — and the app persists that token in the keychain with ``KeychainCredentialStore``.
Store a freshly minted token with ``LingoSpeak/saveCredential(_:to:)``, and at launch, before
anything talks to the service, load it with ``LingoSpeak/loadCredential(from:)``, which calls
``LingoSpeak/setCredential(_:)`` for you:

```swift
let store = KeychainCredentialStore()          // service ai.lingospeak.sdk, account credential

try LingoSpeak.loadCredential(from: store)     // at launch; nil when nothing is stored yet

// after your server mints a token:
try LingoSpeak.saveCredential("lst_...", to: store)
try LingoSpeak.loadCredential(from: store)

// at sign-out:
try LingoSpeak.clearCredential(from: store)    // removes the stored token and clears the runtime's
```

The store's service and account are injectable, so one app can keep a credential per environment
or per account: `KeychainCredentialStore(service: "ai.lingospeak.sdk-dev", account: "credential")`.
``LingoSpeak/clearCredential(from:)`` also clears the runtime's credential, so the
`LINGOSPEAK_API_KEY` fallback applies again — that fallback is for development, never a shipped
app.

```swift
LingoSpeak.setCredential("lst_...")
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
Audio fed before they are ready is kept and drawn as soon as they are, so the first reply can wait
for the load, a few seconds and longer on a first launch. An app that must know when the models
are ready can poll ``AvatarEngine/stats`` for `ready`.

### Show the frames and play their audio

``AvatarEngine/frames()`` returns a stream of ``AvatarFrame`` values. Every call makes a new
subscriber, so a view and an audio player can read the same frames. In SwiftUI, `AvatarView` does
the drawing:

```swift
import LingoSpeak
import LingoSpeakUI

struct MariaView: View {
    let engine: AvatarEngine

    var body: some View {
        AvatarView(engine: engine, showsFrameRate: true)
            .aspectRatio(1, contentMode: .fit)
    }
}
```

A reader that falls behind does not lose sound: beyond a bound of pictures kept for it, its oldest
pictures are dropped instead and those frames arrive carrying the last kept picture repeated, with
their own audio. ``AvatarFrame/isRepeat`` says which frames carry such a repeated picture, and
``EngineStats/repeatedPictures`` in ``AvatarEngine/stats`` counts the repeated pictures delivery
has made since the engine opened.

`AvatarView` can report when a picture goes on screen. Pass `onShow` to be told, on the main
actor and once for every frame shown, the frame shown and the host time in seconds
(`CACurrentMediaTime()`, taken as the picture is assigned to the view's layer) at which it goes on
screen. The frame's `index`, `isRepeat`, `isIdle`, `isSpeech` and `audio` are those of the picture
on the screen; keep the closure brief, and do not keep the frame longer than you need it, because
its picture comes from a pool of reusable buffers. See `AvatarView` in the `LingoSpeakUI`
documentation for exactly what the two values mean:

```swift
AvatarView(engine: engine, showsFrameRate: false, onShow: { frame, hostTime in
    // frame: the frame shown; hostTime: seconds on the host's elapsed-time clock
})
```

An app that plays a frame's audio itself hears it only after its loudspeaker's latency, while
the picture is already on screen. Pass `pictureDelay` — the seconds between handing a frame's
audio to your player and hearing it, such as `AVAudioPlayerNode.outputPresentationLatency`, or
`AVAudioSession.outputLatency` on iPhone — and `AvatarView` shows each picture that long after
it arrives, so the lips stay with the voice. The delay may change while a call runs, when the
loudspeaker changes; the view adopts a new value for the pictures still waiting. The default
is 0: pictures are shown as they arrive.

```swift
player.play()
let delay = player.outputPresentationLatency
AvatarView(engine: engine, pictureDelay: delay)
```

To make Maria say something, feed the engine audio. A reply starts with the first samples and ends
with ``AvatarEngine/flushTail()``:

```swift
await engine.feed(speech, sampleRate: 24_000)   // mono float32 at any rate
await engine.flushTail()
```

To feed a sound file, read it with ``AudioFileReader``:

```swift
let speech = try AudioFileReader.read(url)
await engine.feed(speech.samples, sampleRate: Int(speech.sampleRate))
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

#### Install the voice models first

The voice models must be installed before the first `agent.start()`; they are not part of the
package. Install them from the SDK, into the default folder or one you choose:

```swift
try await VoiceModels.install()   // or VoiceModels.install(into: someModelsFolder)
```

If you have been given the LingoSpeak runtime CLI, it can pull the same default models:

```sh
lingospeak models pull default                # installs the default voice models (checksums checked)
ls ~/Library/Application\ Support/LingoSpeak/models   # verify the models are there
```

Without the voice models in that folder, `VoiceAgent` cannot start. Installing them is a
prerequisite for using the voice agent; the avatar-only engine surface does not need it.

The default preset downloads about 3.3 GB, plus unpacking and checksum checking. How long that
takes depends on your connection; it is a one-time install, and re-running the install
keeps files that are already right. If you set
``VoiceAgent/Config/modelsDirectory``, point it at the folder the install used.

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

The repository's `Examples/LingoSpeakDemo` is a macOS app that puts this together. It opens a
local avatar package by default (Maria's, if it is already installed on this Mac — see
`--avatar` below) or an avatar downloaded from your organization's library with a credential,
shows it with a frame rate overlay, and talks with you through the microphone. To run it you need
XcodeGen, an avatar package plus the shared encoder resource, the voice models for the voice
agent, a credential for library downloads and metering, and microphone permission (or a WAV file
via `--input-wav`). Its Xcode project is generated from `project.yml`, and it builds with
`xcodebuild`; the README's Demo section lists every prerequisite and the commands. On iOS there
is no demo app: the SDK is avatar-only there, and that support is not yet proven on a physical
device.
