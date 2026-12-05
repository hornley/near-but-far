# Slim menu bar popover design

## Goal

Make the macOS menu bar popover less wide while preserving its current content and controls.

## Design

- Set `MacMenuBarPanel` to a fixed width of 300 pt.
- Keep the existing 16 pt outer padding and all current control spacing.
- Allow longer settings descriptions to wrap within the narrower panel.
- Keep the popover visible when the pointer moves away without clicking.
- Keep outside-click dismissal, navigation, and panel content unchanged.

## Acceptance criteria

- The popover content view is 300 pt wide.
- Home, Settings, and Pair iPhone pages remain usable at the narrower width.
- Moving the pointer away without clicking leaves the popover visible.
- Clicking outside dismisses the popover.
- Existing navigation and remaining copy remain unchanged.
- The “Waiting for iPhone signal” placeholder is omitted when RSSI is unavailable, and the actual signal reading remains visible when RSSI is available.
