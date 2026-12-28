# AGENTS.md — lingospeak-swift

Read README.md first. It describes what the product does and covers install, quickstart, the documentation build and tests.

## Nothing stale is kept
Delete backups, archives, old footage, artifacts, test output, superseded documents, finished branches and unused code as soon as nothing uses them. Do this in the change that makes them obsolete, not later. Keep no fallback paths and no copies just in case; git history is enough. Before deleting, check that no code, test, script, running job or current plan uses it. Not stale: files in use, uncommitted work of others, and the rolling nightly copy of a live database.

## Descriptions

- README opening paragraphs and package metadata descriptions say what the product does. Never name underlying technologies, frameworks or engines there. Body docs (install, APIs, build) may name them.

## Checks (run locally)

GitHub Actions run the same checks on every pull request and push to
`main` (`.github/workflows/swift-checks.yml`), a daily canary installs
the latest published release by tag (`.github/workflows/daily.yml`),
and a release tag is verified end to end
(`.github/workflows/release.yml`). Before pushing or merging, run
every command in README.md "Checks (run locally)" as well: the
`swift package resolve`, `swift build` and `swift test` commands, the
two `xcodebuild docbuild` commands, the two generic iOS `xcodebuild
build` commands, and the demo build under `Examples/LingoSpeakDemo`.
The full list needs Xcode 27 and, for the demo build, XcodeGen. See
README.md "Checks (run locally)".

Tests and scripts never open a real microphone: browsers start with a fake audio device, simulators refuse input at compile time.
