# Web islands

Import `std/ui_web` and compile the main package with `tky build --target web --emit-js`. The web profile uses Rolldown to bundle Effect 4.1.5 and requires a JSPI-capable browser.
Serve its generated module and Wasm file together. Copy [boot.mjs](boot.mjs) to your static assets.
Use a same-origin module URL. Serve the script with a CSP that permits `'self'` and `'wasm-unsafe-eval'` in `script-src`.

## Start a page

For SSG and SSR, call `renderIsland name moduleUrl trigger plan` to wrap the output of `renderTemplateToHtml`.
Use `Immediate`, `Visible`, or `Interaction`. Insert `islandBoot scriptUrl contextJson` once per document.
The boot module reads the escaped JSON from the script element and passes it to each module.
Use `islandAttributes` on existing wrappers. A single empty wrapper with `data-tky-mode="mount"` can host a whole SPA.

```html
<div data-tky-island="search" data-tky-module="/search.mjs" data-tky-when="interaction">
	<input data-tky-slot="query" data-tky-node="1">
</div>
<script type="module" src="/boot.mjs" data-tky-context='{"query":"example"}'></script>
```

To start a root directly, call `await hydrate(root, context)` or `await mount(root, context)`.
The returned client exposes `module`. Await `dispatch(slot, type, value)`, `refresh()` and `dispose()` to observe the completed change. Use `await client.idle()` to wait for messages already queued from other modules.
The boot module sends this client in the root's `tky:ready` event. It reports failures through `tky:error`.
Await disposal of a client before you remove its root. Disposal releases the shared state after the last client exits.

## Main package hooks

All hooks are optional. See the [search package](../../../docs/site/search/main.tky) for a working example.

| Export | Contract |
| --- | --- |
| `islandInit(json)` | Provide the Layer once. Return the root state with its reactive scope and signals. The wrapper retains this object in Wasm. |
| `islandMount(state, name)` | Return the initial `DomOpBatch` for an empty root. |
| `islandHydrate(state, name)` | Optionally return the initial creation batch to associate handles with SSR elements in tree order. The tag sequence must match. |
| `islandRender(state, name)` | Return incremental patches after initialization and each event. Use `data-tky-node` to declare handles directly in HTML. |
| `islandEvent(state, name, slot, type, value)` | Process the nearest `data-tky-slot` event. Return a batch, an empty string, or a schema-encoded message. |
| `islandReceive(state, json)` | Validate a message with the derived schema before you update the local store. |
| `islandDispose(state)` | Dispose the reactive scope and other resources. |

Use one module URL per application by default. All its roots share one Wasm instance and one state object per document.
For an independent chunk, compile a second main package and set its module URL on the heavy island.
Each chunk starts from the page snapshot. Active chunks exchange JSON through `tky:message` events.
The bus has no history. Use the initial context for data that must also reach late subscribers.

The Nix wrapper sets `TKY_ROLLDOWN` to the standalone CLI and `TKY_EFFECT_ENTRY` to Effect's `dist/index.js`. The config under `$TKY_REPO_ROOT/scripts` resolves Effect subpaths from the same distribution. Web packages need no local `package.json` or `node_modules`.
