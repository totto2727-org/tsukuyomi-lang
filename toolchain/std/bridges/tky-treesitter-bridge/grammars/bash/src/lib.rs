//! Bash grammar object. The only strong export is `tky_ts_anchor_bash`.
//! ABI layout matches `TkyTsGrammar` in the treesitter bridge.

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

const NAME: &[u8] = b"bash";
const EMPTY: &[u8] = b"";

static GRAMMAR: TkyTsGrammar = TkyTsGrammar {
    lang: tree_sitter_bash::LANGUAGE.into_raw(),
    name: NAME.as_ptr(),
    name_len: NAME.len(),
    highlights: tree_sitter_bash::HIGHLIGHT_QUERY.as_ptr(),
    highlights_len: tree_sitter_bash::HIGHLIGHT_QUERY.len(),
    injections: EMPTY.as_ptr(),
    injections_len: 0,
    locals: EMPTY.as_ptr(),
    locals_len: 0,
};

#[allow(private_interfaces)]
#[unsafe(no_mangle)]
pub extern "C" fn tky_ts_anchor_bash() -> *const TkyTsGrammar {
    &GRAMMAR
}
