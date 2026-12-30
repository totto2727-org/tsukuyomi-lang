---
title: "Cloudflare Workers"
description: "Build, run locally on miniflare/workerd, and deploy Cloudflare Workers via tky platform cf and Build Output Specification v1."
section: "Guides"
sectionOrder: 3
group: "WebAssembly & Edge"
groupOrder: 2
order: 5
slug: "guides/cloudflare-workers"
---

# Cloudflare Workers

Tsukuyomi targets Cloudflare Workers natively through **`tky platform cf`**, emitting **Build Output Specification v1** (`.cloudflare/output/v1/`), running locally on `miniflare` / `workerd`, and deploying with the pinned **`cf` CLI** — with zero `wrangler` or `vp` dependencies.

## Install the Edge Bundle

```sh
nix profile install github:totto2727-org/tsukuyomi-lang#tky-cf
```

`#tky-cf` bundles `tky`, `cf` 1.4.0, `miniflare`, `workerd`, and `nodejs`.

## Commands

| Command | Action |
| --- | --- |
| `tky platform cf build` | Compile Worker + assets into `.cloudflare/output/v1/` |
| `tky platform cf dev` | Run locally on `miniflare` / `workerd` |
| `tky platform cf resources` | Inspect declared KV/R2/D1/DO bindings from `std/cloudflare` |

## Deploying with `cf deploy --prebuilt`

Validate the generated Build Output v1 tree locally first:

```sh
cf deploy --prebuilt --dry-run
```

Then publish after authenticating with `cf auth login`:

```sh
cf deploy --prebuilt
```

## Real-World Dogfooding

This documentation site (`docs/site/`) ships as an Assets-only Build Output v1 Worker named `tsukuyomi-docs` served at `https://tsukuyomi.totto2727.dev` with `notFoundHandling: "404-page"`.

## Next Steps

- [UI Architecture (`std/ui`)](ui-architecture.md) — render 1-pass SSR HTML with `std/ui_web` or hydrate islands.
- [Packaging, Hot Reload & Signing](app-packaging.md) — ship desktop, mobile, TUI, and OTA apps.
