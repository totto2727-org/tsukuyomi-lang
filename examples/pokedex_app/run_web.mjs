// Target 1 — Web runner: pure-.tky Wasm + V8 JSPI (effect@4.1.5) + live PokéAPI v2 fetch
// + Strict-CSP content-hashed asset bundle verification.
// Usage: node examples/pokedex_app/run_web.mjs [--offline]

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { Effect, Layer } from "effect";

const scriptDir = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(scriptDir, "../..");
const tkyBin = join(repoRoot, "toolchain/_build/bin/tky");
const isOffline = process.argv.includes("--offline");
const mode = isOffline ? "offline" : "live";

execFileSync(tkyBin, ["build", "--target", "wasm-jspi", "--emit-js", "examples/pokedex_app"], {
  cwd: repoRoot,
  env: { ...process.env, TKY_STD_DIR: join(repoRoot, "toolchain/std") },
  stdio: "inherit",
});

const wasmDir = join(scriptDir, "_build/wasm");
const wasmPath = join(wasmDir, "pokedex_app.wasm");
const wrapperPath = join(wasmDir, "pokedex_app.mjs");
const cssSourcePath = join(scriptDir, "web/styles.css");
const hydrateSourcePath = join(scriptDir, "web/hydrate.mjs");

const { loadModule, WebFetch } = await import(wrapperPath);
const mod = await Effect.runPromise(loadModule());
assert.equal(mod.liveAllocations(), 0n, "initial Wasm liveAllocations must be 0n");

let hostFetchCalls = 0;
const webFetchLayer = Layer.succeed(WebFetch, {
  getText: (url) =>
    Effect.promise(async () => {
      hostFetchCalls += 1;
      try {
        const resp = await fetch(url, {
          headers: { Accept: "application/json" },
        });
        const text = await resp.text();
        if (!resp.ok) {
          return `STATUS:${resp.status}\n${text}`;
        }
        return text;
      } catch (err) {
        return `ERR:${String(err)}`;
      }
    }),
});

const rawJson = await Effect.runPromise(
  mod.fn.web_runPokedexWeb(mode).pipe(Effect.provide(webFetchLayer))
);

const result = JSON.parse(rawJson);
assert.equal(result.ok, true, `web_runPokedexWeb failed: ${result.error ?? "unknown"}`);
assert.equal(result.mode, mode);
assert.equal(result.cacheHitVerified, true, "@cache hit must avoid duplicate HTTP call");
assert.equal(result.liveDomHandles, 0, "WebDomBridge must leak 0 DOM handles");
assert.ok(result.initDomOps > 0, "initial DOM Slab batch must contain ops");
assert.ok(result.deltaDomOps > 0, "reactive update DOM Slab batch must contain delta ops");
assert.ok(result.slotUpdates > 0, "TemplatePlan must perform leaf slot updates");
assert.equal(
  result.templateBuildsBefore,
  result.templateBuildsAfter,
  "leaf updates must not rebuild template root"
);
assert.ok(result.ssrHtml.includes("data-tky-slot="), "SSR HTML must expose data-tky-slot markers");
assert.ok(result.liveHtml.includes("ピカチュウ"), "live SSR HTML must contain Japanese Pikachu name");
assert.equal(result.pikachu.id, 25);
assert.equal(result.pikachu.nameJa, "ピカチュウ");
assert.equal(result.pikachu.nameEn, "Pikachu");
assert.equal(result.pikachu.total, 320);

if (!isOffline) {
  assert.ok(hostFetchCalls > 0, "live mode must perform real fetch() requests against pokeapi.co");
}

const leaks = mod.liveAllocations();
assert.equal(leaks, 0n, `expected Wasm liveAllocations() === 0n, got ${leaks}n`);

// Emit Strict-CSP content-hashed static bundle in examples/pokedex_app/dist/web/
function sha256Short(buf) {
  return createHash("sha256").update(buf).digest("hex").slice(0, 12);
}

const distWebDir = join(scriptDir, "dist/web");
rmSync(distWebDir, { recursive: true, force: true });
mkdirSync(distWebDir, { recursive: true });

const wasmBytes = readFileSync(wasmPath);
const cssBytes = readFileSync(cssSourcePath);
const hydrateBytes = readFileSync(hydrateSourcePath);

const wasmName = `pokedex.${sha256Short(wasmBytes)}.wasm`;
const cssName = `styles.${sha256Short(cssBytes)}.css`;
const hydrateName = `hydrate.${sha256Short(hydrateBytes)}.mjs`;

writeFileSync(join(distWebDir, wasmName), wasmBytes);
writeFileSync(join(distWebDir, cssName), cssBytes);
writeFileSync(join(distWebDir, hydrateName), hydrateBytes);

const cspPolicy = [
  "default-src 'none'",
  "script-src 'self' 'wasm-unsafe-eval'",
  "style-src 'self'",
  "connect-src 'self' https://pokeapi.co",
  "img-src 'self' https://raw.githubusercontent.com",
  "base-uri 'none'",
  "form-action 'none'",
].join("; ");

const indexHtml = [
  "<!doctype html>",
  "<html lang=\"ja\">",
  "<head>",
  "  <meta charset=\"utf-8\">",
  "  <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">",
  `  <meta http-equiv=\"Content-Security-Policy\" content=\"${cspPolicy}\">`,
  "  <title>Tsukuyomi Pokédex — PokéAPI v2</title>",
  `  <link rel=\"stylesheet\" href=\"./${cssName}\">`,
  `  <script type=\"module\" src=\"./${hydrateName}\"></script>`,
  "</head>",
  "<body>",
  `  <main id=\"pokedex-mount\" data-tky-wasm=\"./${wasmName}\">${result.liveHtml}</main>`,
  "</body>",
  "</html>",
  "",
].join("\n");

// Verify zero inline <script> bodies and zero <style> tags (Strict CSP)
assert.ok(!/<style[\s>]/i.test(indexHtml), "Strict-CSP HTML must contain zero <style> tags");
assert.ok(
  !/<script(?![^>]*\bsrc=)[^>]*>/i.test(indexHtml),
  "Strict-CSP HTML must contain zero inline <script> tags"
);
assert.ok(
  !/\bon[a-z]+\s*=/i.test(indexHtml),
  "Strict-CSP HTML must contain zero inline event handlers"
);

const indexPath = join(distWebDir, "index.html");
writeFileSync(indexPath, indexHtml, "utf8");
const manifest = {
  mode,
  cspPolicy,
  assets: { wasm: wasmName, css: cssName, hydrate: hydrateName },
  wasmBytes: wasmBytes.length,
  apiTotalCount: result.apiTotalCount,
  fetchedCount: result.fetchedCount,
  hydratedEntriesCount: result.hydratedEntriesCount,
  httpCalls: result.httpCalls,
  hostFetchCalls,
  cacheHitVerified: result.cacheHitVerified,
  initDomOps: result.initDomOps,
  deltaDomOps: result.deltaDomOps,
  slotUpdates: result.slotUpdates,
  liveDomHandles: result.liveDomHandles,
  liveAllocations: leaks.toString(),
};
writeFileSync(join(distWebDir, "manifest.json"), JSON.stringify(manifest, null, 2) + "\n", "utf8");

console.log(`=== Target 1: Web (Wasm + V8 JSPI + Strict-CSP) [${mode}] ===`);
console.log(`Assets: ${wasmName} (${wasmBytes.length}B), ${cssName}, ${hydrateName}`);
console.log(`CSP: ${cspPolicy}`);
console.log(`PokéAPI: fetched=${result.fetchedCount} (total=${result.apiTotalCount}), hydrated=${result.hydratedEntriesCount}, hostFetchCalls=${hostFetchCalls}, repoHttpCalls=${result.httpCalls}, cacheHitVerified=${result.cacheHitVerified}`);
console.log(`Pikachu: ${result.pikachu.dexNumber} ${result.pikachu.nameJa} (${result.pikachu.nameEn}) | ${result.pikachu.genusJa} | ${result.pikachu.height} / ${result.pikachu.weight}`);
console.log(`Flavor(JA): ${result.pikachu.flavorJa}`);
console.log(`Stats: HP=${result.pikachu.stats.hp} ATK=${result.pikachu.stats.attack} DEF=${result.pikachu.stats.defense} SPA=${result.pikachu.stats.spAtk} SPD=${result.pikachu.stats.spDef} SPE=${result.pikachu.stats.speed} TOTAL=${result.pikachu.total}`);
console.log(`DOM Slab: initOps=${result.initDomOps} deltaOps=${result.deltaDomOps} slotUpdates=${result.slotUpdates} templateBuilds=${result.templateBuildsBefore}->${result.templateBuildsAfter} liveDomHandles=${result.liveDomHandles}`);
console.log(`liveAllocations() === ${leaks}n`);
console.log(`SSR HTML preview (${result.ssrHtml.length} chars): ${result.ssrHtml.slice(0, 260)}...`);
console.log(`Strict-CSP bundle written to ${indexPath}`);
