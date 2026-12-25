// Run against the generated modules on a same-origin HTTP server.
const [app, guide, mirror] = document.querySelectorAll("[data-tky-island]");
const result = document.querySelector("output");
const message = mirror.firstElementChild;
const input = guide.firstElementChild;
const ready = root => new Promise(resolve => {
  root.addEventListener("tky:ready", e => resolve(e.detail), { once: true });
});
let started = false;
guide.addEventListener("tky:ready", () => { started = true; });
const clients = [app, guide, mirror].map(ready);
document.addEventListener("tky:error", event => { result.textContent = String(event.detail); });
function check(value, reason) {
  if (!value) throw new Error(reason);
}

async function test() {
  const [a, c] = await Promise.all([clients[0], clients[2]]);
  check(a.module.memory !== c.module.memory, "Split chunks must use different memories");
  check(app.firstElementChild.value === "initial" && message.textContent === "initial", "Missing page context");
  check(!started, "Unexpected eager start");
  input.value = "日本語";
  input.dispatchEvent(new Event("input", { bubbles: true }));
  const b = await clients[1];
  await c.idle();
  check(a.state === b.state && a.module.memory === b.module.memory, "Shared runtime was duplicated");
  check(guide.firstElementChild === input && mirror.firstElementChild === message, "SSR node replaced");
  check(input.value === "日本語" && app.firstElementChild.value === "日本語", "First event was lost");
  check(message.textContent === "日本語", "Split message delivery failed");
  document.dispatchEvent(new CustomEvent("tky:message", { detail: { json: '{"query":42}' } }));
  await Promise.all([a.idle(), c.idle()]);
  check(message.textContent === "日本語", "Invalid message passed schema validation");
  await b.dispose();
  await a.dispatch("query", "input", "next");
  await c.idle();
  check(message.textContent === "next" && input.value === "日本語", "Unsubscribe failed");
  await a.dispose();
  await c.dispose();
  check(a.module.liveAllocations() === 0n && c.module.liveAllocations() === 0n, "Live Wasm allocations");
  result.textContent = "PASS";
}
test().catch(error => { result.textContent = String(error); throw error; });
