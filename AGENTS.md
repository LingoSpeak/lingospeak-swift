# AGENTS.md — lingospeak-swift

Read README.md first. It describes what the product does and covers install, quickstart, the documentation build and tests.

## Descriptions

- README opening paragraphs and package metadata descriptions say what the product does. Never name underlying technologies, frameworks or engines there. Body docs (install, APIs, build) may name them.

## Checks (run locally)

This repository uses no GitHub Actions. Before pushing or merging, run
`swift package resolve && swift build && swift test` with Xcode 27 or
a Swift 6.x toolchain. See README.md "Checks (run locally)".
