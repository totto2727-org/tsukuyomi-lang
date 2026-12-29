// Serve this file as a same-origin module. Only opted-in roots import application code.
const context = JSON.parse(document.querySelector("script[data-tky-context]")?.dataset.tkyContext ?? "{}");

function schedule(root) {
  const listeners = new AbortController();
  const queue = [];
  let observer, pending;
  function start() {
    observer?.disconnect();
    pending ??= (async () => {
      const url = new URL(root.dataset.tkyModule, document.baseURI);
      if (
        location.origin === "null" ||
        (url.protocol !== "http:" && url.protocol !== "https:") ||
        url.origin !== location.origin
      ) {
        throw new Error("Cross-origin island module");
      }
      const module = await import(url.href);
      const client = await (root.dataset.tkyMode === "mount" ? module.mount : module.hydrate)(root, context);
      listeners.abort();
      for (const args of queue) await client.dispatch(...args);
      root.dispatchEvent(new CustomEvent("tky:ready", { detail: client }));
    })().catch(error => {
      listeners.abort();
      root.dispatchEvent(new CustomEvent("tky:error", { detail: error, bubbles: true }));
      console.error(error);
    });
  }
  const timing = root.dataset.tkyWhen;
  for (const type of ["focusin", "focusout", "click", "keydown", "input", "change", "submit"]) {
    root.addEventListener(type, event => {
      if (event.target.closest("[data-tky-island]") !== root) return;
      const target = event.target.closest("[data-tky-slot]");
      if (target && root.contains(target)) {
        const value = event.key ?? (target.type === "checkbox" ? String(target.checked) : target.value ?? "");
        queue.push([target.dataset.tkySlot, type, value]);
      }
      start();
    }, { signal: listeners.signal });
  }
  if (timing === "visible" && "IntersectionObserver" in window) {
    observer = new IntersectionObserver(entries => {
      if (entries.some(entry => entry.isIntersecting)) start();
    });
    observer.observe(root);
  } else if (timing !== "interaction") start();
}

document.querySelectorAll("[data-tky-island][data-tky-module]").forEach(schedule);
