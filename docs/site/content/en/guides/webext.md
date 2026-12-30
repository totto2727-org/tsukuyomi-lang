---
title: "Chrome Extensions (webext)"
description: "Build Manifest V3 Chrome extensions using tky new --webext, std/webext, and --target webext (chrome-ext)."
section: "Guides"
sectionOrder: 3
group: "WebAssembly & Edge"
groupOrder: 2
order: 4
slug: "guides/webext"
---

# Chrome Extensions (`webext`)

`std/webext` is implemented and ready for building typed Chrome Manifest V3 extensions compiled to WebAssembly (`wasm-jspi`) with zero hand-written message-passing boilerplate.

## Scaffold a New Extension

```sh
tky new --webext my_extension
cd my_extension
```

## Building with `tky app build`

Set `TKY_STD_DIR` to the absolute path of the compiler's `toolchain/std` directory, then run:

```sh
tky app build --target webext
```

You can also use the alias `chrome-ext` wherever `--target webext` is accepted (including `tky check`).

## Loading in Chrome

1. Open `chrome://extensions`.
2. Enable **Developer mode**.
3. Click **Load unpacked** and select the generated output directory containing `manifest.json`.

## Reference Example

Inspect `examples/webext_demo/` for a complete MV3 layout covering background service worker, content script, and static assets.

## Next Steps

- [Cloudflare Workers](cloudflare-workers.md) — deploy edge APIs and static sites with `tky platform cf`.
- [UI Architecture (`std/ui`)](ui-architecture.md) — build popup and options views with fine-grained Signals.
