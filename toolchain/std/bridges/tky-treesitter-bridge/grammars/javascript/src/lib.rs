//! JavaScript grammar object. The only strong export is `tky_ts_anchor_javascript`.

use std::sync::OnceLock;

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

fn grammar() -> &'static TkyTsGrammar {
    static G: OnceLock<TkyTsGrammar> = OnceLock::new();
    G.get_or_init(|| {
        let mut highlights = String::from(tree_sitter_javascript::HIGHLIGHT_QUERY);
        highlights.push('\n');
        highlights.push_str(tree_sitter_javascript::JSX_HIGHLIGHT_QUERY);
        let highlights: &'static str = Box::leak(highlights.into_boxed_str());
        let name: &'static [u8] = b"javascript";
        TkyTsGrammar {
            lang: tree_sitter_javascript::LANGUAGE.into_raw(),
            name: name.as_ptr(),
            name_len: name.len(),
            highlights: highlights.as_ptr(),
            highlights_len: highlights.len(),
            injections: tree_sitter_javascript::INJECTIONS_QUERY.as_ptr(),
            injections_len: tree_sitter_javascript::INJECTIONS_QUERY.len(),
            locals: tree_sitter_javascript::LOCALS_QUERY.as_ptr(),
            locals_len: tree_sitter_javascript::LOCALS_QUERY.len(),
        }
    })
}

#[allow(private_interfaces)]
#[unsafe(no_mangle)]
pub extern "C" fn tky_ts_anchor_javascript() -> *const TkyTsGrammar {
    grammar()
}
