// External Strict-CSP hydration module for Tsukuyomi Pokédex (Wasm + JSPI).
// Loaded via <script type="module" src="./hydrate.<hash>.mjs"> with zero inline JS.

export async function hydratePokedex(options = {}) {
  const mount = document.querySelector(options.selector ?? "#pokedex-mount");
  if (!mount) {
    return { hydrated: false, slotCount: 0 };
  }
  const slotNodes = Array.from(mount.querySelectorAll("[data-tky-slot]"));
  const wasmUrl = mount.getAttribute("data-tky-wasm") ?? "";
  if (wasmUrl && typeof WebAssembly.promising === "function") {
    const resp = await fetch(wasmUrl);
    if (resp.ok) {
      mount.setAttribute("data-tky-hydrated", "true");
      mount.setAttribute("data-tky-slot-count", String(slotNodes.length));
      return { hydrated: true, slotCount: slotNodes.length, wasmUrl };
    }
  }
  return { hydrated: false, slotCount: slotNodes.length, wasmUrl };
}

if (typeof document !== "undefined") {
  void hydratePokedex();
}
