import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const cwd = fs.mkdtempSync(path.resolve("toolchain/_build/compatibility-"));
try {
  const data = path.join(cwd, "docs/compatibility/data");
  fs.mkdirSync(data, { recursive: true });
  fs.writeFileSync(path.join(data, "namespaces.csv"), "");
  fs.writeFileSync(path.join(data, "ecosystems.json"), JSON.stringify({
    categories: [{ slug: "valid-1" }, { slug: "../outside" }],
  }));
  const run = spawnSync("tkyx", [path.resolve("docs/compatibility/gen_compatibility_docs.tkyx"), "--check"],
    { cwd, encoding: "utf8" });
  if (run.error) throw run.error;
  assert.equal(run.status, 1, run.stderr);
  assert.match(run.stderr, /Invalid category slug/);
} finally {
  fs.rmSync(cwd, { recursive: true, force: true });
}
