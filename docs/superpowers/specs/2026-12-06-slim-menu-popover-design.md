# Slim menu bar popover design

## Goal

Make the macOS menu bar popover less wide while preserving its current content and controls.

## Design

- Change `MacMenuBarPanel` from a fixed width of 380 pt to 340 pt.
- Keep the existing 16 pt outer padding and all current control spacing.
- Allow longer settings descriptions to wrap within the narrower panel.
- Do not change popover dismissal, navigation, or panel content.

## Acceptance criteria

- The popover content view is 340 pt wide.
- Home, Settings, and Pair iPhone pages remain usable at the narrower width.
- Existing popover interactions and copy remain unchanged.
