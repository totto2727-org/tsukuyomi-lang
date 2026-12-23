import { gzipSync } from "node:zlib";
import assert from "node:assert/strict";
import { loadModule, loadModuleSync, hydrate, mount } from "../_site/islands/search.mjs";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const wasm = new URL("../_site/islands/search.wasm", import.meta.url);
const bytes = readFileSync(wasm);
const gzip = gzipSync(bytes, { level: 9 }).length;
console.log(`Search island: ${bytes.length} bytes, ${gzip} bytes gzip`);
assert.ok(gzip < 100 * 1024, "Search island exceeds 100 KiB gzip");
assert.equal(typeof hydrate, "function");
assert.equal(typeof mount, "function");
for (const mod of [await loadModule(), await loadModule(fileURLToPath(wasm)), loadModuleSync(bytes)]) {
  const { fn } = mod;
  const state = fn.islandInit('{"query":"seed"}');
  assert.equal(fn.islandQuery(state), "seed");
  const message = fn.islandEvent(state, "guide", "query", "input", "用語");
  assert.deepEqual(JSON.parse(message), { query: "用語" });
  fn.islandReceive(state, '{"query":false}');
  assert.equal(fn.islandQuery(state), "用語");
  assert.equal(fn.searchScore("用語", "専門用語", "", "", ""), 60n);
  assert.equal(fn.searchScore("get", "get", "", "", ""), 100n);
  const [slab, strings, count] = fn.islandRender(state, "guide").fields;
  assert.equal(count, 1n);
  assert.deepEqual(strings, ["value", "用語"]);
  assert.deepEqual(slab.toArray(), [5n, 1n, 1n, 0n, 0n]);
  slab.release();
  fn.islandDispose(state);
  state.release();
  assert.equal(mod.liveAllocations(), 0n);
}
