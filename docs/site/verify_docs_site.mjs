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

const retiredSpecPatterns = [
  { label: "old repo URL without -lang", re: /totto2727-org\/tsukuyomi(?![-\w])/ },
  { label: "removed --backend c", re: /--backend\s+c(?:11)?\b/ },
  { label: "removed --single-c", re: /--single-c\b/ },
  { label: "removed tky lang c emit", re: /\btky\s+lang\s+c\s+emit\b/ },
  { label: "removed standalone tky bench", re: /\btky\s+bench\b/ },
  { label: "removed wasm_opt", re: /\bwasm_opt\b/ },
  { label: "removed @schema.list", re: /@schema\.list\b/ },
  { label: "removed pub flow syntax", re: /\bpub\s+flow\s+/ },
  { label: "removed *_flow.tky path", re: /_flow\.tky\b/ },
  { label: "retired stage0-rust-bootstrap", re: /stage0-rust-bootstrap/ },
  { label: "retired stackful fiber claim", re: /スタックフル/ },
  { label: "retired wasm-core target", re: /\bwasm-core\b/ },
];

const internalNoisePatterns = [
  { label: "examples/ path", re: /\bexamples\// },
  { label: "pokedex demo ref", re: /pokedex/i },
  { label: "toolchain/ internal path", re: /\btoolchain\// },
  { label: "projects/cli internal path", re: /\bprojects\/cli\b/ },
  { label: "projects/vscode internal path", re: /\bprojects\/vscode\b/ },
  { label: "docs/COMPATIBILITY.md ref", re: /docs\/COMPATIBILITY\.md/ },
  { label: "docs/DESIGN.md ref", re: /docs\/DESIGN\.md/ },
  { label: "docs/site/ internal path", re: /\bdocs\/site\// },
  { label: "std/internal/ path", re: /\bstd\/internal\// },
  { label: "dev.tkyx ref", re: /\bdev\.tkyx\b/ },
  { label: "scripts/dev.sh ref", re: /\bscripts\/dev\.sh\b/ },
  { label: "synth_constraints cache path", re: /synth_constraints/ },
  { label: "lexer.tky internal file", re: /\blexer\.tky\b/ },
  { label: "headless_keys.tky internal file", re: /\bheadless_keys\.tky\b/ },
  { label: "focus_overlay.fsl internal file", re: /\bfocus_overlay\.fsl\b/ },
  { label: "TKY_SHARED_ internal macro", re: /\bTKY_SHARED_/ },
  { label: "CoroFrame internal struct", re: /\bCoroFrame\b/ },
  { label: "hermetic-llvm internal name", re: /\bhermetic-llvm\b/i },
];

function checkInternalNoise(label, text) {
  for (const pat of internalNoisePatterns) {
    check(!pat.re.test(text), `${label}: internal noise "${pat.label}" found`);
  }
}

const failures = [];
function check(cond, msg) {
  if (!cond) {
    failures.push(msg);
  }
}

function collectMarkdownSlugs(dirPath, rootDir = dirPath) {
  const slugs = [];
  if (!fs.existsSync(dirPath)) return slugs;
  for (const entry of fs.readdirSync(dirPath, { withFileTypes: true })) {
    const full = path.join(dirPath, entry.name);
    if (entry.isDirectory()) {
      for (const nested of collectMarkdownSlugs(full, rootDir)) slugs.push(nested);
    } else if (entry.name.endsWith(".md")) {
      const rel = path.relative(rootDir, full).split(path.sep).join("/");
      slugs.push(rel.slice(0, -3));
    }
  }
  return slugs.sort();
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

function checkRetiredSpecs(label, text) {
  for (const pat of retiredSpecPatterns) {
    check(!pat.re.test(text), `${label}: retired spec "${pat.label}" found`);
  }
  check(!text.includes(legacyWasmName), `${label}: forbidden legacy name found`);
}

const format = process.env.TKY_DOC_URL_FORMAT ?? "clean";
if (!["clean", "html", "slash"].includes(format)) {
  throw new Error("Invalid URL format: " + format);
}

const isIndexSlug = (slug) => slug === "index" || slug.endsWith("/index");
const pageFile = (slug) =>
  format === "slash" && !isIndexSlug(slug) ? `${slug}/index.html` : `${slug}.html`;
const pageUrl = (slug) => {
  if (format === "html") return pageFile(slug);
  if (slug === "index") return "./";
  if (isIndexSlug(slug)) return slug.slice(0, -5);
  return format === "slash" ? `${slug}/` : slug;
};
const fullSlug = (locale, slug) =>
  locale === "ja" ? (slug === "index" ? "ja/index" : `ja/${slug}`) : slug;

// 1. Discover EN/JA Markdown slugs and enforce 1:1 parity
const enSlugs = collectMarkdownSlugs(path.join(contentDir, "en"));
const jaSlugs = collectMarkdownSlugs(path.join(contentDir, "ja"));
check(enSlugs.length >= 40, `Expected at least 40 EN pages, found ${enSlugs.length}`);
check(jaSlugs.length >= 40, `Expected at least 40 JA pages, found ${jaSlugs.length}`);
const enSet = new Set(enSlugs);
const jaSet = new Set(jaSlugs);
for (const slug of enSlugs) {
  check(jaSet.has(slug), `EN slug missing in JA: ${slug}`);
}
for (const slug of jaSlugs) {
  check(enSet.has(slug), `JA slug missing in EN: ${slug}`);
}

const hasApiDir = fs.existsSync(apiDir) && fs.statSync(apiDir).isDirectory();
check(hasApiDir, "Missing API reference under " + apiPrefix);
for (const file of ["boot.mjs", "search.mjs", "search.wasm"]) {
  check(fs.existsSync(path.join(siteDir, "islands", file)), "Missing island asset " + file);
}

function resolveLink(base, href) {
  if (href.startsWith("/")) {
    const cleanRel = href.slice(1);
    if (!cleanRel) return path.join(siteDir, "index.html");
    const rel = cleanRel.endsWith("/")
      ? cleanRel + "index.html"
      : path.extname(cleanRel)
        ? cleanRel
        : cleanRel + ".html";
    return siteTarget(siteDir, siteDir, rel);
  }
  if (!/\.(?:css|js|mjs|json|tkyi|svg|wasm)$/.test(href)) {
    if (format === "clean") check(!href.endsWith(".html"), `Link triggers an HTML redirect: ${href}`);
    if (format === "html") check(href.endsWith(".html"), `Expected an HTML link: ${href}`);
    if (format === "slash") check(href.endsWith("/"), `Expected a directory link: ${href}`);
  }
  const rel = href.endsWith("/")
    ? href + "index.html"
    : path.extname(href)
      ? href
      : href + ".html";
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

function checkHead(page, html, assets, root, { rootAbsolute = false } = {}) {
  const prefix = rootAbsolute ? "/" : path.relative(path.dirname(path.join(siteDir, page)), root);
  const assetUrl = (url) => {
    if (rootAbsolute) return "/" + url;
    return prefix ? prefix + "/" + url : url;
  };
  const meta = html.indexOf('<meta name="color-scheme" content="light dark">');
  const preload = html.indexOf(
    `<link rel="preload" as="style" href="${assetUrl(assets["theme.css"]?.url)}">`,
  );
  const init = html.indexOf(`<script src="${assetUrl(assets["theme.js"]?.url)}"></script>`);
  const css = html.indexOf('<link rel="stylesheet"');
  check(
    meta >= 0 && meta < preload && preload < init && init < css && css < html.indexOf("</head>"),
    `${page}: expected color scheme, theme preload, synchronous script, then CSS in head`,
  );
  for (const { url } of Object.values(assets)) {
    const attr = url.endsWith(".js") ? "src" : "href";
    check(html.includes(`${attr}="${assetUrl(url)}"`), `${page}: missing ${url}`);
  }
  const base = rootAbsolute ? siteDir : path.dirname(path.join(siteDir, page));
  const assetPath = (url) => (url.startsWith("/") ? siteTarget(siteDir, siteDir, url.slice(1)) : siteTarget(siteDir, base, url));
  const mod = html.match(/data-tky-module="([^"]+)"/)?.[1];
  const boot = html.match(/<script[^>]*src="([^"]*islands\/boot\.mjs)"/)?.[1];
  check(mod && assetPath(mod) === path.join(siteDir, "islands/search.mjs"), `${page}: missing search module`);
  check(boot && assetPath(boot) === path.join(siteDir, "islands/boot.mjs"), `${page}: missing boot module`);
  check(html.includes("theme-icon-light") && html.includes("theme-icon-dark"), `${page}: missing theme labels`);
}

const guideAssets = checkAssets(siteDir, "docs");
const headersPath = path.join(siteDir, "_headers");
const headers = fs.existsSync(headersPath) ? fs.readFileSync(headersPath, "utf8") : "";
for (const route of ["/assets/*", apiPrefix + "/assets/*"]) {
  check(
    headers.includes(`${route}\n  Cache-Control: public, max-age=31536000, immutable`),
    `_headers: missing immutable cache for ${route}`,
  );
}
check(
  headers.includes("Content-Security-Policy: ") && headers.includes("'wasm-unsafe-eval'"),
  "Missing CSP for island scripts",
);
check(
  headers.includes('Speculation-Rules: "/prerender.json"') &&
    headers.includes("Content-Type: application/speculationrules+json") &&
    fs.existsSync(path.join(siteDir, "prerender.json")),
  "Missing prerender configuration",
);

const indexPath = path.join(siteDir, "search-index.json");
check(fs.existsSync(indexPath) && fs.statSync(indexPath).size > 500, "Missing or empty search-index.json");

// 2. Verify EN + JA guide pages
const pageIds = new Map();
const pageMeta = new Map();
for (const locale of ["en", "ja"]) {
  for (const slug of enSlugs) {
    const fSlug = fullSlug(locale, slug);
    const relFile = pageFile(fSlug);
    const p = path.join(siteDir, relFile);
    check(fs.existsSync(p), `Missing HTML page: ${relFile}`);
    if (!fs.existsSync(p)) continue;
    const html = fs.readFileSync(p, "utf8");
    check(html.length > 500, `HTML page too small: ${relFile} (${html.length} bytes)`);
    pageIds.set(relFile, collectIds(html));
    pageMeta.set(relFile, { locale, slug, html });
  }
}

let totalInternalLinks = 0;
for (const [pageName, { locale, slug, html }] of pageMeta.entries()) {
  const isLanding = slug === "index";
  check(html.startsWith("<!DOCTYPE html>"), `${pageName}: missing DOCTYPE`);
  check(html.includes(`<html lang="${locale}"`), `${pageName}: expected <html lang="${locale}">`);
  checkHead(pageName, html, guideAssets, siteDir);
  check(html.includes("&#39;wasm-unsafe-eval&#39;"), `${pageName}: missing Wasm CSP`);
  check(html.includes('id="theme-toggle"'), `${pageName}: missing theme toggle button`);
  check(html.includes('id="mobile-drawer"'), `${pageName}: missing mobile drawer`);
  check(html.includes("https://github.com/totto2727-org/tsukuyomi-lang"), `${pageName}: wrong or missing GitHub link`);
  check(html.includes('data-search-scope="guide"') && html.includes('data-search-scope="api"'), `${pageName}: missing unified search scope filters`);
  const altLocale = locale === "ja" ? "en" : "ja";
  check(html.includes(`hreflang="${altLocale}"`), `${pageName}: missing language switcher link to ${altLocale}`);
  if (isLanding) {
    check(html.includes('role="tablist"') && html.includes('hidden="until-found"'), `${pageName}: missing accessible landing showcase tabs`);
    check(
      html.includes('href="https://github.com/totto2727-org/tsukuyomi-benchmarks"'),
      `${pageName}: missing tsukuyomi-benchmarks GitHub link`,
    );
    check(
      html.includes("openSession") && html.includes("closed ") && !html.includes("ledger-session"),
      `${pageName}: expected updated scoped layer session example`,
    );
  } else {
    check(html.includes('class="docs-sidebar"'), `${pageName}: missing left sidebar`);
    check(html.includes("sidebar-subgroup"), `${pageName}: missing multi-level sidebar subgroup markup`);
    check(html.includes('class="docs-breadcrumbs"'), `${pageName}: missing breadcrumbs`);
    check(html.includes('class="docs-toc"'), `${pageName}: missing right TOC`);
    check(html.includes('class="docs-prev-next"'), `${pageName}: missing prev/next navigation`);
    check(html.includes('aria-current="page"'), `${pageName}: missing active page highlight`);
  }
  checkRetiredSpecs(`_site/${pageName}`, html);
  checkInternalNoise(`_site/${pageName}`, html);

  const base = path.dirname(path.join(siteDir, pageName));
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
    if (!rawPath) continue;
    const targetPath = resolveLink(base, rawPath);
    const targetPage = path.relative(siteDir, targetPath);
    check(fs.existsSync(targetPath), `${pageName}: broken internal link ${rawHref}`);
    if (anchor && pageIds.has(targetPage)) {
      const ids = pageIds.get(targetPage);
      check(ids.has(anchor), `${pageName}: broken anchor #${anchor} in ${rawPath}`);
    }
  }
}

// 3. Verify 404.html with root-absolute assets and links
const notFoundPath = path.join(siteDir, "404.html");
check(fs.existsSync(notFoundPath), "Missing 404.html for Cloudflare notFoundHandling: 404-page");
if (fs.existsSync(notFoundPath)) {
  const nfHtml = fs.readFileSync(notFoundPath, "utf8");
  checkHead("404.html", nfHtml, guideAssets, siteDir, { rootAbsolute: true });
  check(nfHtml.includes('href="/assets/'), "404.html must use root-absolute /assets/ stylesheet path");
  check(nfHtml.includes('src="/assets/'), "404.html must use root-absolute /assets/ script path");
  check(nfHtml.includes('href="/ja/"'), "404.html missing link to /ja/");
  check(nfHtml.includes(`href="${apiPrefix}/"`), `404.html missing link to ${apiPrefix}/`);
  checkRetiredSpecs("_site/404.html", nfHtml);
}

// 4. Verify the API subrouter
let apiHtmlCount = 0;
let apiSvgCount = 0;
let apiHasTraitsOrImpls = false;
let apiHasExports = false;
if (hasApiDir) {
  const apiAssets = checkAssets(apiDir, "doc");
  for (const file of ["theme.js", "theme.css"]) {
    check(apiAssets[file]?.url === guideAssets[file]?.url, "Guide and API disagree on " + file);
  }
  const apiIndexPath = path.join(apiDir, "index.html");
  const apiSearchPath = path.join(apiDir, "search-index.json");
  const apiIndex = JSON.parse(fs.readFileSync(path.join(apiDir, "index.json"), "utf8"));
  check(
    apiIndex.packages.every(
      (pkg) => !path.isAbsolute(pkg.dir) && pkg.items.every((item) => !path.isAbsolute(item.file)),
    ),
    "API source locations must be relative to the toolchain workspace",
  );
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

  const preludePage = path.join(apiDir, pageFile("std_prelude"));
  if (fs.existsSync(preludePage)) {
    const preludeHtml = fs.readFileSync(preludePage, "utf8");
    apiHasExports = preludeHtml.includes("Re-exports") || preludeHtml.includes("pub export");
  }

  if (fs.existsSync(apiSearchPath)) {
    const apiIdx = JSON.parse(fs.readFileSync(apiSearchPath, "utf8"));
    const entries = Array.isArray(apiIdx) ? apiIdx : apiIdx.entries;
    check(Array.isArray(entries) && entries.length > 0, "API search index has no entries");
    check(
      entries.some((item) => item.pkg_path === "std/content" && item.name === "markdownRouter"),
      "Missing Markdown subrouter in API search",
    );
    check(
      entries.some((item) => item.pkg_path === "std/http" && item.name === "exportStatic"),
      "Missing static exporter in API search",
    );
    for (const item of entries) {
      const [url, anchor] = item.url.split("#");
      const ids = apiIdMap.get(resolveLink(apiDir, url));
      check(ids && (!anchor || ids.has(anchor)), "Broken API search URL " + item.url);
    }
  }

  const extScriptRe = /<script\b[^>]*\bsrc="https?:\/\//i;
  const extLinkRe = /<link\b[^>]*\bhref="https?:\/\//i;
  for (const [fullPath, html] of apiHtmlMap.entries()) {
    const rel = path.relative(siteDir, fullPath);
    checkHead(rel, html, apiAssets, apiDir);
    const guide = html.match(/<a class="doc-guide doc-nav-link" href="([^"]+)"/)?.[1];
    check(
      guide && resolveLink(path.dirname(fullPath), guide) === path.join(siteDir, "index.html"),
      rel + ": incorrect guide backlink",
    );
    check(html.includes("&#39;wasm-unsafe-eval&#39;"), rel + ": missing Wasm CSP");
    check(html.includes("doc-sidebar"), `${rel}: missing doc-sidebar landmark`);
    check(html.includes("doc-main"), `${rel}: missing doc-main landmark`);
    check(html.includes("doc-toc"), `${rel}: missing doc-toc landmark`);
    check(!extScriptRe.test(html), `${rel}: external CDN script tag forbidden`);
    check(!extLinkRe.test(html), `${rel}: external CDN stylesheet/link tag forbidden`);
    if (html.includes("Traits") || html.includes("Implementations")) {
      apiHasTraitsOrImpls = true;
    }
    if (html.includes("<svg")) apiSvgCount += 1;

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
  check(apiHasExports, "Expected Re-exports / pub export entries on /api/std_prelude");
  check(apiHasTraitsOrImpls, "Expected Traits or Implementations sections in /api/");
}

// 5. CSS tokens & responsive breakpoints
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
    ".sidebar-subgroup-summary",
    ".tok-keyword",
    "forced-colors: active",
    "@media (max-width: 1080px)",
    "@media (max-width: 768px)",
    "container-type: inline-size",
  ]) {
    check(css.includes(token), `docs.css missing required token/rule: ${token}`);
  }
}

// 6. Unified search index covers EN guides, JA guides, and /api/ symbols
if (fs.existsSync(indexPath)) {
  const parsed = JSON.parse(fs.readFileSync(indexPath, "utf8"));
  check(Array.isArray(parsed), "search-index.json must be a JSON array");
  const enItems = parsed.filter((item) => item.lang === "en");
  const jaItems = parsed.filter((item) => item.lang === "ja");
  const apiItems = parsed.filter((item) => item.lang === "api");
  check(enItems.length === enSlugs.length, `search-index.json EN count mismatch: ${enItems.length} != ${enSlugs.length}`);
  check(jaItems.length === jaSlugs.length, `search-index.json JA count mismatch: ${jaItems.length} != ${jaSlugs.length}`);
  check(apiItems.length > 0, "search-index.json missing API entries");
  for (const item of enItems.concat(jaItems)) {
    check(item.name && item.description && item.section && Array.isArray(item.headings), `Incomplete guide search metadata for ${item.slug}`);
    check(!Object.hasOwn(item, "body"), `Unexpected guide body in search index for ${item.slug}`);
    const expectedUrl = pageUrl(fullSlug(item.lang, item.slug));
    const normalizedExpected = expectedUrl === "./" ? "" : expectedUrl;
    check(item.url === normalizedExpected, `Wrong guide search URL ${item.url} (expected ${normalizedExpected})`);
  }
}

// 6.5. Verify every <a> tag across all generated HTML pages has a non-empty href
const allHtmlFiles = collectHtmlFiles(siteDir);
let totalAnchors = 0;
let missingHrefCount = 0;
const anchorTagRegex = /<a(?:\s[^>]*)?>/gi;
const nonEmptyHrefRegex = /\bhref="[^"]+"/i;
for (const htmlFile of allHtmlFiles) {
  const rel = path.relative(siteDir, htmlFile);
  const html = fs.readFileSync(htmlFile, "utf8");
  let am;
  while ((am = anchorTagRegex.exec(html)) !== null) {
    totalAnchors += 1;
    const tag = am[0];
    if (!nonEmptyHrefRegex.test(tag)) {
      missingHrefCount += 1;
      check(false, `${rel}: <a> tag missing non-empty href: ${tag}`);
    }
  }
}
check(totalAnchors > 0, "Expected at least one <a> tag in _site/");

// 7. Markdown source & hygiene checks
const allowToken = "all" + "ow(";
const immutRegex = new RegExp("\\bread" + "only\\b|\\bRead" + "only\\w*");
const layerMergeRegex = new RegExp("Layer\\." + "merge(?:All)?\\b");
const htmlSinkRegex = new RegExp("inner" + "HTML|outer" + "HTML|document\\.wr" + "ite");
const heredocToken = "<" + "<";

for (const locale of ["en", "ja"]) {
  for (const slug of enSlugs) {
    const mdPath = path.join(contentDir, locale, slug + ".md");
    const md = fs.readFileSync(mdPath, "utf8");
    check(!md.includes(allowToken), `content/${locale}/${slug}.md: forbidden ${allowToken} found`);
    checkRetiredSpecs(`content/${locale}/${slug}.md`, md);
    checkInternalNoise(`content/${locale}/${slug}.md`, md);
  }
}

const readmePath = path.resolve(scriptDir, "../../README.md");
if (fs.existsSync(readmePath)) {
  const readme = fs.readFileSync(readmePath, "utf8");
  checkRetiredSpecs("README.md", readme);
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

console.log(
  `PASS: ${enSlugs.length} EN + ${jaSlugs.length} JA pages + 404.html, ${totalInternalLinks} internal links/anchors verified, ${totalAnchors} <a> tags checked (${missingHrefCount} missing href), API verified (${apiHtmlCount} HTML pages, ${apiSvgCount} pages with inline SVG, Re-exports=${apiHasExports}, Traits/Impls=${apiHasTraitsOrImpls}), unified search/CSP/retired-spec checks green.`,
);
