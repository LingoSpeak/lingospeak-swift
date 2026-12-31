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

Pass `onShow` to be told when a picture goes on screen. The closure runs on the main actor, once
for every frame shown, immediately after the frame's picture has been assigned to the view's
layer, and receives the frame shown together with the host time in seconds
(`CACurrentMediaTime()`, sampled immediately before the assignment) at which the picture goes on
screen. The frame's index, `isRepeat`, `isIdle`, `isSpeech` and `audio` are those of the picture
on the screen. Keep the closure brief, and do not keep the frame longer than you need it: its
picture comes from a pool of reusable buffers, and a frame you keep holds its buffer out of
reuse while the engine makes fresh buffers for the frames after it. The host time is on the
host's mach-based elapsed-time clock: it does not follow the wall clock, and only differences
between values taken in the same process are meaningful. The view cannot know when a later
display refresh presents the picture, so the assignment to the layer is the moment reported. A
frame carrying a repeated picture is reported like any other frame, once, with its own index and
`isRepeat` set, although the picture on screen does not change. Without `onShow`, the view takes
no host time for a frame. See ``AvatarView/init(engine:showsFrameRate:pictureDelay:onShow:)``.

Pass `pictureDelay` when your app plays a frame's audio itself and the loudspeaker adds
latency: each picture is then shown that many seconds after it arrives, so the lips stay with
the voice. Set it to the time between handing a frame's audio to your player and hearing it,
such as `AVAudioPlayerNode.outputPresentationLatency`, or `AVAudioSession.outputLatency` on
iPhone. It may change while a call runs when the loudspeaker changes; the view adopts a new
value for the pictures still waiting. The default 0 shows pictures as they arrive.

## Topics

### Views

- ``AvatarView``
