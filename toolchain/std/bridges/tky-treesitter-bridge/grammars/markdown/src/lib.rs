//! Markdown block and inline grammars share this object.
//! Anchoring `tky_ts_anchor_markdown` also defines `tky_ts_anchor_markdown_inline`.

#[repr(C)]
struct TkyTsGrammar {
    lang: unsafe extern "C" fn() -> *const (),
    name: *const u8,
    name_len: usize,
    highlights: *const u8,
    highlights_len: usize,
    injections: *const u8,
    injections_len: usize,
    locals: *const u8,
    locals_len: usize,
}

// Query bytes and the language constructor stay immutable for the process lifetime.
unsafe impl Send for TkyTsGrammar {}
unsafe impl Sync for TkyTsGrammar {}

const EMPTY: &[u8] = b"";
const NAME_BLOCK: &[u8] = b"markdown";
const NAME_INLINE: &[u8] = b"markdown_inline";

static BLOCK: TkyTsGrammar = TkyTsGrammar {
    lang: tree_sitter_md::LANGUAGE.into_raw(),
    name: NAME_BLOCK.as_ptr(),
    name_len: NAME_BLOCK.len(),
    highlights: tree_sitter_md::HIGHLIGHT_QUERY_BLOCK.as_ptr(),
    highlights_len: tree_sitter_md::HIGHLIGHT_QUERY_BLOCK.len(),
    injections: tree_sitter_md::INJECTION_QUERY_BLOCK.as_ptr(),
    injections_len: tree_sitter_md::INJECTION_QUERY_BLOCK.len(),
    locals: EMPTY.as_ptr(),
    locals_len: 0,
};

static INLINE: TkyTsGrammar = TkyTsGrammar {
    lang: tree_sitter_md::INLINE_LANGUAGE.into_raw(),
    name: NAME_INLINE.as_ptr(),
    name_len: NAME_INLINE.len(),
    highlights: tree_sitter_md::HIGHLIGHT_QUERY_INLINE.as_ptr(),
    highlights_len: tree_sitter_md::HIGHLIGHT_QUERY_INLINE.len(),
    injections: tree_sitter_md::INJECTION_QUERY_INLINE.as_ptr(),
    injections_len: tree_sitter_md::INJECTION_QUERY_INLINE.len(),
    locals: EMPTY.as_ptr(),
    locals_len: 0,
};

#[allow(private_interfaces)]
#[unsafe(no_mangle)]
pub extern "C" fn tky_ts_anchor_markdown() -> *const TkyTsGrammar {
    &BLOCK
}

#[allow(private_interfaces)]
#[unsafe(no_mangle)]
pub extern "C" fn tky_ts_anchor_markdown_inline() -> *const TkyTsGrammar {
    &INLINE
}
