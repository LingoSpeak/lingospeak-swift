# Releases — Apple (macOS and iOS)

How a Swift SDK release is cut, and what still blocks the current work. The
executable flow is `scripts/release.sh` in this repo and
`scripts/build-xcframework.sh` in the runtime repository.
Nothing in this document publishes anything by itself.

## Versioning

- The tag is the version: `vX.Y.Z`, lightweight, created by
  `scripts/release.sh --publish-only` through `gh release create`.
  `LingoSpeak.version` in `Sources/LingoSpeak/LingoSpeak.swift` is the
  working version on `main` and carries a `PATCH` bump on every commit.
- Pre-1.0 rules: a `MINOR` cut
  ships new public API, a `PATCH` cut ships fixes only. Tags are never
  moved, deleted or reused.
- The runtime carries the same version string in its own repo. The swift
  tag is cut only at a merged commit whose `Package.swift` binary target
  was built from the runtime commit tagged with that same version. Never
  tag swift ahead of runtime.
- Between cuts the two numbers move independently. The runtime workspace
  version in its own manifest is its source, and the binary reports it
  through `ls_version()`, so a shipped binary's runtime version need not
  equal the SDK tag. The release notes record both SHAs and both versions.

## Build

1. From a clean runtime checkout at the build commit, with
   `LINGOSPEAK_RUNTIME` set to that checkout:
   `scripts/release.sh --dry-run <version> out` in this repo. It runs the
   runtime `scripts/build-xcframework.sh`, which builds the macOS slices
   (`aarch64-apple-darwin`, `x86_64-apple-darwin`) and the iOS slices
   (`aarch64-apple-ios` device, mandatory, plus `aarch64-apple-ios-sim`
   and `x86_64-apple-ios` merged for the simulator), avatar-only on iOS.
   It zips `LingoSpeakCore.xcframework.zip` and prints the `Package.swift`
   binary target snippet with the sha256. Nothing is published.
2. Land that snippet in `Package.swift` on `main` through a PR.
3. Tag the runtime repo `v<version>` at the build commit recorded in
   step 1, and confirm that tag exists. The runtime and swift tags name
   one release, and swift is never tagged first.
4. Publish the already-built zip, without rebuilding:
   `scripts/release.sh --publish-only out/LingoSpeakCore.xcframework.zip <version>`.
   Publish promptly after the merge in step 2. Between the merge and this
   step, `main` points at a mirror URL whose object does not exist yet.

Local checks before any of this: `swift package resolve && swift build &&
swift test` (see AGENTS.md "Checks (run locally)"). The simulator is
build and link proof only. It is never acceptance evidence.

## Signing

The release has no signing step today, and none is invented here. The
binary is a static library inside an XCFramework zip. SwiftPM verifies
the zip against the `Package.swift` checksum, and the consumer app signs
the app that links it. There is no Developer ID signing or notarization
of the XCFramework in `scripts/release.sh`. The demo app builds with an
ad-hoc manual signature (`Examples/LingoSpeakDemo/project.yml`), which is
a demo setting, not a release signature. Direct distribution of the
framework outside SwiftPM would need that work decided and recorded
before it ships.

## Artifacts and checksums

Every release zip is published twice with identical bytes:

- the public downloads mirror, at
  `<MIRROR_BASE_URL>/releases/vX.Y.Z/LingoSpeakCore.xcframework.zip`,
  which is the URL `Package.swift` carries, so SwiftPM fetches it
  unauthenticated, and
- release `vX.Y.Z` of this repository, as the same-named asset.

The mirror credentials are bucket-scoped, are kept by the maintainers
outside this repository, and reach the script through its environment
only; their names and values are not recorded here.

The sha256 of the zip is the `Package.swift` checksum. `scripts/release.sh`
prints it at build time and again at publish time. Before announcing a
release, download the mirror object and re-hash it.

## Docs pins

In the same PR that lands the `Package.swift` snippet, update every pin
that names the shipped version. Documentation never moves ahead of the
tag:

- `Package.swift`: mirror URL and checksum.
- `LingoSpeak.version`: set for the `MINOR` cut itself.
- `README.md`: the Install `from: "X.Y.Z"` line, the zip sizes, and the
  Status version.
- `Sources/LingoSpeak/LingoSpeak.docc/GettingStarted.md`: the
  `from: "X.Y.Z"` dependency line and any "since version" claim.
- Release notes: written by `scripts/release.sh` from the zip size, the
  sha256, the swift tag target and the runtime build commit. Keep that
  shape.

Not pins: the demo `MARKETING_VERSION` is the demo app's own version, and
the example versions in the `scripts/release.sh` header are not
release-facing.

## What still blocks the current work

- iOS acceptance needs a physical device. Simulator results
  are link proof only. The 10-minute soak, frame rate, memory and
  thermal gates on a physical iPhone and iPad are still open.
- Runtime version alignment at the cut is manual. The release PR must
  confirm the runtime tag at the build commit and the versions recorded
  in the notes, because `ls_version()` follows the runtime workspace
  version, not the SDK tag.
