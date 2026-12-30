---
title: "UI Architecture (std/ui)"
description: "Build zero-VDOM reactive interfaces across Web, Desktop, Mobile, TUI, SVG, and Canvas using Signals, Scope, and comptime @ui.view."
section: "Guides"
sectionOrder: 3
group: "UI & Multi-Target Apps"
groupOrder: 3
order: 1
slug: "guides/ui-architecture"
---

# UI Architecture (`std/ui`)

Tsukuyomi ships a unified, **zero-VDOM** UI architecture built on fine-grained reactive Signals (`Signal`, `Computed`, `ReactiveScope`) and compile-time static view extraction (`comptime @ui.view`).

## Fine-Grained Reactivity Without Leaks

Every reactive node belongs to an integer-keyed `ReactiveScope`. Calling `@ui.disposeScope` breaks all subscriber links cleanly so Perceus RC frees every closure with zero leaks:

```tky,ignore
pub fn counterView : @ui.ReactiveScope -> @ui.ReadSignal Int -> @ui.TemplatePlan
pub fn counterView scope countSig =
  @ui.view (\count ->
    @ui.column [
      @ui.text "Tsukuyomi Counter",
      @ui.text (@int.toString count)
    ]) scope countSig
```

Non-static view structures inside `@ui.view` fail compilation directly rather than falling back to a slow runtime tree diff.

## Target Renderers

The exact same view model targets multiple rendering backends:

| Package | Target |
| --- | --- |
| `std/ui_web` | 1-pass SSR HTML (`renderDocument`), strict-CSP theme tokens, `< 100 KiB` Wasm islands (`boot.mjs`) |
| `std/ui_desktop` | Native desktop shells (for example AppKit Swift bridge in `examples/pokedex_app`) |
| `std/ui_mobile` | iOS / Android native hosts |
| `std/ui_tui` / `std/ui_term` | Terminal interfaces |
| `std/ui_canvas` / `std/ui/svg` | 2D Canvas wire ops (`CanvasOp`), `LayerOffscreen`, and sanitized SVG |
| `std/ui_media` | Audio/video/media bindings |
| `std/ui_test` | Headless deterministic UI testing |

## Built-In Layout and Content Primitives

`std/ui` includes Flex/Grid layout tokens (`@ui.defaultTokens`, `@ui.darkTokens`), safe Markdown parsing (`@ui.markdownHtml`, `@ui.parseMarkdownWithToc`), and sanitized HTML rendering (`@ui.htmlDoc`).

## Next Steps

- [Headless Components (`std/ui_base`, `ui_plot`, `ui_editor`, `ui_term`)](ui-components.md) — reuse accessible widgets and rich controls.
- [Packaging, Hot Reload & Signing](app-packaging.md) — run dev loops with `std/hot_reload` and ship signed builds.
