import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const siteDir = path.join(scriptDir, "_site");
const apiDir = path.join(siteDir, "api");
const contentDir = path.join(scriptDir, "content");
const assetsDir = path.join(scriptDir, "assets");

const legacyWasmName = "tsukuyomi" + ".wasm";
const expectedSlugs = [
  "index",
  "getting-started",
  "syntax-and-offside",
  "effects-and-layers",
  "memory-and-collections",
  "stdlib",
  "schema-deriving",
  "wasm-targets",
  "foreign-ffi",
  "ui-and-apps",
  "tkyx-scripts",
  "formal-and-testing",
  "compatibility",
];

const compilerInternalPatterns = [
  { label: "Evidence Passing", re: /Evidence Passing/i },
  { label: "MIR", re: /\bMIR\b/ },
  { label: "Perceus", re: /\bPerceus\b/i },
  { label: "100% self-host", re: /100%\s*セルフホスト/ },
  { label: "stage0-rust-bootstrap", re: /stage0-rust-bootstrap/ },
  { label: "bootstrap.sh", re: /bootstrap\.sh/ },
  { label: "test.sh", re: /test\.sh/ },
  { label: "stage2.c", re: /stage2\.c/ },
  { label: "stage3.c", re: /stage3\.c/ },
  { label: "stageB.c", re: /stageB\.c/ },
  { label: "stageC.c", re: /stageC\.c/ },
  { label: "tky.wasm", re: /tky\.wasm/ },
  { label: "900001", re: /\b900001\b/ },
  { label: "900003", re: /\b900003\b/ },
  { label: "multi-shot", re: /multi-shot/i },
  { label: "multi-shot (JA)", re: /マルチショット/ },
  { label: "internal repo tree", re: /(?:\b(?:compiler|crates)\/|cmd\/tky\/|\.ael\/)/ },
];

const legacyFlowPatterns = [
  { label: "removed pub flow syntax", re: /\bpub\s+flow\s+/ },
  { label: "removed *_flow.tky path", re: /_flow\.tky\b/ },
];

const externalRefPatterns = [
  { label: "caseyard", re: /\bcaseyard\b/i },
  { label: "unkernel", re: /\bunkernel\b/i },
  { label: "NSH", re: /\bNSH\b/i },
  { label: "ibex", re: /\bibex\b/i },
  { label: "Acadia", re: /\bAcadia\b/i },
  { label: "Atlas", re: /\bAtlas\b/i },
  { label: "Admiral", re: /\bAdmiral\b/i },
  { label: "Effront", re: /\bEffront\b/i },
  { label: "tear", re: /\btear\b/i },
  { label: "tanstack", re: /\btanstack\b/i },
  { label: "blood", re: /\bblood\b/i },
  { label: "voidzero", re: /\bvoidzero\b/i },
  { label: "moonbit", re: /\bmoonbit\b/i },
  { label: "mooncakes", re: /\bmooncakes\b/i },
  { label: "rattle", re: /\brattle\b/i },
  { label: "zerolang", re: /\bzerolang\b/i },
  { label: "rustturboq", re: /\brustturboq\b/i },
];

const failures = [];
function check(cond, msg) {
  if (!cond) {
    failures.push(msg);
  }
}

function collectHtmlFiles(dirPath) {
  const out = [];
  if (!fs.existsSync(dirPath)) return out;
  for (const entry of fs.readdirSync(dirPath, { withFileTypes: true })) {
    const full = path.join(dirPath, entry.name);
    if (entry.isDirectory()) {
      for (const nested of collectHtmlFiles(full)) out.push(nested);
    } else if (entry.name.endsWith(".html")) {
      out.push(full);
    }
  }
  return out;
}

function collectIds(html) {
  const ids = new Set();
  const idRegex = /\bid="([^"]+)"/g;
  let m;
  while ((m = idRegex.exec(html)) !== null) {
    ids.add(m[1]);
  }
  return ids;
}

function checkForbiddenText(label, text, { skipExternalRefs = false } = {}) {
  for (const pat of compilerInternalPatterns) {
    check(!pat.re.test(text), `${label}: forbidden compiler-internal term "${pat.label}" found`);
  }
  for (const pat of legacyFlowPatterns) {
    check(!pat.re.test(text), `${label}: forbidden legacy syntax/path "${pat.label}" found`);
  }
  if (!skipExternalRefs) {
    for (const pat of externalRefPatterns) {
      check(!pat.re.test(text), `${label}: forbidden external reference name "${pat.label}" found`);
    }
  }
}

const hasApiDir = fs.existsSync(apiDir) && fs.statSync(apiDir).isDirectory();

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

// 2. Collect all main HTML pages, their IDs, and verify links, layout elements, and forbidden strings
const pageIds = new Map();
const pageHtml = new Map();
for (const slug of expectedSlugs) {
  const p = path.join(siteDir, `${slug}.html`);
  if (!fs.existsSync(p)) continue;
  const html = fs.readFileSync(p, "utf8");
  pageHtml.set(`${slug}.html`, html);
  pageIds.set(`${slug}.html`, collectIds(html));
}

let totalInternalLinks = 0;
let deferredApiLinks = 0;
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
  check(html.includes('href="api/index.html"'), `${pageName}: missing link to api/index.html`);
  check(!html.includes(' style="display:block"'), `${pageName}: unexpected bare inline display:block style`);
  check(!html.includes(legacyWasmName), `${pageName}: forbidden legacy name found`);
  checkForbiddenText(`_site/${pageName}`, html, {
    skipExternalRefs: pageName === "compatibility.html",
  });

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
    const isApiTarget = rawPath === "api" || rawPath.startsWith("api/");
    if (isApiTarget && !hasApiDir) {
      deferredApiLinks += 1;
      continue;
    }
    const targetPath = path.join(siteDir, rawPath);
    check(fs.existsSync(targetPath), `${pageName}: broken internal link ${rawHref}`);
    if (anchor && pageIds.has(rawPath)) {
      const ids = pageIds.get(rawPath);
      check(ids.has(anchor), `${pageName}: broken anchor #${anchor} in ${rawPath}`);
    }
  }
}

// 3. Verify optional generated api/ docs site when present
let apiHtmlCount = 0;
let apiSvgCount = 0;
if (hasApiDir) {
  const apiIndexPath = path.join(apiDir, "index.html");
  const apiSearchPath = path.join(apiDir, "search-index.json");
  check(fs.existsSync(apiIndexPath) && fs.statSync(apiIndexPath).size > 200, "api/index.html missing or too small");
  check(fs.existsSync(apiSearchPath) && fs.statSync(apiSearchPath).size > 2, "api/search-index.json missing or empty");
  if (fs.existsSync(apiSearchPath)) {
    try {
      const apiIdx = JSON.parse(fs.readFileSync(apiSearchPath, "utf8"));
      const nonEmpty = Array.isArray(apiIdx)
        ? apiIdx.length > 0
        : apiIdx !== null && typeof apiIdx === "object" && Object.keys(apiIdx).length > 0;
      check(nonEmpty, "api/search-index.json must be non-empty JSON");
    } catch (err) {
      check(false, `api/search-index.json parse failed: ${String(err)}`);
    }
  }

  const apiFiles = collectHtmlFiles(apiDir);
  apiHtmlCount = apiFiles.length;
  const apiIdMap = new Map();
  const apiHtmlMap = new Map();
  for (const fullPath of apiFiles) {
    const html = fs.readFileSync(fullPath, "utf8");
    apiHtmlMap.set(fullPath, html);
    apiIdMap.set(fullPath, collectIds(html));
  }

  const extScriptRe = /<script\b[^>]*\bsrc="https?:\/\//i;
  const extLinkRe = /<link\b[^>]*\bhref="https?:\/\//i;

  for (const [fullPath, html] of apiHtmlMap.entries()) {
    const rel = path.relative(siteDir, fullPath);
    check(html.includes("doc-sidebar"), `${rel}: missing doc-sidebar landmark`);
    check(html.includes("doc-main"), `${rel}: missing doc-main landmark`);
    check(html.includes("doc-toc"), `${rel}: missing doc-toc landmark`);
    check(html.includes("theme-toggle") || html.includes("data-theme-toggle"), `${rel}: missing theme toggle`);
    check(!extScriptRe.test(html), `${rel}: external CDN script tag forbidden`);
    check(!extLinkRe.test(html), `${rel}: external CDN stylesheet/link tag forbidden`);

    const hasInlineSvg = html.includes("<svg");
    if (hasInlineSvg) apiSvgCount += 1;
    if (html.includes("flow-diagram") || html.includes("data-flow-diagram")) {
      check(hasInlineSvg, `${rel}: flow-bearing page missing inline <svg diagram`);
    }

    const hrefRegex = /href="([^"]+)"/g;
    let hm;
    while ((hm = hrefRegex.exec(html)) !== null) {
      const rawHref = hm[1];
      if (
        rawHref.startsWith("http://") ||
        rawHref.startsWith("https://") ||
        rawHref.startsWith("mailto:") ||
        rawHref.startsWith("data:")
      ) {
        continue;
      }
      if (rawHref.startsWith("#")) {
        const targetId = rawHref.slice(1);
        const ids = apiIdMap.get(fullPath);
        check(ids && ids.has(targetId), `${rel}: broken same-page anchor #${targetId}`);
        continue;
      }
      const [rawPath, anchor] = rawHref.split("#");
      if (!rawPath) continue;
      const targetPath = path.resolve(path.dirname(fullPath), rawPath);
      check(fs.existsSync(targetPath), `${rel}: broken internal link ${rawHref}`);
      if (anchor && apiIdMap.has(targetPath)) {
        const ids = apiIdMap.get(targetPath);
        check(ids.has(anchor), `${rel}: broken anchor #${anchor} in ${rawHref}`);
      }
    }
  }
  check(apiSvgCount > 0, "Expected at least one inline <svg state diagram in api/ HTML pages");
}

// 4. CSS light/dark mode tokens & responsive breakpoints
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

// 5. Search index covers all 13 pages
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

// 6. Forbidden-term and hygiene checks across Markdown sources
const allowToken = "all" + "ow(";
const immutRegex = new RegExp("\\bread" + "only\\b|\\bRead" + "only\\w*");
const layerMergeRegex = new RegExp("Layer\\." + "merge(?:All)?\\b");
const htmlSinkRegex = new RegExp("inner" + "HTML|outer" + "HTML|document\\.wr" + "ite");
const heredocToken = "<" + "<";

for (const entry of fs.readdirSync(contentDir)) {
  if (!entry.endsWith(".md")) continue;
  const md = fs.readFileSync(path.join(contentDir, entry), "utf8");
  check(!md.includes(legacyWasmName), `content/${entry}: forbidden legacy name found`);
  check(!md.includes(allowToken), `content/${entry}: forbidden ${allowToken} found`);
  checkForbiddenText(`content/${entry}`, md, {
    skipExternalRefs: entry === "compatibility.md",
  });
}

for (const entry of fs.readdirSync(scriptDir)) {
  if (entry.endsWith(".tky")) {
    const src = fs.readFileSync(path.join(scriptDir, entry), "utf8");
    check(!src.includes(allowToken), `docs-site/${entry}: forbidden ${allowToken} found`);
  }
}

const clientJsSrc = fs.readFileSync(path.join(assetsDir, "docs.js"), "utf8");
check(clientJsSrc.includes("localStorage.setItem"), "assets/docs.js missing theme persistence");
check(!immutRegex.test(clientJsSrc), "assets/docs.js contains forbidden immutable-keyword pattern");
check(!layerMergeRegex.test(clientJsSrc), "assets/docs.js contains forbidden layer merge pattern");
check(!htmlSinkRegex.test(clientJsSrc), "assets/docs.js contains forbidden unsafe HTML sink");
check(!clientJsSrc.includes(heredocToken), "assets/docs.js contains forbidden double-lt sequence");

const selfSrc = fs.readFileSync(fileURLToPath(import.meta.url), "utf8");
check(!immutRegex.test(selfSrc), "verify_docs_site.mjs contains forbidden immutable-keyword pattern");
check(!layerMergeRegex.test(selfSrc), "verify_docs_site.mjs contains forbidden layer merge pattern");
check(!htmlSinkRegex.test(selfSrc), "verify_docs_site.mjs contains forbidden unsafe HTML sink");
check(!selfSrc.includes(heredocToken), "verify_docs_site.mjs contains forbidden double-lt sequence");

if (failures.length > 0) {
  console.error(`FAIL (${failures.length} issues):`);
  for (const f of failures) {
    console.error(`  - ${f}`);
  }
  process.exit(1);
}

const apiSummary = hasApiDir
  ? `api/ verified (${apiHtmlCount} HTML pages, ${apiSvgCount} pages with inline SVG)`
  : `api/ not built yet (${deferredApiLinks} api/* link(s) deferred)`;

console.log(
  `PASS: ${expectedSlugs.length} HTML pages, ${totalInternalLinks} internal links/anchors verified, ${apiSummary}, CSS/JS/search-index/forbidden/hygiene checks green.`
);
