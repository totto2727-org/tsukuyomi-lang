import { copyFileSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { gzipSync } from "node:zlib";
import { join } from "node:path";
import assert from "node:assert/strict";

const site = join(import.meta.dirname, "_site");
const out = join(site, "islands");
mkdirSync(out, { recursive: true });
copyFileSync("std/ui_web/boot.mjs", join(out, "boot.mjs"));
for (const file of ["search.wasm", "search.mjs"]) {
  copyFileSync(join(import.meta.dirname, "search/_build/wasm", file), join(out, file));
}

// Standalone tky doc output remains usable without the site's Wasm assets.
const api = join(site, "api");
for (const file of readdirSync(api).filter(name => name.endsWith(".html"))) {
  const path = join(api, file);
  const html = readFileSync(path, "utf8")
    .replace("script-src 'self'", "script-src 'self' 'wasm-unsafe-eval'")
    .replace("</head>", '<script type="module" src="/islands/boot.mjs"></script>\n</head>')
    .replace('class="doc-search-wrap"', 'class="doc-search-wrap" data-tky-island="api-search" data-tky-when="interaction" data-tky-module="/islands/search.mjs"')
    .replace('id="global-search"', 'id="global-search" data-tky-slot="query" data-tky-node="1"');
  assert.match(html, /data-tky-island="api-search"/);
  assert.match(html, /data-tky-slot="query"/);
  assert.match(html, /script-src 'self' 'wasm-unsafe-eval'/);
  writeFileSync(path, html);
}

const bytes = readFileSync(join(out, "search.wasm"));
const gzip = gzipSync(bytes, { level: 9 }).length;
console.log(`Search island: ${bytes.length} bytes, ${gzip} bytes gzip`);
assert.ok(gzip < 100 * 1024, "Search island exceeds 100 KiB gzip");
