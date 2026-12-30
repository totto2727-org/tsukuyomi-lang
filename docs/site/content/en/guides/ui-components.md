---
title: "Headless Components & Rich Controls"
description: "Compose accessible controls with std/ui_base and specialize apps using std/ui_canvas, std/ui_plot, std/ui_editor, and std/ui_term."
section: "Guides"
sectionOrder: 3
group: "UI & Multi-Target Apps"
groupOrder: 3
order: 2
slug: "guides/ui-components"
---

# Headless Components & Rich Controls

Above the core `std/ui` primitives, Tsukuyomi provides accessible headless state machines and domain-specific controls that stay independent of any single DOM or native toolkit.

## Component Packages

| Package | What It Provides |
| --- | --- |
| `std/ui_base` | Accessible headless widget state and behaviors (dialogs, menus, tabs, selections) |
| `std/ui_base_core` | Pure state transition kernels shared by `ui_base` |
| `std/ui_markup` | Declarative markup builders over `UiNode` |
| `std/ui_canvas` | Retained/immediate 2D drawing commands and offscreen rendering |
| `std/ui_plot` | Charts, axes, scales, and scientific plots |
| `std/ui_editor` | Code/text editing primitives, cursors, selection, and syntax hooks (`std/highlight`) |
| `std/ui_term` | Terminal widget buffers and ANSI layout cells |

## Accessibility Primitives Built In

`std/ui` ships headless helpers for keyboard navigation, focus management, overlay positioning, and selection state.

## Testing Components Headlessly

Use `std/ui_test` to drive clicks, keystrokes, and state updates without launching a browser or native window.

## Next Steps

- [Packaging, Hot Reload & Signing](app-packaging.md) — iterate fast with `std/hot_reload` and ship signed binaries.
- [Standard Library Directory](../reference/stdlib.md) — browse all UI packages in one table.
