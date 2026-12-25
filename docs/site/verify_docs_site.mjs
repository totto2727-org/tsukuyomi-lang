import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { siteTarget } from "./site_target.mjs";

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const siteDir = path.join(scriptDir, "_site");
const apiPrefix = process.env.TKY_DOC_PREFIX || "/api";
const apiDir = path.join(siteDir, apiPrefix.slice(1));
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

const format = process.env.TKY_DOC_URL_FORMAT ?? "clean";
if (!["clean", "html", "slash"].includes(format)) throw new Error("Invalid URL format: " + format);
const pageFile = slug => format === "slash" && slug !== "index" ? slug + "/index.html" : slug + ".html";
const pageUrl = slug => format === "html" ? slug + ".html" : slug === "index" ? "./" : slug + (format === "slash" ? "/" : "");
const hasApiDir = fs.existsSync(apiDir) && fs.statSync(apiDir).isDirectory();
check(hasApiDir, "Missing API reference under " + apiPrefix);
for (const file of ["boot.mjs", "search.mjs", "search.wasm"]) {
  check(fs.existsSync(path.join(siteDir, "islands", file)), "Missing island asset " + file);
}

// 1. Required output files exist and are non-empty
for (const slug of expectedSlugs) {
  const filePath = path.join(siteDir, pageFile(slug));
  check(fs.existsSync(filePath), `Missing HTML page: ${slug}.html`);
  if (fs.existsSync(filePath)) {
    const stat = fs.statSync(filePath);
    check(stat.size > 500, `HTML page too small: ${slug}.html (${stat.size} bytes)`);
  }
}

function resolveLink(base, href) {
  if (!/\.(?:css|js|mjs|json|tkyi|svg)$/.test(href)) {
    if (format === "clean") check(!href.endsWith(".html"), `Link triggers an HTML redirect: ${href}`);
    if (format === "html") check(href.endsWith(".html"), `Expected an HTML link: ${href}`);
    if (format === "slash") check(href.endsWith("/"), `Expected a directory link: ${href}`);
  }
  const rel = href.endsWith("/") ? href + "index.html" : path.extname(href) ? href : href + ".html";
  return siteTarget(siteDir, base, rel);
}

function checkAssets(base, name) {
  const assets = {};
  const dir = path.join(base, "assets");
  const files = fs.existsSync(dir) ? fs.readdirSync(dir) : [];
  for (const stem of ["theme", name]) {
    for (const ext of ["css", "js"]) {
      const pattern = new RegExp(`^${stem}\\.[a-f0-9]{16}\\.${ext}$`);
      const matches = files.filter((file) => pattern.test(file));
      check(matches.length === 1, `${dir}: expected one hashed ${stem}.${ext}`);
      if (matches.length !== 1) continue;
      const file = matches[0];
      const contents = fs.readFileSync(path.join(dir, file), "utf8");
      const hash = createHash("sha256").update(contents).digest("hex").slice(0, 16);
      check(file === `${stem}.${hash}.${ext}`, `${file}: stale content hash`);
      check(contents.length > 200, `${file}: asset too small`);
      assets[`${stem}.${ext}`] = { url: "assets/" + file, contents };
    }
  }
  return assets;
}

function checkHead(page, html, assets, root) {
  const prefix = path.relative(path.dirname(path.join(siteDir, page)), root);
  const assetUrl = url => prefix ? prefix + "/" + url : url;
  const meta = html.indexOf('<meta name="color-scheme" content="light dark">');
  const preload = html.indexOf(`<link rel="preload" as="style" href="${assetUrl(assets["theme.css"]?.url)}">`);
  const init = html.indexOf(`<script src="${assetUrl(assets["theme.js"]?.url)}"></script>`);
  const css = html.indexOf('<link rel="stylesheet"');
  check(meta >= 0 && meta < preload && preload < init && init < css && css < html.indexOf("</head>"),
    `${page}: expected color scheme, theme preload, synchronous script, then CSS in head`);
  for (const { url } of Object.values(assets)) {
    const attr = url.endsWith(".js") ? "src" : "href";
    check(html.includes(`${attr}="${assetUrl(url)}"`), `${page}: missing ${url}`);
  }
  const base = path.dirname(path.join(siteDir, page));
  const assetPath = url => siteTarget(siteDir, base, url);
  const module = html.match(/data-tky-module="([^"]+)"/)?.[1];
  const boot = html.match(/<script[^>]*src="([^"]*islands\/boot\.mjs)"/)?.[1];
  check(module && assetPath(module) === path.join(siteDir, "islands/search.mjs"), page + ": missing search module");
  check(boot && assetPath(boot) === path.join(siteDir, "islands/boot.mjs"), page + ": missing boot module");
  check(html.includes('data-tky-slot="query"') && html.includes('data-tky-node="1"') &&
    html.includes('data-tky-when="interaction"'), page + ": missing search bindings");
  check(html.includes("theme-icon-light") && html.includes("theme-icon-dark"), `${page}: missing theme labels`);
}

const guideAssets = checkAssets(siteDir, "docs");
const headersPath = path.join(siteDir, "_headers");
const headers = fs.existsSync(headersPath) ? fs.readFileSync(headersPath, "utf8") : "";
for (const route of ["/assets/*", apiPrefix + "/assets/*"]) {
  check(headers.includes(`${route}\n  Cache-Control: public, max-age=31536000, immutable`),
    `_headers: missing immutable cache for ${route}`);
}
check(headers.includes("Content-Security-Policy: ") && headers.includes("'wasm-unsafe-eval'"), "Missing CSP for island scripts");
check(headers.includes('Speculation-Rules: "/prerender.json"') &&
  headers.includes("Content-Type: application/speculationrules+json") &&
  fs.existsSync(path.join(siteDir, "prerender.json")), "Missing prerender configuration");
const indexPath = path.join(siteDir, "search-index.json");
check(fs.existsSync(indexPath) && fs.statSync(indexPath).size > 200, "Missing or empty search-index.json");

// 2. Collect all main HTML pages, their IDs, and verify links, layout elements, and forbidden strings
const pageIds = new Map();
const pageHtml = new Map();
for (const slug of expectedSlugs) {
  const p = path.join(siteDir, pageFile(slug));
  if (!fs.existsSync(p)) continue;
  const html = fs.readFileSync(p, "utf8");
  pageHtml.set(pageFile(slug), html);
  pageIds.set(pageFile(slug), collectIds(html));
}

let totalInternalLinks = 0;
for (const [pageName, html] of pageHtml.entries()) {
  check(html.startsWith("<!DOCTYPE html>"), `${pageName}: missing DOCTYPE`);
  checkHead(pageName, html, guideAssets, siteDir);
  check(html.includes("&#39;wasm-unsafe-eval&#39;"), pageName + ": missing Wasm CSP");
  check(html.includes('id="theme-toggle"'), `${pageName}: missing theme toggle button`);
  check(html.includes('class="docs-sidebar"'), `${pageName}: missing left sidebar`);
  check(html.includes('id="mobile-drawer"'), `${pageName}: missing mobile drawer`);
  check(html.includes('class="docs-toc"') && html.includes("このページ内"), `${pageName}: missing right TOC`);
  check(html.includes('class="docs-prev-next"'), `${pageName}: missing Prev/Next navigation`);
  check(html.includes('aria-current="page"'), `${pageName}: missing active page highlight`);
  const base = path.dirname(path.join(siteDir, pageName));
  const apiHome = path.relative(base, apiDir) + (format === "html" ? "/index.html" : "/");
  check(html.includes(`href="${apiHome}"`), `${pageName}: missing link to ${apiHome}`);
  check(!html.includes(' style="display:block"'), `${pageName}: unexpected bare inline display:block style`);
  check(!html.includes(legacyWasmName), `${pageName}: forbidden legacy name found`);
  checkForbiddenText(`_site/${pageName}`, html, {
    skipExternalRefs: pageName === pageFile("compatibility"),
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
    const targetPath = resolveLink(base, rawPath);
    const targetPage = path.relative(siteDir, targetPath);
    check(fs.existsSync(targetPath), `${pageName}: broken internal link ${rawHref}`);
    if (anchor && pageIds.has(targetPage)) {
      const ids = pageIds.get(targetPage);
      check(ids.has(anchor), `${pageName}: broken anchor #${anchor} in ${rawPath}`);
    }
  }
}

// 3. Verify the API subrouter
let apiHtmlCount = 0;
let apiSvgCount = 0;
if (hasApiDir) {
  const apiAssets = checkAssets(apiDir, "doc");
  for (const file of ["theme.js", "theme.css"]) {
    check(apiAssets[file]?.url === guideAssets[file]?.url, "Guide and API disagree on " + file);
  }
  const apiIndexPath = path.join(apiDir, "index.html");
  const apiSearchPath = path.join(apiDir, "search-index.json");
  const apiIndex = JSON.parse(fs.readFileSync(path.join(apiDir, "index.json"), "utf8"));
  check(apiIndex.packages.every(pkg =>
    !path.isAbsolute(pkg.dir) && pkg.items.every(item => !path.isAbsolute(item.file))
  ), "API source locations must be relative to the toolchain workspace");
  check(fs.existsSync(apiIndexPath) && fs.statSync(apiIndexPath).size > 200, "api/index.html missing or too small");
  check(fs.existsSync(apiSearchPath) && fs.statSync(apiSearchPath).size > 2, "api/search-index.json missing or empty");
  const apiFiles = collectHtmlFiles(apiDir);
  apiHtmlCount = apiFiles.length;
  const apiIdMap = new Map();
  const apiHtmlMap = new Map();
  for (const fullPath of apiFiles) {
    const html = fs.readFileSync(fullPath, "utf8");
    apiHtmlMap.set(fullPath, html);
    apiIdMap.set(fullPath, collectIds(html));
  }

  if (fs.existsSync(apiSearchPath)) {
    try {
      const apiIdx = JSON.parse(fs.readFileSync(apiSearchPath, "utf8"));
      const entries = Array.isArray(apiIdx) ? apiIdx : apiIdx.entries;
      check(Array.isArray(entries) && entries.length > 0, "API search index has no entries");
      check(entries.some(item => item.pkg_path === "std/content" && item.name === "markdownRouter"),
        "Missing Markdown subrouter in API search");
      check(entries.some(item => item.pkg_path === "std/http_server" && item.name === "exportStatic"),
        "Missing static exporter in API search");
      for (const item of entries) {
        const [url, anchor] = item.url.split("#");
        const ids = apiIdMap.get(resolveLink(apiDir, url));
        check(ids && (!anchor || ids.has(anchor)), "Broken API search URL " + item.url);
      }
    } catch (err) {
      check(false, `api/search-index.json validation failed: ${String(err)}`);
    }
  }

  const extScriptRe = /<script\b[^>]*\bsrc="https?:\/\//i;
  const extLinkRe = /<link\b[^>]*\bhref="https?:\/\//i;

  for (const [fullPath, html] of apiHtmlMap.entries()) {
    const rel = path.relative(siteDir, fullPath);
    checkHead(rel, html, apiAssets, apiDir);
    const guide = html.match(/<a class="doc-guide" href="([^"]+)"/)?.[1];
    check(guide && resolveLink(path.dirname(fullPath), guide) === path.join(siteDir, "index.html"),
      rel + ": incorrect guide backlink");
    check(html.includes("&#39;wasm-unsafe-eval&#39;"), rel + ": missing Wasm CSP");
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
      const targetPath = resolveLink(path.dirname(fullPath), rawPath);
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
if (guideAssets["theme.css"] && guideAssets["docs.css"]) {
  const css = guideAssets["theme.css"].contents + guideAssets["docs.css"].contents;
  for (const token of [
    "prefers-color-scheme: dark",
    '[data-theme="dark"]',
    '[data-theme="light"]',
    "@view-transition",
    "scrollbar-gutter: stable",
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
    check(parsed.length === expectedSlugs.length, "Unexpected guide search entry count");
    check(parsed.every((item, i) => item.slug === expectedSlugs[i]), "Guide search and navigation order differ");
    for (const item of parsed) {
      check(item.title && item.description && item.section && Array.isArray(item.headings),
        "Incomplete guide search metadata for " + item.slug);
      check(!Object.hasOwn(item, "body"), "Unexpected guide body in search index for " + item.slug);
      check(item.url === pageUrl(item.slug), "Wrong guide search URL " + item.url);
    }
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

const generatorDir = path.resolve(scriptDir, "../../toolchain/cmd/docs_site");
check(fs.existsSync(path.join(generatorDir, "main.tky")), "Missing site generator");
for (const entry of fs.readdirSync(generatorDir)) {
  if (entry.endsWith(".tky")) {
    const src = fs.readFileSync(path.join(generatorDir, entry), "utf8");
    check(!src.includes(allowToken), `toolchain/cmd/docs_site/${entry}: forbidden ${allowToken} found`);
  }
}

const clientJsSrc = fs.readFileSync(path.join(assetsDir, "docs.js"), "utf8");
const themeJs = guideAssets["theme.js"]?.contents || "";
check(themeJs.includes("localStorage.setItem") && themeJs.includes("tky-theme"), "Missing shared theme persistence");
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

const apiSummary = `API verified (${apiHtmlCount} HTML pages, ${apiSvgCount} pages with inline SVG)`;

console.log(
  `PASS: ${expectedSlugs.length} HTML pages, ${totalInternalLinks} internal links/anchors verified, ${apiSummary}, CSS/JS/search-index/forbidden/hygiene checks green.`
);
