# Contributing

Thanks for considering a contribution to the LingoSpeak Swift SDK.

## Setup and checks

Run every command in the README "Checks (run locally)" section before
opening a pull request: the microphone-lock source check, package
resolve, build and test, both DocC documentation builds, and the
generic iOS device and simulator builds — plus the demo build and
the iOS test-host credential-store tests listed there. The same
checks run in GitHub Actions on every pull request and push to
`main` (`.github/workflows/swift-checks.yml`).

Requirements: Xcode 27 (or a Swift 6.x toolchain for the `swift`
commands) and XcodeGen for the demo and test-host builds. No check
needs an account, a credential, a microphone, or any file outside
this repository: tests whose inputs are not installed are skipped.

## Pull requests

- Keep the change scoped, and describe what changed and how you
  verified it (commands run and results).
- Do not include credentials, tokens, or private deployment details.
- Version bumps, the engine binary pin, and changelog entries are
  handled by the maintainers at release time; please do not change
  the pinned binary URL or checksum in a pull request.

## Reporting issues

Open an issue with the package version, your macOS or iOS version and
Xcode version, and a minimal reproduction. For suspected
vulnerabilities, follow [SECURITY.md](SECURITY.md) instead of opening
a public issue.
