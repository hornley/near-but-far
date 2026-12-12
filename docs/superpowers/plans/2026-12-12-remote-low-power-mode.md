# Remote Mac Low Power Mode Implementation Plan

**Status:** Planning; specification approved by the user on 2026-12-12. No implementation authorized by this plan alone.

**Specification:** [Remote Mac Low Power Mode](../specs/2026-12-12-remote-low-power-mode-design.md)

**Goal:** Let the paired iPhone set and confirm the Mac's Low Power Mode for both battery and adapter, after one-time administrator-approved Mac setup.

**Architecture:** Extend PR #28's authenticated sessions with explicit set requests and authoritative snapshots. The Mac app owns availability and synchronization; a narrowly scoped privileged helper verifies its local caller and applies only the requested power setting. The phone displays confirmed state and never replays an uncertain request.

**Tech stack:** Swift, SwiftUI, macOS Service Management and authenticated local IPC subject to the feasibility gate, existing Noise sessions, Xcode, macOS 14+, iOS 17+.

## Preconditions and coordination

- PR [#28](https://github.com/hornley/near-but-far/pull/28) is open at `06d87f23cdbf1fd8543e480faa78f9675249039a`; reconcile against its final head and base the implementation on its merged result or an explicitly approved stack. Revalidate all affected assumptions if its head changes. This plan's spec commit is based on main before PR #28, so preserve it when integrating the dependency.
- Find or create the linked enhancement issue under project rules before implementation; keep GitHub mutations with the coordinator. Do not treat PR #28's issue as this feature's issue.
- Coding workers: GPT-6 Luna, medium reasoning. Review workers: GPT-6.1 Sol, low reasoning. Planning worker role: GPT-6 Luna, x-high reasoning. Follow workflow capability discovery and stop if required assignments cannot be honored.
- Use isolated worktrees for workers where available. Each task owns its listed files; shared project-file, protocol, test, and external-state edits are sequential. Coordinator integrates changes and owns GitHub and physical-machine state. Tasks below are one coordinated change, not independent releases.
- The root guidance's automatic comment gate is required. PR #28 adds its implementation and CI configuration; after integrating the dependency, verify its documented invocation and update `AGENTS.md` only with the actual verified command. Do not claim a check exists on the current base.

## Dependency order

1. Dependency and helper feasibility (Task 1).
2. Protocol contract (Task 2) and helper implementation (Task 3) may begin together after Task 1, with exclusive files. Task 3 owns the Xcode project file.
3. Mac integration (Task 4) and phone integration (Task 5) follow Tasks 2 and 3; they may run together with exclusive files. Shared test-target registration is coordinator-owned and sequenced.
4. Integration, focused tests, and verification guide (Task 6), then independent reviews and app QA (Task 7). Queue ready tasks beyond runtime capacity; do not overlap writes to a shared branch, file, device, or settings.

## Task 1: Confirm dependency and privileged-helper feasibility

**Owner:** Planning worker; coordinator integrates findings. **Dependencies:** approved spec and available PR #28 candidate. **Resources:** read-only project, Apple platform documentation, signed development build and a test Mac as available; record findings in the plan or a linked design note. No product files changed.

- [ ] Inspect the final PR #28 protocol, listener allowlist, snapshot lifecycle, project settings, signing configuration, comment gate, and test commands. Record the exact commit used. If stacked, obtain the base choice before changing branches or publishing.
- [ ] Establish a supported macOS 14+ helper registration and removal flow, approval status reporting, signing/distribution requirements, and a concrete IPC client-authentication method that checks the actual connecting process against the expected signed Mac app. Validate with platform documentation and a signed proof on the intended development setup. Establish how disabled state is enforced even if the helper remains installed.
- [ ] Confirm supported reads and writes for battery and adapter, behavior on unsupported hardware, independent readback after partial failure, and a bounded method for observing external changes. Record exact commands/APIs and evidence without logging secrets.
- [ ] **Acceptance:** an implementable, testable helper and signing design meets the spec's security boundary. If it cannot, stop and return to specification; do not fall back to arbitrary commands, unauthenticated IPC, or claim one-time approval works. Resolve necessary signing or distribution decisions before implementation.

## Task 2: Define and test the authenticated protocol

**Owner:** Coding worker. **Dependencies:** Task 1 protocol reconciliation. **Files:** `Sources/Shared/PeerSession.swift` and a dedicated new protocol test file under `Tests/`; project registration is coordinator-owned after Task 3. Do not edit existing shared test file concurrently.

- [ ] Define typed explicit on/off requests and a snapshot with independently represented battery and adapter values, availability and a request outcome sufficient to distinguish failure from a confirmed change. Use bounded representations and existing record conventions.
- [ ] Add encoding, decoding, sender-role and session-state validation. Add behavioral tests for round trips, invalid values, malformed payloads, wrong sender and pre-authentication rejection. Preserve existing messages and test the final PR #28 compatibility assumptions.
- [ ] **Acceptance:** focused tests prove only authenticated, correctly directed typed messages are accepted; no arbitrary settings or commands are expressible. Record the exact test invocation and result.

## Task 3: Build the restricted Mac helper

**Owner:** Coding worker. **Dependencies:** Task 1 feasibility pass. **Files:** new helper sources and configuration under `Sources/Mac/` or a dedicated helper directory, `NearButFar.xcodeproj/project.pbxproj`, and dedicated helper tests under `Tests/`. Exact helper bundle paths and IPC declarations must follow the verified Task 1 design.

- [ ] Implement registration, approval and removal according to Task 1. Authenticate each connecting client using the verified signed-process identity; reject other clients. The interface accepts only a boolean Low Power Mode request and exposes no shell or arbitrary command parameters.
- [ ] Apply the requested value to battery and adapter; read both independently after every attempt, including failures. Model unavailable and partial results explicitly. Enforce disablement at the privileged boundary and make revocation effective for active clients.
- [ ] Test unauthorized client rejection, invalid requests, disabled state, both settings, partial failure and unsupported/read errors using injectable system operations; prove signing and registration on a physical Mac separately. Preserve credentials and original settings during manual verification.
- [ ] **Acceptance:** signed helper works only for the authorized app and narrow operation; disabling prevents new writes, and readback reflects actual outcomes. Any unmet signing or security requirement blocks integration.

## Task 4: Integrate Mac state and settings

**Owner:** Coding worker. **Dependencies:** Tasks 2 and 3. **Files:** `Sources/Mac/MacCoordinator.swift`, `Sources/Mac/MacMenuBarPanel.swift`, `Sources/Mac/MacRemoteControlListener.swift`, and new Mac-only state/controller files; dedicated tests under `Tests/`. Do not edit the helper or shared protocol files.

- [ ] Add explicit setup, approval status, enable/disable and helper availability to Mac settings. Make the disabled state reject commands, including in-flight and active-session cases according to Task 3's verified boundary.
- [ ] Allow only the new typed requests on authenticated remote links. On session readiness send fresh state; after requests and local changes publish authoritative snapshots to eligible links. Re-read on errors and use a bounded observation or refresh mechanism from Task 1.
- [ ] Test fresh snapshots, all availability states, partial failures, disablement, external changes and simultaneous sessions. Confirm existing app-screen and BLE presence behavior remains independent.
- [ ] **Acceptance:** Mac reports actual state and never sends success solely because a request was received; unauthenticated and disabled requests cause no writes.

## Task 5: Integrate phone control

**Owner:** Coding worker. **Dependencies:** Tasks 2 and 3; coordinate the snapshot contract with Task 4. **Files:** `Sources/iOS/PhoneModel.swift`, `Sources/iOS/PhoneCentral.swift`, `Sources/iOS/PhoneRemoteControlClient.swift`, `Sources/iOS/NearButFarPhoneApp.swift`, and dedicated phone tests under `Tests/`. Do not edit shared protocol or Mac files.

- [ ] Present On, Off, Mixed, setup required, unavailable and failure states from the authenticated Mac snapshot. Mixed permits an explicit choice of either target. Use BLE priority and Tailscale fallback as established by PR #28.
- [ ] Send explicit desired values only after a fresh snapshot. Disable repeat requests while pending, expire pending requests on timeout, clear session freshness on disconnect and never replay. Require a fresh snapshot after reconnect and do not optimistically present success.
- [ ] Test both routes, mixed state, failed and partial changes, timeout, drop after send, reconnect freshness, no replay, and stale session callbacks.
- [ ] **Acceptance:** the displayed result is Mac-confirmed and the control cannot send on a stale or unauthenticated session.

## Task 6: Integrate and verify the candidate

**Owner:** Coordinator, with bounded coding worker for fixes. **Dependencies:** Tasks 2–5. **Files:** shared test registration, `NearButFar.xcodeproj/project.pbxproj` after Task 3, `Tests/NearButFarTests.swift` only if needed, and a new `docs/verification/remote-low-power-mode.md`.

- [ ] Integrate worker commits sequentially. Run the verified comment gate, `git diff --check`, `xcodebuild build -project NearButFar.xcodeproj -scheme NearButFarMac -destination 'platform=macOS'`, and `xcodebuild test -project NearButFar.xcodeproj -scheme NearButFarTests -destination 'platform=macOS'`. Build the phone scheme against an available iOS simulator destination; record its exact destination and result. Run `Rust/NearButFarSession/build-xcframework.sh` first if the required framework is absent.
- [ ] Write a repeatable physical verification guide covering setup and removal, both settings, mixed state, local changes, partial failure, unavailable helper, wrong peer, unauthorized local client, BLE priority, Tailscale with Bluetooth unavailable, and drop-after-send/reconnect. Capture initial settings and restore them after the test; record candidate commit, devices and observations without secrets.
- [ ] **Acceptance:** builds, relevant tests, comment gate and guide checks pass on the integrated candidate; unavailable checks are reported as blocked, not passed. Fix failures in owned bounded tasks and rerun affected checks.

## Task 7: Independent review and actual-app QA

**Owner:** Independent review and QA workers under canonical workflow assignments; coordinator manages shared devices and findings. **Dependencies:** Task 6 candidate. **Resources:** read-only candidate and independently scheduled physical Mac/iPhone sessions; no concurrent changes to device state.

- [ ] Obtain independent spec-compliance, security/code-quality and final integrated reviews. Resolve findings and rerun affected reviews and checks on the resulting head.
- [ ] Run `workflow-app-qa` against the actual signed candidate and named physical Mac and iPhone. Use the required independent verifiers and provider selection; verify the guide's real user paths and record artifact, device, result and any unavailable coverage. Use device tooling where applicable and coordinate one writer to shared device state.
- [ ] **Acceptance:** all required reviews, applicable current-head checks and independent QA pass on the same candidate. A missing second test device, signing requirement, approval, or unavailable verifier is a blocker for its affected gate, not a pass. Stop at implementation readiness; do not open a PR, merge, or deploy as part of this planning stage.
