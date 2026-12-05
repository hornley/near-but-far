# Slim menu bar popover Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the macOS menu bar popover 300 pt wide while keeping its existing content and controls usable. Omit the “Waiting for iPhone signal” placeholder when RSSI is unavailable, and retain the actual signal reading when RSSI is available.

**Architecture:** `MacMenuBarPanel` owns the fixed width shared by the Home, Settings, and Pair iPhone pages. Set that single frame to 300 pt; retain the existing 16 pt padding and rely on SwiftUI text wrapping for longer descriptions. Preserve pointer-away persistence and outside-click dismissal; the existing transient popover behavior and mouse-down monitor provide the dismissal behavior.

**Tech Stack:** SwiftUI, AppKit, Xcode.

---

## File map

- `Sources/Mac/MacMenuBarPanel.swift` — root panel layout and shared frame width for each page.
- `docs/superpowers/specs/2026-12-06-slim-menu-popover-design.md` — approved design and acceptance criteria.

## Task 1: Reduce the shared popover width

**Files:**
- Modify: `Sources/Mac/MacMenuBarPanel.swift`

- [ ] **Step 1: Change the root panel frame**

In `body`, keep `.padding(16)` and change the following modifier:

Set the root frame to:

```swift
.frame(width: 300)
```

This adjusts Home, Settings, and Pair iPhone together because all pages are inside the same root `VStack`. Keep `.padding(16)` and all content unchanged. Moving the pointer away without clicking leaves the popover visible; clicking outside dismisses it.

- [ ] **Step 2: Commit the implementation and updated notes**

```bash
git add Sources/Mac/MacMenuBarPanel.swift docs/superpowers/specs/2026-12-06-slim-menu-popover-design.md docs/superpowers/plans/2026-12-06-slim-menu-popover.md
git commit -m "ui: slim menu bar popover to 300pt"
```

Expected: the commit contains the 300 pt frame change and the corresponding spec and plan updates.

Acceptance: the waiting-for-signal placeholder is omitted when RSSI is unavailable, and the actual signal reading remains visible when RSSI is available.

## Task 2: Build and relaunch the updated Mac app

**Files:**
- No source changes.

- [ ] **Step 1: Build the Mac scheme**

Run from the repository root:

```bash
xcodebuild -quiet -project NearButFar.xcodeproj -scheme NearButFarMac -destination 'platform=macOS' -derivedDataPath /tmp/NearButFar-issue24-derived build
```

Expected: exit status 0 and the app at `/tmp/NearButFar-issue24-derived/Build/Products/Debug/Near But Far.app`.

- [ ] **Step 2: Relaunch one instance of the built app**

Check whether a process from this build path is running. Close that instance before starting the rebuilt app, then run:

```bash
open -n '/tmp/NearButFar-issue24-derived/Build/Products/Debug/Near But Far.app'
```

Confirm one process from that path remains running. The computer-use tool timed out when attaching to this menu-bar-only app, so report process-level launch confirmation separately from visual verification.
