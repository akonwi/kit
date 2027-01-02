# 0105: Choose glass by surface, not by window

## Status

Accepted. Governs custom materials across clients, including the frame and
controls in [ADR 0064](0064-draw-the-macos-window-frame-on-liquid-glass.md)
and [ADR 0103](0103-draw-the-apple-apps-with-mica-components.md).

## Decision

Keep documents and saved content opaque. Choose a custom control’s backing
by what passes behind it. On Mac, a panel floating over content uses glass.
A docked control uses the same panel’s solid fallback. Switch to glass only
if the layout lets content scroll underneath.

**Window glass** controls both the Mac frame and floating panels.
**Tint with theme** affects only the frame. Turning it off must not remove
the colour behind editable text. Leave system controls to the OS.

See the [glass standard](../../.agents/skills/design/SKILL.md#glass-surfaces)
for client rules, recipes and accessibility overrides.

## Rationale

A selected-text editor covers the document. A line editor moves the lines
apart, leaving only the tile colour behind it. Glass in that gap adds no
context. The same distinction separates the Mac composer’s opaque band
from an iPhone composer over a scrolling transcript.
