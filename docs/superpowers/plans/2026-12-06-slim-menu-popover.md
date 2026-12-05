# Slim menu bar popover Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the macOS menu bar popover 340 pt wide while keeping its existing content and controls usable.

**Architecture:** `MacMenuBarPanel` owns the fixed width shared by the Home, Settings, and Pair iPhone pages. Change that single frame from 380 pt to 340 pt; retain the existing 16 pt padding and rely on SwiftUI text wrapping for longer descriptions.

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

```swift
.frame(width: 380)
```

to:

```swift
.frame(width: 340)
```

This adjusts Home, Settings, and Pair iPhone together because all pages are inside the same root `VStack`.

- [ ] **Step 2: Commit the implementation**

```bash
git add Sources/Mac/MacMenuBarPanel.swift
git commit -m "ui: slim menu bar popover"
```

Expected: the commit contains only the 380 pt to 340 pt frame change.

## Task 2: Build and relaunch the updated Mac app

**Files:**
- No source changes.

- [ ] **Step 1: Build the Mac scheme**

Run from the repository root:

```bash
xcodebuild -project NearButFar.xcodeproj -scheme NearButFarMac -destination 'platform=macOS' -derivedDataPath /tmp/NearButFar-issue24-derived build
```

Expected: `** BUILD SUCCEEDED **` and the app at `/tmp/NearButFar-issue24-derived/Build/Products/Debug/Near But Far.app`.

- [ ] **Step 2: Relaunch one instance of the built app**

Check whether a process from this build path is running. Close that instance before starting a new one, then run:

```bash
open -n '/tmp/NearButFar-issue24-derived/Build/Products/Debug/Near But Far.app'
```

Confirm one process from that path remains running. The current computer-use tool timed out when attaching to this menu-bar-only app, so report process-level launch confirmation separately from visual verification.
