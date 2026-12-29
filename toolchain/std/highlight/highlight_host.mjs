// Target wasm-jspi host module for std/highlight (`tky_highlight`).
// Delegates lazily to official `web-tree-sitter` with on-demand `.wasm` grammar loading,
// or to `globalThis.__tkyHighlightHost` when overridden by the embedding host.

const ALIASES = {
  bash: 'bash',
  sh: 'bash',
  zsh: 'bash',
  shell: 'bash',
  shellscript: 'bash',
  css: 'css',
  scss: 'css',
  html: 'html',
  htm: 'html',
  xhtml: 'html',
  javascript: 'javascript',
  js: 'javascript',
  mjs: 'javascript',
  cjs: 'javascript',
  jsx: 'javascript',
  json: 'json',
  jsonc: 'json',
  markdown: 'markdown',
  md: 'markdown',
  rust: 'rust',
  rs: 'rust',
  sql: 'sql',
  pgsql: 'sql',
  postgres: 'sql',
  postgresql: 'sql',
  sqlite: 'sql',
  toml: 'toml',
  tsx: 'tsx',
  typescript: 'typescript',
  ts: 'typescript',
  mts: 'typescript',
  cts: 'typescript',
  yaml: 'yaml',
  yml: 'yaml',
  zig: 'zig',
}

function normalizeLanguage(raw) {
  return String(raw ?? '').trim().toLowerCase()
}

function canonicalLanguage(raw) {
  const key = normalizeLanguage(raw)
  return ALIASES[key] ?? null
}

function errorEnvelope(kind, message) {
  return JSON.stringify({ ok: false, kind, message: String(message ?? kind) })
}

export function createJsHost(host) {
  let parserInitPromise = null
  const languageCache = new Map()
  const encoder = new TextEncoder()

  function getConfig() {
    const cfg = globalThis.__tkyTreeSitterConfig
    return cfg && typeof cfg === 'object' ? cfg : null
  }

  async function ensureWebTreeSitter(cfg) {
    if (!parserInitPromise) {
      parserInitPromise = (async () => {
        const mod = cfg.module ?? (await import('web-tree-sitter'))
        const ParserCtor = mod.Parser ?? mod.default?.Parser ?? mod.default
        const LanguageCtor = mod.Language ?? mod.default?.Language ?? ParserCtor?.Language
        const QueryCtor = mod.Query ?? mod.default?.Query
        if (typeof ParserCtor !== 'function' || typeof ParserCtor.init !== 'function') {
          throw new Error('web-tree-sitter module does not expose Parser.init')
        }
        await ParserCtor.init(cfg.initOptions)
        return { ParserCtor, LanguageCtor, QueryCtor }
      })()
    }
    return await parserInitPromise
  }

  async function loadGrammar(cfg, canonical) {
    if (languageCache.has(canonical)) return languageCache.get(canonical)
    const { LanguageCtor, QueryCtor } = await ensureWebTreeSitter(cfg)
    let source = null
    if (typeof cfg.loadLanguageWasm === 'function') {
      source = await cfg.loadLanguageWasm(canonical)
    } else if (cfg.grammarUrls && typeof cfg.grammarUrls[canonical] === 'string') {
      source = cfg.grammarUrls[canonical]
    }
    if (!source) return null
    const language = await LanguageCtor.load(source)
    const querySrc = cfg.highlightQueries ? cfg.highlightQueries[canonical] : null
    const query = querySrc && typeof QueryCtor === 'function' ? new QueryCtor(language, querySrc) : null
    const entry = { language, query }
    languageCache.set(canonical, entry)
    return entry
  }

  const DEFAULT_MAX_SOURCE_BYTES = 524288
  const DEFAULT_TIMEOUT_MICROS = 250000
  const DEFAULT_MATCH_LIMIT = 4096
  const DEFAULT_MAX_START_DEPTH = 64
  const DEFAULT_MAX_SPANS = 65536

  function boundedLimit(val, fallback, ceiling) {
    if (typeof val !== 'number' || !Number.isFinite(val) || val <= 0) return fallback
    return Math.min(Math.floor(val), ceiling)
  }

  function capturesToSpans(maxLen, captures, maxSpans) {
    const raw = []
    for (const capture of captures) {
      if (raw.length >= maxSpans) break
      const node = capture.node
      if (!node || typeof node.startIndex !== 'number' || typeof node.endIndex !== 'number') continue
      if (node.startIndex < 0 || node.startIndex >= node.endIndex || node.endIndex > maxLen) continue
      const scope = String(capture.name ?? '').trim()
      if (!scope) continue
      raw.push({ start: node.startIndex, end: node.endIndex, scope })
    }
    raw.sort((a, b) => a.start - b.start || a.end - b.end)
    const out = []
    let lastEnd = 0
    for (const span of raw) {
      if (span.start < lastEnd) continue
      out.push(span)
      lastEnd = span.end
    }
    return out
  }

  async function runHighlight(rawLang, src) {
    if (typeof globalThis.__tkyHighlightHost === 'function') {
      const custom = await globalThis.__tkyHighlightHost(rawLang, src)
      if (typeof custom === 'string') return custom
      if (custom && typeof custom === 'object') return JSON.stringify(custom)
      return errorEnvelope('parse_failed', 'invalid response from __tkyHighlightHost')
    }
    const canonical = canonicalLanguage(rawLang)
    if (!canonical) {
      return errorEnvelope('unsupported_language', `unsupported highlight language: ${rawLang}`)
    }
    if (src.length === 0) {
      return JSON.stringify({ ok: true, language: canonical, spans: [] })
    }
    const cfg = getConfig()
    if (!cfg) {
      return errorEnvelope(
        'host_unavailable',
        'web-tree-sitter is not configured (set globalThis.__tkyTreeSitterConfig or __tkyHighlightHost)',
      )
    }
    const maxSourceBytes = boundedLimit(cfg.maxSourceBytes, DEFAULT_MAX_SOURCE_BYTES, DEFAULT_MAX_SOURCE_BYTES)
    const srcByteLen = encoder.encode(src).byteLength
    if (srcByteLen > maxSourceBytes) {
      return errorEnvelope('invalid_input', `highlight source exceeds ${maxSourceBytes} bytes`)
    }
    const timeoutMicros = boundedLimit(cfg.timeoutMicros, DEFAULT_TIMEOUT_MICROS, DEFAULT_TIMEOUT_MICROS)
    const matchLimit = boundedLimit(cfg.matchLimit, DEFAULT_MATCH_LIMIT, DEFAULT_MATCH_LIMIT)
    const maxStartDepth = boundedLimit(cfg.maxStartDepth, DEFAULT_MAX_START_DEPTH, DEFAULT_MAX_START_DEPTH)
    const maxSpans = boundedLimit(cfg.maxSpans, DEFAULT_MAX_SPANS, DEFAULT_MAX_SPANS)
    try {
      const { ParserCtor } = await ensureWebTreeSitter(cfg)
      const grammar = await loadGrammar(cfg, canonical)
      if (!grammar) {
        return errorEnvelope('unsupported_language', `no web-tree-sitter grammar loaded for ${canonical}`)
      }
      const parser = new ParserCtor()
      let tree = null
      try {
        parser.setLanguage(grammar.language)
        if (typeof parser.setTimeoutMicros === 'function') parser.setTimeoutMicros(timeoutMicros)
        tree = parser.parse(src)
        if (!tree) {
          return errorEnvelope('parse_failed', 'tree-sitter parse timed out or failed')
        }
        const captures = grammar.query ? grammar.query.captures(tree.rootNode, { matchLimit, maxStartDepth }) : []
        return JSON.stringify({ ok: true, language: canonical, spans: capturesToSpans(srcByteLen, captures, maxSpans) })
      } finally {
        if (tree && typeof tree.delete === 'function') tree.delete()
        if (typeof parser.delete === 'function') parser.delete()
      }
    } catch (err) {
      return errorEnvelope('parse_failed', err instanceof Error ? err.message : String(err))
    }
  }

  async function runLanguages() {
    if (typeof globalThis.__tkyHighlightLanguages === 'function') {
      const custom = await globalThis.__tkyHighlightLanguages()
      if (Array.isArray(custom)) return JSON.stringify({ ok: true, languages: custom })
    }
    const cfg = getConfig()
    if (cfg && Array.isArray(cfg.languages)) {
      return JSON.stringify({ ok: true, languages: cfg.languages })
    }
    if (cfg && cfg.grammarUrls && typeof cfg.grammarUrls === 'object') {
      return JSON.stringify({ ok: true, languages: Object.keys(cfg.grammarUrls).sort() })
    }
    return JSON.stringify({ ok: true, languages: [] })
  }

  return {
    highlight: new WebAssembly.Suspending(async (_ctx, langPtr, srcPtr) => {
      const lang = host.readString(langPtr)
      const src = host.readString(srcPtr)
      const res = await runHighlight(lang, src)
      return host.allocString(res)
    }),
    languages: new WebAssembly.Suspending(async (_ctx, _unused) => {
      const res = await runLanguages()
      return host.allocString(res)
    }),
  }
}
