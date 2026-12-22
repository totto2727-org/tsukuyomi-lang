import { copyFileSync, mkdirSync, readFileSync } from "node:fs";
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

const bytes = readFileSync(join(out, "search.wasm"));
const gzip = gzipSync(bytes, { level: 9 }).length;
console.log(`Search island: ${bytes.length} bytes, ${gzip} bytes gzip`);
assert.ok(gzip < 100 * 1024, "Search island exceeds 100 KiB gzip");
