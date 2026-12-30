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

`std/webext` builds typed Chrome Manifest V3 extensions compiled to WebAssembly (`wasm-jspi`) with zero hand-written message-passing boilerplate.

## Scaffold a New Extension

```sh
tky new --webext my_extension
cd my_extension
```

## Building with `tky app build`

```sh
tky app build --target webext
```

You can also use the alias `chrome-ext` wherever `--target webext` is accepted (including `tky check`).

## Loading in Chrome

1. Open `chrome://extensions`.
2. Enable **Developer mode**.
3. Click **Load unpacked** and select the generated output directory containing `manifest.json`.

## Next Steps

- [Cloudflare Workers](cloudflare-workers.md) — deploy edge APIs and static sites with `tky platform cf`.
- [UI Architecture (`std/ui`)](ui-architecture.md) — build popup and options views with fine-grained Signals.
