---
title: "wasm-jspi & Effect-TS Interop"
description: "Generate typed ES modules (.mjs) and TypeScript declarations (.d.ts) backed by effect@4.1.5, keeping sync calls fast and zero-overhead."
section: "Guides"
sectionOrder: 3
group: "WebAssembly & Edge"
groupOrder: 2
order: 2
slug: "guides/wasm-jspi"
---

# `wasm-jspi` & Effect-TS Interop

The `wasm-jspi` target bridges Tsukuyomi cleanly into modern JavaScript and TypeScript stacks using WebAssembly JSPI and `effect@4.1.5`.

## Building JS/TS Bindings

```sh
tky build --target wasm-jspi --emit-js --release .
# Or bundle Effect via Rolldown for browsers:
tky build --target web --emit-js --release .
```

The compiler generates:

- `<name>.wasm` — optimized WebAssembly module
- `<name>.mjs` — ES module loader (`loadModule`, `loadModuleSync`, `fn`, `effects`, `liveAllocations`)
- `<name>.d.ts` — TypeScript definitions mirroring `deriving (Schema)` records, errors, and capabilities

## Sync vs Effect Boundary

- **Pure / synchronous functions** (`fn.*`) return plain JS values, `Option`, or `Result` with zero Promise/Effect wrapper overhead.
- **Effectful or async functions** (`effects.*`) return typed `Effect<A, E, R>` values from `effect@4.1.5`.

## Verifying Zero Leaks Across the JS Boundary

```js
import { Effect, loadModule } from "./_build/wasm/app.mjs";

const mod = await Effect.runPromise(loadModule());
const score = mod.fn.searchScore("tky", "tky", "", "", "");
console.log("score:", score, "liveAllocations:", mod.liveAllocations());
```

Always call `.release()` on opaque handles returned to JS (`Slab`, opaque records) and assert `mod.liveAllocations() === 0n` in tests.

## See It in Action

- `examples/wasm_jspi_demo` — multi-package JSPI app with TypeScript verification (`verify_types.mts`).
- `docs/site/search/` — this documentation site's own `< 100 KiB` gzipped Wasm search island.

## Next Steps

- [`wasm-cm` (WASI 0.2, WIT & `wac`)](wasm-cm.md) — target standardized WASI components instead of JS hosts.
- [Cloudflare Workers](cloudflare-workers.md) — deploy Wasm apps to the edge.
