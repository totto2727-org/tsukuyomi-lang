use std::cell::RefCell;
use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use serde::Serialize;
use tree_sitter_highlight::{HighlightConfiguration, HighlightEvent, Highlighter};

const MAX_LANGUAGE_BYTES: usize = 64;
const MAX_SOURCE_BYTES: usize = 1024 * 1024;
const MAX_SPANS: usize = 65_536;
const MAX_SCOPE_DEPTH: usize = 64;
const MAX_INJECTIONS: usize = 128;
const MAX_EVENTS: usize = 512_000;
const MAX_JSON_BYTES: usize = 8 * 1024 * 1024;
const MAX_HIGHLIGHT_DURATION: Duration = Duration::from_secs(2);

thread_local! {
    static LAST_JSON: RefCell<CString> = RefCell::new(CString::default());
    static HIGHLIGHTER: RefCell<Highlighter> = RefCell::new(Highlighter::new());
}

const HIGHLIGHT_NAMES: &[&str] = &[
    "attribute",
    "boolean",
    "comment",
    "comment.documentation",
    "constant",
    "constant.builtin",
    "constructor",
    "embedded",
    "escape",
    "function",
    "function.builtin",
    "function.macro",
    "function.method",
    "keyword",
    "label",
    "markup.bold",
    "markup.heading",
    "markup.italic",
    "markup.link",
    "markup.link.label",
    "markup.link.url",
    "markup.list",
    "markup.quote",
    "markup.raw",
    "module",
    "number",
    "operator",
    "property",
    "punctuation",
    "punctuation.bracket",
    "punctuation.delimiter",
    "punctuation.special",
    "string",
    "string.escape",
    "string.special",
    "tag",
    "type",
    "type.builtin",
    "variable",
    "variable.builtin",
    "variable.parameter",
];

const CANONICAL_LANGUAGES: &[&str] = &[
    "bash",
    "css",
    "html",
    "javascript",
    "json",
    "markdown",
    "rust",
    "sql",
    "toml",
    "tsx",
    "typescript",
    "yaml",
    "zig",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LanguageId {
    Bash,
    Css,
    Html,
    JavaScript,
    Json,
    Markdown,
    MarkdownInline,
    Rust,
    Sql,
    Toml,
    Tsx,
    TypeScript,
    Yaml,
    Zig,
}

impl LanguageId {
    fn canonical(self) -> &'static str {
        match self {
            LanguageId::Bash => "bash",
            LanguageId::Css => "css",
            LanguageId::Html => "html",
            LanguageId::JavaScript => "javascript",
            LanguageId::Json => "json",
            LanguageId::Markdown => "markdown",
            LanguageId::MarkdownInline => "markdown_inline",
            LanguageId::Rust => "rust",
            LanguageId::Sql => "sql",
            LanguageId::Toml => "toml",
            LanguageId::Tsx => "tsx",
            LanguageId::TypeScript => "typescript",
            LanguageId::Yaml => "yaml",
            LanguageId::Zig => "zig",
        }
    }

    fn from_alias(raw: &str) -> Option<LanguageId> {
        let lower = raw.trim().to_ascii_lowercase();
        match lower.as_str() {
            "bash" | "sh" | "zsh" | "shell" | "shellscript" => Some(LanguageId::Bash),
            "css" | "scss" => Some(LanguageId::Css),
            "html" | "htm" | "xhtml" => Some(LanguageId::Html),
            "javascript" | "js" | "mjs" | "cjs" | "jsx" => Some(LanguageId::JavaScript),
            "json" | "jsonc" => Some(LanguageId::Json),
            "markdown" | "md" => Some(LanguageId::Markdown),
            "markdown_inline" | "markdown-inline" => Some(LanguageId::MarkdownInline),
            "rust" | "rs" => Some(LanguageId::Rust),
            "sql" | "pgsql" | "postgres" | "postgresql" | "sqlite" => Some(LanguageId::Sql),
            "toml" => Some(LanguageId::Toml),
            "tsx" => Some(LanguageId::Tsx),
            "typescript" | "ts" | "mts" | "cts" => Some(LanguageId::TypeScript),
            "yaml" | "yml" => Some(LanguageId::Yaml),
            "zig" => Some(LanguageId::Zig),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Span {
    start: usize,
    end: usize,
    scope: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HighlightError {
    UnsupportedLanguage(String),
    InvalidInput(String),
    ParseFailed(String),
}

impl HighlightError {
    fn kind(&self) -> &'static str {
        match self {
            HighlightError::UnsupportedLanguage(_) => "unsupported_language",
            HighlightError::InvalidInput(_) => "invalid_input",
            HighlightError::ParseFailed(_) => "parse_failed",
        }
    }

    fn message(&self) -> &str {
        match self {
            HighlightError::UnsupportedLanguage(m)
            | HighlightError::InvalidInput(m)
            | HighlightError::ParseFailed(m) => m,
        }
    }
}

#[derive(Serialize)]
struct HighlightOkResponse<'a> {
    ok: bool,
    language: &'a str,
    spans: &'a [Span],
}

#[derive(Serialize)]
struct ErrorResponse<'a> {
    ok: bool,
    kind: &'a str,
    message: &'a str,
}

#[derive(Serialize)]
struct LanguagesResponse {
    ok: bool,
    languages: &'static [&'static str],
}

fn build_config(
    language: tree_sitter::Language,
    name: &'static str,
    highlights: &str,
    injections: &str,
    locals: &str,
) -> Result<HighlightConfiguration, String> {
    let mut cfg = HighlightConfiguration::new(language, name, highlights, injections, locals)
        .map_err(|e| format!("failed to load {name} highlight query: {e}"))?;
    cfg.configure(HIGHLIGHT_NAMES);
    Ok(cfg)
}

fn config_for(id: LanguageId) -> Result<&'static HighlightConfiguration, String> {
    match id {
        LanguageId::Bash => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                build_config(
                    tree_sitter_bash::LANGUAGE.into(),
                    "bash",
                    tree_sitter_bash::HIGHLIGHT_QUERY,
                    "",
                    "",
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::Css => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                build_config(
                    tree_sitter_css::LANGUAGE.into(),
                    "css",
                    tree_sitter_css::HIGHLIGHTS_QUERY,
                    "",
                    "",
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::Html => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                build_config(
                    tree_sitter_html::LANGUAGE.into(),
                    "html",
                    tree_sitter_html::HIGHLIGHTS_QUERY,
                    tree_sitter_html::INJECTIONS_QUERY,
                    "",
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::JavaScript => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                let mut highlights = String::from(tree_sitter_javascript::HIGHLIGHT_QUERY);
                highlights.push('\n');
                highlights.push_str(tree_sitter_javascript::JSX_HIGHLIGHT_QUERY);
                build_config(
                    tree_sitter_javascript::LANGUAGE.into(),
                    "javascript",
                    &highlights,
                    tree_sitter_javascript::INJECTIONS_QUERY,
                    tree_sitter_javascript::LOCALS_QUERY,
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::Json => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                build_config(
                    tree_sitter_json::LANGUAGE.into(),
                    "json",
                    tree_sitter_json::HIGHLIGHTS_QUERY,
                    "",
                    "",
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::Markdown => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                build_config(
                    tree_sitter_md::LANGUAGE.into(),
                    "markdown",
                    tree_sitter_md::HIGHLIGHT_QUERY_BLOCK,
                    tree_sitter_md::INJECTION_QUERY_BLOCK,
                    "",
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::MarkdownInline => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                build_config(
                    tree_sitter_md::INLINE_LANGUAGE.into(),
                    "markdown_inline",
                    tree_sitter_md::HIGHLIGHT_QUERY_INLINE,
                    tree_sitter_md::INJECTION_QUERY_INLINE,
                    "",
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::Rust => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                build_config(
                    tree_sitter_rust::LANGUAGE.into(),
                    "rust",
                    tree_sitter_rust::HIGHLIGHTS_QUERY,
                    tree_sitter_rust::INJECTIONS_QUERY,
                    "",
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::Sql => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                build_config(
                    tree_sitter_sequel::LANGUAGE.into(),
                    "sql",
                    tree_sitter_sequel::HIGHLIGHTS_QUERY,
                    "",
                    "",
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::Toml => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                build_config(
                    tree_sitter_toml_ng::LANGUAGE.into(),
                    "toml",
                    tree_sitter_toml_ng::HIGHLIGHTS_QUERY,
                    "",
                    "",
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::Tsx => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                let mut highlights = String::from(tree_sitter_javascript::HIGHLIGHT_QUERY);
                highlights.push('\n');
                highlights.push_str(tree_sitter_javascript::JSX_HIGHLIGHT_QUERY);
                highlights.push('\n');
                highlights.push_str(tree_sitter_typescript::HIGHLIGHTS_QUERY);
                build_config(
                    tree_sitter_typescript::LANGUAGE_TSX.into(),
                    "tsx",
                    &highlights,
                    "",
                    tree_sitter_typescript::LOCALS_QUERY,
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::TypeScript => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                let mut highlights = String::from(tree_sitter_javascript::HIGHLIGHT_QUERY);
                highlights.push('\n');
                highlights.push_str(tree_sitter_typescript::HIGHLIGHTS_QUERY);
                build_config(
                    tree_sitter_typescript::LANGUAGE_TYPESCRIPT.into(),
                    "typescript",
                    &highlights,
                    "",
                    tree_sitter_typescript::LOCALS_QUERY,
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::Yaml => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                build_config(
                    tree_sitter_yaml::LANGUAGE.into(),
                    "yaml",
                    tree_sitter_yaml::HIGHLIGHTS_QUERY,
                    "",
                    "",
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
        LanguageId::Zig => {
            static CFG: OnceLock<Result<HighlightConfiguration, String>> = OnceLock::new();
            CFG.get_or_init(|| {
                build_config(
                    tree_sitter_zig::LANGUAGE.into(),
                    "zig",
                    tree_sitter_zig::HIGHLIGHTS_QUERY,
                    tree_sitter_zig::INJECTIONS_QUERY,
                    "",
                )
            })
            .as_ref()
            .map_err(Clone::clone)
        }
    }
}

pub fn supported_languages() -> &'static [&'static str] {
    CANONICAL_LANGUAGES
}

pub fn highlight_source(
    language: &str,
    source: &str,
) -> Result<(&'static str, Vec<Span>), HighlightError> {
    if language.len() > MAX_LANGUAGE_BYTES {
        return Err(HighlightError::InvalidInput(format!(
            "language exceeds {MAX_LANGUAGE_BYTES} bytes"
        )));
    }
    if source.len() > MAX_SOURCE_BYTES {
        return Err(HighlightError::InvalidInput(format!(
            "source exceeds {MAX_SOURCE_BYTES} bytes"
        )));
    }
    let id = LanguageId::from_alias(language)
        .filter(|lang| *lang != LanguageId::MarkdownInline)
        .ok_or_else(|| {
            HighlightError::UnsupportedLanguage(format!(
                "unsupported highlight language: {language}"
            ))
        })?;
    if source.is_empty() {
        return Ok((id.canonical(), Vec::new()));
    }
    let config = config_for(id).map_err(HighlightError::ParseFailed)?;
    let bytes = source.as_bytes();
    let src_len = bytes.len();
    let cancel_flag = AtomicUsize::new(0);
    let deadline = Instant::now() + MAX_HIGHLIGHT_DURATION;
    let mut injection_count: usize = 0;
    let spans = HIGHLIGHTER.with(|cell| {
        let mut highlighter = cell.borrow_mut();
        let events = highlighter
            .highlight(config, bytes, None, Some(&cancel_flag), |injected_name| {
                let inj_id = LanguageId::from_alias(injected_name)?;
                if inj_id == id {
                    return None;
                }
                if injection_count >= MAX_INJECTIONS || Instant::now() >= deadline {
                    cancel_flag.store(1, Ordering::Relaxed);
                    return None;
                }
                injection_count += 1;
                config_for(inj_id).ok()
            })
            .map_err(|e| HighlightError::ParseFailed(format!("highlight failed: {e}")))?;
        let mut scope_stack: Vec<&'static str> = Vec::new();
        let mut out: Vec<Span> = Vec::new();
        let mut last_end: usize = 0;
        let mut events_seen: usize = 0;
        for event in events {
            events_seen += 1;
            if events_seen > MAX_EVENTS {
                cancel_flag.store(1, Ordering::Relaxed);
                return Err(HighlightError::ParseFailed(format!(
                    "highlight event count exceeded {MAX_EVENTS}"
                )));
            }
            if events_seen.is_multiple_of(256) && Instant::now() >= deadline {
                cancel_flag.store(1, Ordering::Relaxed);
                return Err(HighlightError::ParseFailed(
                    "highlight time budget exceeded".to_string(),
                ));
            }
            match event
                .map_err(|e| HighlightError::ParseFailed(format!("highlight event failed: {e}")))?
            {
                HighlightEvent::HighlightStart(h) => {
                    if scope_stack.len() >= MAX_SCOPE_DEPTH {
                        return Err(HighlightError::ParseFailed(format!(
                            "highlight scope depth exceeded {MAX_SCOPE_DEPTH}"
                        )));
                    }
                    let scope = HIGHLIGHT_NAMES.get(h.0).copied().unwrap_or("plain");
                    scope_stack.push(scope);
                }
                HighlightEvent::HighlightEnd => {
                    let _ = scope_stack.pop();
                }
                HighlightEvent::Source { start, end } => {
                    let Some(&scope) = scope_stack.last() else {
                        continue;
                    };
                    if start >= end || end > src_len || start < last_end {
                        continue;
                    }
                    if !source.is_char_boundary(start) || !source.is_char_boundary(end) {
                        continue;
                    }
                    if out.len() >= MAX_SPANS {
                        return Err(HighlightError::ParseFailed(format!(
                            "highlight span count exceeded {MAX_SPANS}"
                        )));
                    }
                    out.push(Span { start, end, scope });
                    last_end = end;
                }
            }
        }
        Ok(out)
    })?;
    Ok((id.canonical(), spans))
}

fn serialize_json<T: Serialize>(value: &T) -> String {
    serde_json::to_string(value).unwrap_or_else(|_| {
        r#"{"ok":false,"kind":"parse_failed","message":"highlight JSON serialization failed"}"#
            .to_string()
    })
}

fn store_json(json: String) -> *const c_char {
    let cstr = CString::new(json).unwrap_or_default();
    LAST_JSON.with(|slot| {
        let mut buf = slot.borrow_mut();
        *buf = cstr;
        buf.as_ptr()
    })
}

fn error_json(err: &HighlightError) -> String {
    serialize_json(&ErrorResponse {
        ok: false,
        kind: err.kind(),
        message: err.message(),
    })
}

/// # Safety
/// `language_ptr` and `source_ptr` must either be null or point to valid NUL-terminated C strings.
/// Invalid UTF-8 or null pointers return a structured JSON error envelope.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_treesitter_highlight(
    language_ptr: *const c_char,
    source_ptr: *const c_char,
) -> *const c_char {
    let outcome = catch_unwind(AssertUnwindSafe(|| {
        if language_ptr.is_null() {
            return error_json(&HighlightError::InvalidInput(
                "language pointer is null".to_string(),
            ));
        }
        if source_ptr.is_null() {
            return error_json(&HighlightError::InvalidInput(
                "source pointer is null".to_string(),
            ));
        }
        let language = match unsafe { CStr::from_ptr(language_ptr) }.to_str() {
            Ok(s) => s,
            Err(e) => {
                return error_json(&HighlightError::InvalidInput(format!(
                    "language is not valid UTF-8: {e}"
                )));
            }
        };
        let source = match unsafe { CStr::from_ptr(source_ptr) }.to_str() {
            Ok(s) => s,
            Err(e) => {
                return error_json(&HighlightError::InvalidInput(format!(
                    "source is not valid UTF-8: {e}"
                )));
            }
        };
        match highlight_source(language, source) {
            Ok((canonical, spans)) => {
                let json = serialize_json(&HighlightOkResponse {
                    ok: true,
                    language: canonical,
                    spans: &spans,
                });
                if json.len() > MAX_JSON_BYTES {
                    error_json(&HighlightError::ParseFailed(format!(
                        "highlight JSON output exceeded {MAX_JSON_BYTES} bytes"
                    )))
                } else {
                    json
                }
            }
            Err(err) => error_json(&err),
        }
    }));
    let json = outcome.unwrap_or_else(|_| {
        error_json(&HighlightError::ParseFailed(
            "highlight bridge panicked".to_string(),
        ))
    });
    store_json(json)
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_treesitter_languages() -> *const c_char {
    let outcome = catch_unwind(AssertUnwindSafe(|| {
        serialize_json(&LanguagesResponse {
            ok: true,
            languages: supported_languages(),
        })
    }));
    let json = outcome.unwrap_or_else(|_| {
        error_json(&HighlightError::ParseFailed(
            "languages query panicked".to_string(),
        ))
    });
    store_json(json)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse_envelope(ptr: *const c_char) -> serde_json::Value {
        assert!(!ptr.is_null());
        let raw = unsafe { CStr::from_ptr(ptr) }.to_str().expect("utf8 json");
        serde_json::from_str(raw).expect("valid json")
    }

    #[test]
    fn highlights_every_supported_language() {
        let samples: &[(&str, &str)] = &[
            ("bash", "echo \"hello\" # greet\n"),
            ("css", "body { color: #ff00aa; }\n"),
            (
                "html",
                "<div class=\"x\"><style>p { color: red; }</style>hi</div>\n",
            ),
            ("javascript", "const x = 42; // js\n"),
            ("json", "{\"key\": [1, true, null]}\n"),
            ("markdown", "# Title\n\nSome **bold** `code`.\n"),
            ("rust", "pub fn add(a: i32, b: i32) -> i32 { a + b }\n"),
            ("sql", "SELECT id, name FROM users WHERE active = TRUE;\n"),
            ("toml", "[pkg]\nname = \"demo\"\ncount = 3\n"),
            ("tsx", "export const View = () => <div id=\"a\">ok</div>;\n"),
            (
                "typescript",
                "export interface Item { id: number; name: string; }\n",
            ),
            ("yaml", "name: demo\nenabled: true\ncount: 7\n"),
            ("zig", "pub fn main() void { const x: u32 = 1; _ = x; }\n"),
        ];
        for &(lang, src) in samples {
            let (canonical, spans) = highlight_source(lang, src)
                .unwrap_or_else(|e| panic!("failed to highlight {lang}: {e:?}"));
            assert_eq!(canonical, lang);
            assert!(!spans.is_empty(), "expected spans for {lang}");
            let mut prev_end = 0;
            for span in spans {
                assert!(span.start < span.end, "invalid span for {lang}: {span:?}");
                assert!(span.start >= prev_end, "overlapping span for {lang}");
                assert!(span.end <= src.len(), "oob span for {lang}");
                assert!(src.is_char_boundary(span.start));
                assert!(src.is_char_boundary(span.end));
                prev_end = span.end;
            }
        }
    }

    #[test]
    fn resolves_aliases_and_empty_source() {
        let (canonical, spans) = highlight_source("RS", "").expect("empty rust");
        assert_eq!(canonical, "rust");
        assert!(spans.is_empty());
        let (canonical_md, _) = highlight_source("md", "# 見出し").expect("md alias");
        assert_eq!(canonical_md, "markdown");
        let (canonical_sh, _) = highlight_source("zsh", "ls -la").expect("zsh alias");
        assert_eq!(canonical_sh, "bash");
        let (canonical_yml, _) = highlight_source("yml", "a: 1").expect("yml alias");
        assert_eq!(canonical_yml, "yaml");
    }

    #[test]
    fn preserves_utf8_multibyte_boundaries() {
        let src = "let msg = \"日本語😀テスト\"; // コメント";
        let (canonical, spans) = highlight_source("rust", src).expect("utf8 rust");
        assert_eq!(canonical, "rust");
        assert!(spans.iter().any(|s| s.scope == "keyword"));
        assert!(spans.iter().any(|s| s.scope == "string"));
        assert!(spans.iter().any(|s| s.scope == "comment"));
        for span in &spans {
            assert!(src.is_char_boundary(span.start));
            assert!(src.is_char_boundary(span.end));
            let slice = &src[span.start..span.end];
            assert!(!slice.is_empty());
        }
    }

    #[test]
    fn unsupported_language_and_invalid_ffi_inputs() {
        assert!(matches!(
            highlight_source("brainfuck", "+++"),
            Err(HighlightError::UnsupportedLanguage(_))
        ));
        assert!(matches!(
            highlight_source("markdown_inline", "*hi*"),
            Err(HighlightError::UnsupportedLanguage(_))
        ));

        let null_lang = unsafe { tky_treesitter_highlight(std::ptr::null(), c"x".as_ptr()) };
        let parsed = parse_envelope(null_lang);
        assert_eq!(parsed["ok"], false);
        assert_eq!(parsed["kind"], "invalid_input");

        let null_src = unsafe { tky_treesitter_highlight(c"rust".as_ptr(), std::ptr::null()) };
        let parsed = parse_envelope(null_src);
        assert_eq!(parsed["ok"], false);
        assert_eq!(parsed["kind"], "invalid_input");

        let bad_utf8 = unsafe { tky_treesitter_highlight(c"rust".as_ptr(), c"\xff".as_ptr()) };
        let parsed = parse_envelope(bad_utf8);
        assert_eq!(parsed["ok"], false);
        assert_eq!(parsed["kind"], "invalid_input");

        let unknown = unsafe { tky_treesitter_highlight(c"unknown-lang".as_ptr(), c"x".as_ptr()) };
        let parsed = parse_envelope(unknown);
        assert_eq!(parsed["ok"], false);
        assert_eq!(parsed["kind"], "unsupported_language");
    }

    #[test]
    fn thread_local_buffer_is_isolated() {
        let first = unsafe { tky_treesitter_highlight(c"rust".as_ptr(), c"fn a() {}".as_ptr()) };
        LAST_JSON.with(|slot| assert_eq!(slot.borrow().as_ptr(), first));
        std::thread::spawn(|| {
            let other = unsafe { tky_treesitter_highlight(c"nope".as_ptr(), c"x".as_ptr()) };
            let parsed = parse_envelope(other);
            assert_eq!(parsed["ok"], false);
        })
        .join()
        .expect("worker thread");
        let parsed_first = parse_envelope(first);
        assert_eq!(parsed_first["ok"], true);
        assert_eq!(parsed_first["language"], "rust");
    }

    #[test]
    fn languages_envelope_lists_all_canonical_names() {
        let parsed = parse_envelope(tky_treesitter_languages());
        assert_eq!(parsed["ok"], true);
        let arr = parsed["languages"].as_array().expect("languages array");
        assert_eq!(arr.len(), CANONICAL_LANGUAGES.len());
    }

    #[test]
    fn typescript_and_tsx_include_base_js_and_jsx_scopes() {
        let (_, ts_spans) = highlight_source(
            "typescript",
            "export const msg: string = \"hi\"; // note\ninterface Item { id: number }\n",
        )
        .expect("typescript highlight");
        assert!(ts_spans.iter().any(|s| s.scope == "keyword"));
        assert!(ts_spans.iter().any(|s| s.scope.starts_with("type")));
        assert!(ts_spans.iter().any(|s| s.scope == "string"));
        assert!(ts_spans.iter().any(|s| s.scope == "comment"));

        let (_, tsx_spans) = highlight_source(
            "tsx",
            "export const View = () => <div id=\"root\">ok</div>;\n",
        )
        .expect("tsx highlight");
        assert!(tsx_spans.iter().any(|s| s.scope == "tag"));
        assert!(tsx_spans.iter().any(|s| s.scope == "keyword"));
        assert!(tsx_spans.iter().any(|s| s.scope == "string"));
    }

    #[test]
    fn enforces_input_and_injection_limits() {
        let long_lang = "r".repeat(MAX_LANGUAGE_BYTES + 1);
        assert!(matches!(
            highlight_source(&long_lang, "fn a() {}"),
            Err(HighlightError::InvalidInput(_))
        ));

        let long_src = "a".repeat(MAX_SOURCE_BYTES + 1);
        assert!(matches!(
            highlight_source("rust", &long_src),
            Err(HighlightError::InvalidInput(_))
        ));

        // Self-recursive markdown fenced block does not recurse into markdown infinitely.
        let mut nested = String::new();
        for _ in 0..40 {
            nested.push_str("```markdown\n");
        }
        nested.push_str("# hi\n");
        for _ in 0..40 {
            nested.push_str("```\n");
        }
        let (lang, _spans) = highlight_source("markdown", &nested).expect("bounded markdown");
        assert_eq!(lang, "markdown");
    }
}
