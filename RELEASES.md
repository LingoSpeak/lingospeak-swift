# Releases — Apple (macOS and iOS)

How a Swift SDK release is cut, and what still blocks the current work. The
executable flow is `scripts/release.sh` in this repo and
`scripts/build-xcframework.sh` in `lingospeak-runtime`, by way of the
"Releasing" section of the README.
Programme policy lives in `lingospeak-ai/docs/RELEASES.md`. Nothing in this
document publishes anything by itself.

## Versioning

- The tag is the version: `vX.Y.Z`, lightweight, created by
  `scripts/release.sh --publish-only` through `gh release create`.
  `LingoSpeak.version` in `Sources/LingoSpeak/LingoSpeak.swift` is the
  working version on `main` and carries a `PATCH` bump on every commit.
- Pre-1.0 rules (lingospeak-ai `docs/RELEASES.md` section 2): a `MINOR` cut
  ships new public API, a `PATCH` cut ships fixes only. Tags are never
  moved, deleted or reused.
- The runtime carries the same version string in its own repo. The swift
  tag is cut only at a merged commit whose `Package.swift` binary target
  was built from the runtime commit tagged with that same version. Never
  tag swift ahead of runtime.
- Between cuts the two numbers move independently. The runtime workspace
  version in its `Cargo.toml` is its source, and the binary reports it
  through `ls_version()`, so a shipped binary's runtime version need not
  equal the SDK tag. The release notes record both SHAs and both versions.

## Build

1. From a clean runtime checkout at the build commit:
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

Every release zip is published twice with identical bytes, because
SwiftPM cannot fetch a private GitHub release asset unauthenticated:

- the public R2 mirror (bucket `lingospeak-downloads`), at
  `<MIRROR_BASE_URL>/releases/vX.Y.Z/LingoSpeakCore.xcframework.zip`,
  which is the URL `Package.swift` carries, and
- release `vX.Y.Z` of this repository, as the same-named asset.

Mirror credentials reach the operator shell through Fort
(`lingospeak-web/prod`), by name only, never committed and never
printed: `LSW_DOWNLOADS_R2_ACCESS_KEY_ID`,
`LSW_DOWNLOADS_R2_SECRET_ACCESS_KEY` and `LSW_DOWNLOADS_R2_ENDPOINT`.
The script maps the credentials to `AWS_ACCESS_KEY_ID` and
`AWS_SECRET_ACCESS_KEY` for the `aws` call only. It also accepts
`LSW_DOWNLOADS_R2_ACCOUNT_ID` in place of `LSW_DOWNLOADS_R2_ENDPOINT`
and builds the endpoint from it. The publish step runs under:

`fort run --repo lingospeak-web --env prod --keys LSW_DOWNLOADS_R2_ACCESS_KEY_ID,LSW_DOWNLOADS_R2_SECRET_ACCESS_KEY,LSW_DOWNLOADS_R2_ENDPOINT --mode env -- scripts/release.sh --publish-only out/LingoSpeakCore.xcframework.zip <version>`

The sha256 of the zip is the `Package.swift` checksum. `scripts/release.sh`
prints it at build time and again at publish time. Before announcing a
release, download the mirror object and re-hash it. The v0.2.0 precedent:
142904025 bytes, sha256
`913a536a290f70f7fbc98794737f9f1a074e894496b49dcd0d882c6797ca0a94`, built
from runtime commit `2864ec6`, verified by public HEAD and a downloaded
sha256 match (PR 9).

## Docs pins

In the same PR that lands the `Package.swift` snippet, update every pin
that names the shipped version. Documentation never moves ahead of the
tag:

- `Package.swift`: mirror URL and checksum.
- `LingoSpeak.version`: set for the `MINOR` cut itself.
- `README.md` Install: version, zip size, sha256, mirror URL,
  `from: "X.Y.Z"`, and the `gh release download` fallback version.
- `Sources/LingoSpeak/LingoSpeak.docc/GettingStarted.md`: the
  `from: "X.Y.Z"` dependency line, the mirror URL, and any "since version"
  claim.
- Release notes: written by `scripts/release.sh` from the zip size, the
  sha256, the swift tag target and the runtime build commit. Keep that
  shape.

Not pins: the demo `MARKETING_VERSION` is the demo app's own version, and
the example versions in the `scripts/release.sh` header are not
release-facing.

## What still blocks the current work

- The issue 69 Wave 3 gate passed on 2026-12-17 (counted run 5). Release
  0.3.1 (2026-12-17) lifted the hold; before it, release PRs stayed draft
  and nothing was tagged or published. The 0.3.0 tag resolved to an older
  package source, so 0.3.1 is the first resolving tag that carries the
  current work (see CHANGELOG).
- `KeychainCredentialStore` and the demo that uses it ship in 0.3.1; the
  0.3.0 tag resolved to older source without them. They are not in 0.2.0.
  An app pinning 0.2.0 must use `LingoSpeak.setCredential(_:)` instead.
- iOS acceptance needs a physical device. An earlier simulator run is
  reported as 8 skipped, 7 failed and 0 counted. No in-repo record
  cites those counts, so they are unverified here. Simulator results
  are link proof in any case. The 10-minute soak, frame rate, memory and
  thermal gates on a physical iPhone and iPad (lingospeak-ai
  `docs/NATIVE_PLAN.md` sections 4 and 6) are still open.
- Runtime version alignment at the cut is manual. The release PR must
  confirm the runtime tag at the build commit and the versions recorded
  in the notes, because `ls_version()` follows the runtime workspace
  version, not the SDK tag.
