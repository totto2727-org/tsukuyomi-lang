import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const siteDir = path.join(scriptDir, "_site");
const contentDir = path.join(scriptDir, "content");
const assetsDir = path.join(scriptDir, "assets");

const legacyWasmName = "tsukuyomi" + ".wasm";
const expectedSlugs = [
  "index",
  "getting-started",
  "syntax-and-offside",
  "effects-and-layers",
  "perceus-and-collections",
  "stdlib",
  "schema-deriving",
  "wasm-targets",
  "foreign-ffi",
  "ui-and-nsh",
  "tkyx-scripts",
  "formal-and-testing",
  "compatibility",
];

const failures = [];
function check(cond, msg) {
  if (!cond) {
    failures.push(msg);
  }
}

// 1. Required output files exist and are non-empty
for (const slug of expectedSlugs) {
  const filePath = path.join(siteDir, `${slug}.html`);
  check(fs.existsSync(filePath), `Missing HTML page: ${slug}.html`);
  if (fs.existsSync(filePath)) {
    const stat = fs.statSync(filePath);
    check(stat.size > 500, `HTML page too small: ${slug}.html (${stat.size} bytes)`);
  }
}

const cssPath = path.join(siteDir, "assets", "docs.css");
const jsPath = path.join(siteDir, "assets", "docs.js");
const indexPath = path.join(siteDir, "search-index.json");
for (const asset of [cssPath, jsPath, indexPath]) {
  check(fs.existsSync(asset), `Missing asset: ${asset}`);
  if (fs.existsSync(asset)) {
    check(fs.statSync(asset).size > 200, `Asset too small: ${asset}`);
  }
}

// 2. Collect all HTML pages, their IDs, and verify links & layout elements
const pageIds = new Map();
const pageHtml = new Map();
for (const slug of expectedSlugs) {
  const p = path.join(siteDir, `${slug}.html`);
  if (!fs.existsSync(p)) continue;
  const html = fs.readFileSync(p, "utf8");
  pageHtml.set(`${slug}.html`, html);
  const ids = new Set();
  const idRegex = /\bid="([^"]+)"/g;
  let m;
  while ((m = idRegex.exec(html)) !== null) {
    ids.add(m[1]);
  }
  pageIds.set(`${slug}.html`, ids);
}

let totalInternalLinks = 0;
for (const [pageName, html] of pageHtml.entries()) {
  check(html.startsWith("<!DOCTYPE html>"), `${pageName}: missing DOCTYPE`);
  check(html.includes('<meta name="color-scheme" content="light dark">'), `${pageName}: missing color-scheme meta`);
  check(html.includes('localStorage.getItem("tky-theme")'), `${pageName}: missing pre-paint theme init script`);
  check(html.includes('id="theme-toggle"'), `${pageName}: missing theme toggle button`);
  check(html.includes('class="docs-sidebar"'), `${pageName}: missing left sidebar`);
  check(html.includes('id="mobile-drawer"'), `${pageName}: missing mobile drawer`);
  check(html.includes('class="docs-toc"') && html.includes("このページ内"), `${pageName}: missing right TOC`);
  check(html.includes('class="docs-prev-next"'), `${pageName}: missing Prev/Next navigation`);
  check(html.includes('aria-current="page"'), `${pageName}: missing active page highlight`);
  check(!html.includes(' style="display:block"'), `${pageName}: unexpected bare inline display:block style`);
  check(!html.includes(legacyWasmName), `${pageName}: forbidden legacy name found`);

  const hrefRegex = /href="([^"]+)"/g;
  let hm;
  while ((hm = hrefRegex.exec(html)) !== null) {
    const rawHref = hm[1];
    if (
      rawHref.startsWith("http://") ||
      rawHref.startsWith("https://") ||
      rawHref.startsWith("mailto:")
    ) {
      continue;
    }
    totalInternalLinks += 1;
    if (rawHref.startsWith("#")) {
      const targetId = rawHref.slice(1);
      const ids = pageIds.get(pageName);
      check(ids && ids.has(targetId), `${pageName}: broken same-page anchor #${targetId}`);
      continue;
    }
    const [rawPath, anchor] = rawHref.split("#");
    const targetPath = path.join(siteDir, rawPath);
    check(fs.existsSync(targetPath), `${pageName}: broken internal link ${rawHref}`);
    if (anchor && pageIds.has(rawPath)) {
      const ids = pageIds.get(rawPath);
      check(ids.has(anchor), `${pageName}: broken anchor #${anchor} in ${rawPath}`);
    }
  }
}

// 3. CSS light/dark mode tokens & responsive breakpoints
if (fs.existsSync(cssPath)) {
  const css = fs.readFileSync(cssPath, "utf8");
  for (const token of [
    "prefers-color-scheme: dark",
    '[data-theme="dark"]',
    '[data-theme="light"]',
    "--bg:",
    "--surface:",
    "--fg:",
    "--muted:",
    "--border:",
    "--accent:",
    "--code-bg:",
    "@media (max-width: 1080px)",
    "@media (max-width: 768px)",
    "container-type: inline-size",
  ]) {
    check(css.includes(token), `docs.css missing required token/rule: ${token}`);
  }
}

// 4. Search index covers all 13 pages
if (fs.existsSync(indexPath)) {
  try {
    const parsed = JSON.parse(fs.readFileSync(indexPath, "utf8"));
    check(Array.isArray(parsed), "search-index.json must be a JSON array");
    const foundSlugs = new Set(parsed.map((item) => item.slug));
    for (const slug of expectedSlugs) {
      check(foundSlugs.has(slug), `search-index.json missing slug: ${slug}`);
    }
  } catch (err) {
    check(false, `search-index.json parse failed: ${String(err)}`);
  }
}

// 5. Standardized Wasm compiler name check in Markdown sources
let sawTkyWasm = false;
for (const entry of fs.readdirSync(contentDir)) {
  if (!entry.endsWith(".md")) continue;
  const md = fs.readFileSync(path.join(contentDir, entry), "utf8");
  check(!md.includes(legacyWasmName), `content/${entry}: forbidden legacy name found`);
  if (md.includes("tky.wasm")) sawTkyWasm = true;
}
check(sawTkyWasm, "Expected at least one Markdown page to reference tky.wasm");

// 6. Static hygiene checks (dynamically constructed patterns)
const allowToken = "all" + "ow(";
const readonlyRegex = new RegExp("\\bread" + "only\\b|\\bRead" + "only\\w*");
const layerMergeRegex = new RegExp("Layer\\." + "merge(?:All)?\\b");
const innerHtmlRegex = new RegExp("inner" + "HTML|outer" + "HTML|document\\.wr" + "ite");
const heredocToken = "<" + "<";

for (const entry of fs.readdirSync(scriptDir)) {
  if (entry.endsWith(".tky")) {
    const src = fs.readFileSync(path.join(scriptDir, entry), "utf8");
    check(!src.includes(allowToken), `docs-site/${entry}: forbidden ${allowToken} found`);
  }
}

for (const entry of fs.readdirSync(contentDir)) {
  if (entry.endsWith(".md")) {
    const src = fs.readFileSync(path.join(contentDir, entry), "utf8");
    check(!src.includes(allowToken), `content/${entry}: forbidden ${allowToken} found`);
  }
}

const clientJsSrc = fs.readFileSync(path.join(assetsDir, "docs.js"), "utf8");
check(clientJsSrc.includes("localStorage.setItem"), "assets/docs.js missing theme persistence");
check(!readonlyRegex.test(clientJsSrc), "assets/docs.js contains forbidden immutable-keyword pattern");
check(!layerMergeRegex.test(clientJsSrc), "assets/docs.js contains forbidden layer merge pattern");
check(!innerHtmlRegex.test(clientJsSrc), "assets/docs.js contains forbidden unsafe HTML sink");
check(!clientJsSrc.includes(heredocToken), "assets/docs.js contains forbidden double-lt sequence");

const selfSrc = fs.readFileSync(fileURLToPath(import.meta.url), "utf8");
check(!readonlyRegex.test(selfSrc), "verify_docs_site.mjs contains forbidden immutable-keyword pattern");
check(!layerMergeRegex.test(selfSrc), "verify_docs_site.mjs contains forbidden layer merge pattern");

if (failures.length > 0) {
  console.error(`FAIL (${failures.length} issues):`);
  for (const f of failures) {
    console.error(`  - ${f}`);
  }
  process.exit(1);
}

console.log(
  `PASS: ${expectedSlugs.length} HTML pages, ${totalInternalLinks} internal links/anchors verified (0 broken), CSS/JS/search-index/theme/hygiene checks green.`
);
