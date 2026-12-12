# Project guidance

Near But Far pairs a Mac with an iPhone over Bluetooth. The macOS app uses SwiftUI and AppKit; the iOS app uses SwiftUI and UIKit; shared protocol and presence code lives in `Sources/Shared`. The Rust bridge and its build guide are under `Rust/NearButFarSession/`.

## Code map

- `Sources/Mac/`: macOS menu bar app, pairing UI, coordinator, and deterrent screen.
- `Sources/iOS/`: iPhone app and Bluetooth companion.
- `Sources/Shared/`: code used by both app targets.
- `Tests/NearButFarTests.swift`: Xcode test target.
- `docs/superpowers/specs/` and `docs/superpowers/plans/`: design and implementation records.

## Build and test

- The README requires Xcode command line tools and `rustup`. Build the Rust XCFramework from the repository root with `Rust/NearButFarSession/build-xcframework.sh`; the first build needs network access.
- Shared Xcode schemes are `NearButFarMac`, `NearButFarPhone`, and `NearButFarTests`.
- Existing project plans document `xcodebuild build -project NearButFar.xcodeproj -scheme NearButFarMac -destination 'platform=macOS'` and `xcodebuild test -project NearButFar.xcodeproj -scheme NearButFarTests -destination 'platform=macOS'`.

## Workflow and release

- Use the linked GitHub issue and the repository's `bug` or `enhancement` labels where they fit. GitHub operations go through `gh`.
- No contribution guide, checked-in CI workflow, release automation, or deployment environment policy was found. Do not infer release or production procedures; ask before an action that depends on one.
- Keep credentials and signing secrets out of source files and logs.

Do not write code comments or docstrings in source code, tests, scripts, configuration, or generated code. This includes inline, block, documentation, TODO, and FIXME comments. Reject newly added code comments or docstrings with the required automatic language-aware check; review alone is insufficient.
