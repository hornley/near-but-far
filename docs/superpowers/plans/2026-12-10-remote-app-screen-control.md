# Remote App Screen Control over Tailscale Implementation Plan

**Issue:** [#27 — Add remote app-screen control over Tailscale](https://github.com/hornley/near-but-far/issues/27)  
**Branch:** `t3/remote-mac-lock-unlock`  
**Approved spec:** `docs/superpowers/specs/2026-12-10-remote-app-screen-control-design.md`

## Goal

Let the paired iPhone activate and dismiss Near But Far's app-owned Mac screen over the Mac's Tailscale IPv4 address while keeping Bluetooth presence monitoring independent. The phone continues to use its existing app-screen action and signal line. Bluetooth control shows its RSSI; remote control shows exactly `Tailscale`.

## Architecture

Each TCP connection uses a separate `PeerSession` with the existing paired identity and Noise authentication. A bounded length-prefixed stream adapter reassembles complete records before passing them to `PeerSession`. The Mac coordinator remains the authority for app-screen state and publishes changes to every authenticated session. The Mac listener is opt-in and binds only to its current Tailscale IPv4 address. The iPhone opens its saved endpoint while the status screen is foregrounded when BLE is not authenticated, and prefers BLE whenever that session is available.

Bluetooth presence, countdowns, and signal reporting remain BLE-owned. Remote TCP accepts only the existing app-screen activate and dismiss commands. State is reported by the Mac; the phone disables actions until the current session has supplied a fresh state snapshot.

## Stack and constraints

- Swift, SwiftUI, AppKit, UIKit, Network framework, CoreBluetooth, and the existing Noise bridge.
- The listener uses fixed TCP port `52743`; the phone's saved IP and port remain editable.
- Candidate Mac addresses must be IPv4 addresses in `100.64.0.0/10` on a `utun` interface. If no unique candidate is available, the listener stays unavailable and explains why. It never falls back to `0.0.0.0` or another interface.
- Do not add source comments or docstrings. The automatic comment gate is part of this change.
- Low Power Mode, actual macOS account locking, screenshots, sleep/wake, local-Wi-Fi fallback, public listeners, and cloud relays remain out of scope.

## File map

- `Sources/Shared/PeerSession.swift` — shared bounded TCP stream framing support.
- `Sources/Mac/` — opt-in Tailscale listener, coordinator routing, and Settings controls.
- `Sources/iOS/` — saved endpoint, remote client, state selection, and signal-line presentation.
- `NearButFar.xcodeproj/project.pbxproj` — explicit file references and target membership for new Swift files.
- `Tests/NearButFarTests.swift` — stream framing behavior checks.
- `scripts/check_added_comments.py` and `.github/workflows/no-code-comments.yml` — required language-aware comment gate.
- `docs/verification/remote-app-screen-control.md` — executable verification guide for app QA.

## Dependency order

```text
Wave 1: Task 1 shared framing + tests | Task 5 comment gate + CI | Task 6 verification guide
Wave 2: Task 2 Mac listener/coordinator/UI | Task 3 iPhone client/UI  (after Task 1)
Wave 3: Task 4 Xcode project integration  (after Tasks 2 and 3)
Final: integrated review, required checks, app QA, and PR preparation
```

Wave 1 tasks have exclusive file ownership and can run together. Tasks 2 and 3 own different platform files. Task 4 owns the Xcode project file so platform workers do not contend over project registration. Downstream tasks stay queued until dependencies pass review.

## Task 1 — Add bounded TCP record framing

**Owner:** Implementer — GPT-6 Luna, Medium reasoning.  
**Depends on:** None.  
**Files:**

- Modify `Sources/Shared/PeerSession.swift`.
- Modify `Tests/NearButFarTests.swift`.

**Work:** Add a shared stream framer using a four-byte big-endian length prefix. Accept only non-empty records no larger than `BLEProtocol.maximumRecordSize`; support partial headers, partial bodies, and multiple records in one read. Reject invalid or oversized lengths before allocating or delivering a record. Platform adapters will apply the same framing to outbound session records.

**Acceptance:**

- Split headers and bodies are reassembled correctly; coalesced records are emitted separately and in order.
- Zero-length and oversized records fail closed without reaching `PeerSession`.
- Existing BLE framing behavior is unchanged.
- The `NearButFarTests` scheme passes for the added framing cases.

## Task 2 — Add the Mac listener and state fan-out

**Owner:** Implementer — GPT-6 Luna, Medium reasoning.  
**Depends on:** Task 1.  
**Files:**

- Add `Sources/Mac/MacRemoteControlListener.swift`.
- Modify `Sources/Mac/MacCoordinator.swift`.
- Modify `Sources/Mac/MacMenuBarPanel.swift`.
- Modify `Sources/Mac/NearButFarMacApp.swift` if lifecycle ownership requires it.

**Work:** Add an opt-in setting, off by default. Discover the current candidate Tailscale IPv4 address, bind an `NWListener` to that exact address on port `52743`, and expose listener state and `IP:port` in Mac Settings. Re-evaluate address availability and close the listener and active remote links when disabled, when the address disappears, or when the paired phone is forgotten. Each accepted TCP link gets its own reconnect `PeerSession`; it cannot replace or disrupt the BLE session. Permit only app-screen commands on the remote transport. Send a state snapshot when each authenticated link becomes ready, answer every remote activate/dismiss request even when state is unchanged, and broadcast later state changes to all authenticated links. Preserve local authentication and presence-monitoring behavior.

**Acceptance:**

- Remote Control starts off, and enabling it never binds a wildcard or non-Tailscale address.
- Missing or ambiguous Tailscale address, disabled setting, app exit, or lost Tailscale address leaves remote control unavailable.
- A remote session cannot send presence or settings traffic, cannot alter BLE state, and cannot bypass paired-identity authentication.
- State changes from automatic monitoring, BLE commands, remote commands, and local authentication reach every active authenticated session.
- Mac Settings shows whether the listener is available and the exact endpoint when it is listening.

## Task 3 — Add the iPhone remote client and route selection

**Owner:** Implementer — GPT-6 Luna, Medium reasoning.  
**Depends on:** Task 1.  
**Files:**

- Add `Sources/iOS/PhoneRemoteControlClient.swift`.
- Modify `Sources/iOS/PhoneCentral.swift`.
- Modify `Sources/iOS/PhoneModel.swift`.
- Modify `Sources/iOS/NearButFarPhoneApp.swift`.

**Work:** Persist an editable Mac Tailscale IPv4 address and port in the existing Status Details surface. When the existing status screen is foregrounded and BLE has no authenticated session, connect on demand using an independent `PeerSession`. Route the existing activate/dismiss button over BLE when BLE is authenticated; otherwise use the authenticated remote session. Keep remote control independent of presence state and countdowns. Use only fresh Mac-reported app-screen state for the current session; after reconnect, show unavailable and disable the action until a new snapshot arrives. Never queue or replay commands. Present the existing signal line as the route actually used: retain the BLE RSSI presentation for BLE, and show exactly `Tailscale` for remote control, with no route badge or duplicate action.

**Acceptance:**

- Endpoint survives app relaunch, is editable, and contains no credentials.
- Remote connection attempts occur only while the status screen is foregrounded and BLE is unauthenticated.
- BLE wins whenever its authenticated session is available; remote control becomes the fallback without changing Bluetooth presence monitoring.
- The existing button sends explicit activate or dismiss commands based on Mac-reported state.
- Unavailable, failed authentication, stale state, and a drop after send never appear as confirmed success and never trigger a queued replay.
- The signal line and Status Details show Bluetooth RSSI for BLE and exactly `Tailscale` for remote control.

## Task 4 — Register new files and integrate both targets

**Owner:** Implementer — GPT-6 Luna, Medium reasoning.  
**Depends on:** Tasks 2 and 3.  
**Files:**

- Modify `NearButFar.xcodeproj/project.pbxproj`.

**Work:** Add the new Mac and iOS Swift files to the correct Xcode groups and target source phases. Keep target membership explicit and do not introduce generated comments while editing the project file.

**Acceptance:**

- Mac, phone, and test targets reference the intended files exactly once per target.
- Both app schemes and the test scheme build from the repository's documented commands.
- No unrelated project settings or target membership change.

## Task 5 — Enforce the no-code-comments rule

**Owner:** Implementer — GPT-6 Luna, Medium reasoning.  
**Depends on:** None.  
**Files:**

- Add `scripts/check_added_comments.py`.
- Add a pinned dependency file for its parser dependencies.
- Add `.github/workflows/no-code-comments.yml`.
- Modify `AGENTS.md` only to record the exact verified local invocation.

**Work:** Build a language-aware checker that compares changed content with a recorded base, covers added, modified, renamed, generated, and locally untracked code/config files, and fails closed for unknown changed code types. Support the repository's Swift, Rust, Python, shell, TOML, XML/Plist, YAML, JSON, C/header/modulemap, OpenStep project, Xcode scheme, and `.gitignore` syntaxes. Preserve comment-like strings, URLs, and literals. Use parsers/tokenizers rather than regex or review alone. Include a self-check that creates temporary fixtures and proves comments/docstrings are rejected while strings/URLs are accepted for every supported syntax; remove only those owned fixtures. Add a pull-request CI job that fetches enough history, evaluates the PR head against its base, and does not path-filter away relevant changes.

**Acceptance:**

- The self-check passes for all supported code/config syntaxes and covers additions, renames, new files, and generated files.
- A real added comment or docstring fails; an added comment-like string or URL passes.
- An unsupported changed code/config type reports an explicit failure.
- The exact verified local invocation is recorded in `AGENTS.md`.
- CI job name and current-head result are recorded during implementation closeout.

## Task 6 — Add the app QA guide

**Owner:** Implementer — GPT-6 Luna, Medium reasoning.  
**Depends on:** None.  
**Files:**

- Add `docs/verification/remote-app-screen-control.md`.

**Work:** Document exact Mac and iPhone build/launch steps, candidate identity checks, Tailscale and pairing setup, endpoint entry, and the visible actions and expected results for BLE preference, remote activation/dismissal, reconnect freshness, failed authentication, unavailable endpoint, and independent presence countdown. Specify an evidence location and cleanup limited to test-owned data. Use a physical iPhone with Tailscale for the remote path; record simulator limitations rather than treating a source or unit-test check as app QA.

**Acceptance:**

- A verifier can follow the guide without inferring steps from implementation code.
- The guide checks visible app behavior and relevant side effects, not only build output.
- The guide is executed end-to-end against the integrated candidate before implementation is called complete.

## Integrated review and required checks

After Tasks 1–6 pass their task reviews, run the spec-compliance review, then code-quality review, then final review on the complete integrated change. Resolve findings with bounded implementation tasks and re-review affected files.

Run the exact comment-gate command recorded in `AGENTS.md`, its self-check, `xcodebuild test -project NearButFar.xcodeproj -scheme NearButFarTests -destination 'platform=macOS'`, and builds for `NearButFarMac` and `NearButFarPhone`. Execute the app QA guide with the required independent verifier runs against one immutable candidate. Record candidate, guide version, tool/provider availability, evidence, and results. Do not mark implementation complete if a required check or device path is unavailable.

## Workflow constraints and known enforcement gap

The repository has no established deployment environment or release procedure, so this plan ends at a reviewed pull request and does not authorize merging or deployment. Current repository inspection found no branch protection or ruleset requiring CI on `main`. The comment-gate job can be added and verified, but readiness or merge must remain blocked until the repository enforces it as a required check; record that enforcement gap and any required administrator action in the PR status.
