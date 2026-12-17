# ``LingoSpeakUI``

A SwiftUI view that shows an `AvatarEngine`'s frames.

## Overview

`LingoSpeakUI` adds ``AvatarView``, a SwiftUI view that draws an engine's frames into a Core
Animation layer. The view subscribes to the engine's `AvatarEngine.frames()` when it appears
and cancels the subscription when it is removed. It shows pictures only: the sound of the
frames is played by a `VoiceAgent`, or by the app.

```swift
import LingoSpeak
import LingoSpeakUI

struct ContentView: View {
    let engine: AvatarEngine

    var body: some View {
        AvatarView(engine: engine, showsFrameRate: true)
            .aspectRatio(1, contentMode: .fit)
    }
}
```

## Topics

### Views

- ``AvatarView``
