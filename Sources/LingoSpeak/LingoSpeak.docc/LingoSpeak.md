# ``LingoSpeak``

Photorealistic talking avatars, and spoken conversations with them, running entirely on the device.

## Overview

LingoSpeak draws an avatar, such as Maria, that speaks the audio you give it. An ``AvatarEngine``
takes audio in and hands out frames at 25 a second; each frame carries the picture and the 40 ms of
audio it shows, so playing a frame's audio as the frame is shown keeps the lips and the voice
together. Between replies the film plays on as filmed, with its mouth at rest.

A ``VoiceAgent`` turns the avatar into someone to talk to. It listens to the microphone with echo
cancellation, transcribes the user, writes a reply with a local language model, and speaks it
through the avatar, with no network. The user can interrupt the avatar by speaking over it.

A ``Narration`` speaks a text whole from a voice folder — a line for a video, say — and gives
back the sound with every word's begin and end in it, so the words can be shown as they are
spoken. It never touches the microphone and never uses a network.

The LingoSpeakUI library adds `AvatarView`, a SwiftUI view that shows an engine's frames.

The engine itself is a closed-source binary (`LingoSpeakCore.xcframework`, downloaded and
checksum-verified by SwiftPM); this package is the Swift wrapper around it. The full voice agent
is available on macOS only. On iOS the package is avatar-only, and iOS support is not yet proven
on a physical device.

```swift
import LingoSpeak
import LingoSpeakUI

LingoSpeak.setCredential("lst_...")
let maria = try AvatarPackage(url: try await Avatars.fetch(id: "maria"))
let engine = try await AvatarEngine.open(maria)
let agent = VoiceAgent(avatar: engine)
// Install the voice models first (see the Getting Started article).
try await VoiceModels.install()
try await agent.start()

// In a SwiftUI body:
AvatarView(engine: engine)
```

## Topics

### Essentials

- <doc:GettingStarted>
- ``LingoSpeak/LingoSpeak``
- ``LingoSpeakError``

### Avatars

- ``Avatars``
- ``AvatarSummary``
- ``DownloadProgress``
- ``AvatarPackage``

### The avatar engine

- ``AvatarEngine``
- ``OfflineRender``
- ``EngineOptions``
- ``Pacing``
- ``ComputeUnits``
- ``AvatarFrame``
- ``AudioFileReader``
- ``EngineEvent``
- ``EngineStats``
- ``StageStats``
- ``ComputePlan``

### Conversations

- ``VoiceAgent``
- ``VoiceModels``
- ``VoiceEvent``
- ``TurnTimeline``

### Narration

- ``Narration``

### The account

- ``Account``
- ``CredentialStore``
- ``KeychainCredentialStore``
- ``CredentialStoreError``
