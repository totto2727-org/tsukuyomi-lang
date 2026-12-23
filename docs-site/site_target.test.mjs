import assert from "node:assert/strict";
import path from "node:path";
import { siteTarget } from "./site_target.mjs";

const root = path.resolve("_site");
const base = path.join(root, "api");
for (const link of ["/index.html", "../index.html"]) {
  assert.equal(siteTarget(root, base, link), path.join(root, "index.html"));
}
for (const link of ["../../other", "/../other", "../../_site-copy/index.html"]) {
  assert.throws(() => siteTarget(root, base, link), /escapes/);
}
