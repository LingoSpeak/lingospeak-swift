# AGENTS.md — lingospeak-swift

Read README.md first. It describes what the product does and covers install, quickstart, the documentation build and tests.

## Descriptions

- README opening paragraphs and package metadata descriptions say what the product does. Never name underlying technologies, frameworks or engines there. Body docs (install, APIs, build) may name them.

## Checks (run locally)

This repository uses no GitHub Actions. Before pushing or merging, run
every command in README.md "Checks (run locally)": the `swift package
resolve`, `swift build` and `swift test` commands, the two `xcodebuild
docbuild` commands, the two generic iOS `xcodebuild build` commands,
and the demo build under `Examples/LingoSpeakDemo`. The full list
needs Xcode 27 and, for the demo build, XcodeGen. See README.md
"Checks (run locally)".
