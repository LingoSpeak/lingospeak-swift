# Changelog

All notable changes to the LingoSpeak Swift SDK are recorded here. This
project follows [Keep a Changelog](https://keepachangelog.com/).

## [0.7.2] - 2027-01-01

### Added

- `OfflineRender`: turn a whole sound into pictures one at a time, without losing or repeating
  a picture, however slowly the pictures are written; it takes the same encoder resource as a
  live engine.
- `AvatarFrame.filmIndex`: which picture of the film a frame was drawn from.
- `Narration` (macOS): speak a text whole from a voice folder and get the sound back with every
  word's begin and end in it; words no rule can sound are reported as unspoken.

### Fixed

- A repeated picture now carries the film place of the picture standing in for it.

## [0.7.1] - 2026-12-31

The engine now reports how much of the played sound the listener has heard, carried across every timeline reset. This release changes only the Swift wrapper; the binary is unchanged from the previous release.

## [0.7.0] - 2026-12-31

### Added

- `AvatarFrame.isRepeat`: whether a frame carries the last kept picture repeated because its
  reader fell behind, rather than a picture of its own.
- `EngineStats.repeatedPictures`: the repeated pictures delivery has made since the engine
  opened, counted where each repeat is decided.
- `AvatarView(engine:showsFrameRate:onShow:)`: reports each picture shown, with the frame shown
  and the host time in seconds at which it goes on screen.
- `AvatarView`'s `pictureDelay`: shows each picture that many seconds after it arrives, for
  an app that plays a frame's audio itself through a loudspeaker or display with latency.
  A delay changed during a call applies to the pictures still waiting at once.

### Fixed

- A slow reader no longer loses sound. `frames()` now delivers every frame's
  audio in order, however long the reader stood still; pictures are bounded
  instead (at most 25 distinct pictures per subscriber), and frames past the
  bound arrive carrying the last kept picture repeated, with their own audio.
- With the next runtime, a reply's closing pictures after a stop are drawn
  from the silence that was actually heard, and a repeated interrupt no
  longer composes a second close from a stale one.

## [0.6.1] - 2026-12-28

0.6.0 was never released separately; its changes ship in 0.6.1.

### Added

- `EngineOptions.pictureStride` and `AvatarEngine.setPictureStride(_:)`: at 2 every second
  picture repeats the one before while the film keeps its speed, for a phone that runs hot.
- `EngineEvent.resumed`: the sound of a stalled reply is back.

### Changed

- A reply's first pictures are drawn from one second of real silence before it.
- The model alone moves the mouth: no speech gate, no forced closing.
- Stop goes into the film at once: no drawn close.
- The film keeps moving while the models load.
- With the next runtime, a gap in a reply's sound no longer holds the last picture: the
  mouth closes and the avatar keeps moving. `stalled` still comes two seconds after the
  sound ran out.
- When a playing reply has no new picture, the last one is held until the next one comes
  or the reply ends. It no longer fades into the resting picture after two seconds.
  **A reply that is never ended stays frozen: your app has to end it**, with `flushTail()`
  or `interrupt()`. `stalled` is still sent after two seconds, so you can act on it.
  `VoiceAgent` ends its own replies when one fails or the agent is stopped.

### Known

- The Maria packages that ship with this release carry the lip model used with
  hosted calls. In Spanish and French the mouth opens a little less wide with it;
  that is hardly seen in a call.

## [0.5.4] - 2026-12-24

### Fixed

- Every avatar now blinks with its own eyes.
- Stopping a reply no longer breaks up an upright picture.

### Changed

- The engine is named `lingospeak` in library requests; avatar packages you
  already have open unchanged.

## [0.5.3] - 2026-12-23

### Added

- `AudioFileReader.read(_:sampleRate:)` reads an audio file into mono
  float32 samples, optionally converted to another rate.

### Fixed

- Reading an audio file returns all of its frames. Some files, such as
  mono float32 WAV, lost the end, which also affected
  `VoiceAgent` input from a file.

## [0.5.2] - 2026-12-23

### Added

- The engine binary is now built from runtime 0.2.101, which can play a
  package's idle stretches back and forth as a walking idle when the
  package asks for it, and decodes package frames lazily in a windowed
  cache. Packages without the new fields play as before.
- Engines can return upright frames: set `EngineOptions.frameMode` to
  `.upright` to receive the package's whole source frame instead of the
  square picture. Square remains the default for every package.

## [0.5.1] - 2026-12-22

### Fixed

- The demo no longer stores long-lived API keys; it accepts only short-lived
  runtime tokens.

## [0.5.0] - 2026-12-22

### Added

- `VoiceModels.install(into:progress:)` installs the default voice models the voice
  agent needs, into the default models folder or one you choose. It reports the folder
  used, the artifact ids installed and the total bytes, and keeps files that are
  already right on a re-run.

## [0.4.2] - 2026-12-22

### Fixed

- A frame drawn late during a reply no longer inserts silence into the
  reply or pushes the rest of the reply later. Its sound plays back to
  back with the previous frame's sound, and its picture is dropped when
  it would show too long after its sound, so the mouth catches up.
- Fixed model extraction for packages that store a model as a single
  file instead of a folder, so those packages open correctly.

## [0.3.1] - 2026-12-17

### Fixed

- The 0.3.0 release tag resolved to an older package source. Version
  0.3.1 carries the current package source with the same runtime
  binary (checksum unchanged) and the version reported by the package
  updated to match.

## [0.3.0] - 2026-12-17

### Added

- Saving, loading, and clearing your app's credential: `LingoSpeak.saveCredential(_:to:)`,
  `LingoSpeak.loadCredential(from:)`, and `LingoSpeak.clearCredential(from:)`, backed by
  `CredentialStore` and `KeychainCredentialStore`. A shipped app can keep a short-lived
  credential given to it by your server, load it at launch, and remove it when it is no
  longer needed.
- `EvalSnapshot` and `FramePullRecord`, for capturing what a session produced: the
  session's statistics and a record for each picture shown, written to a file with
  `write(to:)` or handed back as text lines with `jsonLines()`.
- A `stalled` event your app can observe when a reply delivers no new picture for two
  seconds.

### Changed

- On iOS, a credential your app saves now stays on that device only and is not carried
  to another device through a device backup. A credential saved by an earlier version
  adopts this on its next save.

### Fixed

- A brief delay while a reply is playing no longer shows the resting picture in the
  middle of the reply and then cuts back to speech: the last picture is held instead,
  and if the delay lasts two seconds the picture fades smoothly to rest rather than
  staying frozen on a speech picture.
- Reply pictures are now shown in the order they arrive, even when the player is not
  yet ready to pace them.
