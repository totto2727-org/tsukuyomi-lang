//! TypeScript and TSX share this object. Query text comes from the
//! JavaScript grammar crate, so linking either anchor also links JavaScript.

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

const EMPTY: &[u8] = b"";

fn joined(parts: &[&str]) -> &'static str {
    let mut out = String::new();
    for (i, part) in parts.iter().enumerate() {
        if i > 0 {
            out.push('\n');
        }
        out.push_str(part);
    }
    Box::leak(out.into_boxed_str())
}

fn typescript() -> &'static TkyTsGrammar {
    static G: OnceLock<TkyTsGrammar> = OnceLock::new();
    G.get_or_init(|| {
        let highlights = joined(&[
            tree_sitter_javascript::HIGHLIGHT_QUERY,
            tree_sitter_typescript::HIGHLIGHTS_QUERY,
        ]);
        let name: &'static [u8] = b"typescript";
        TkyTsGrammar {
            lang: tree_sitter_typescript::LANGUAGE_TYPESCRIPT.into_raw(),
            name: name.as_ptr(),
            name_len: name.len(),
            highlights: highlights.as_ptr(),
            highlights_len: highlights.len(),
            injections: EMPTY.as_ptr(),
            injections_len: 0,
            locals: tree_sitter_typescript::LOCALS_QUERY.as_ptr(),
            locals_len: tree_sitter_typescript::LOCALS_QUERY.len(),
        }
    })
}

fn tsx() -> &'static TkyTsGrammar {
    static G: OnceLock<TkyTsGrammar> = OnceLock::new();
    G.get_or_init(|| {
        let highlights = joined(&[
            tree_sitter_javascript::HIGHLIGHT_QUERY,
            tree_sitter_javascript::JSX_HIGHLIGHT_QUERY,
            tree_sitter_typescript::HIGHLIGHTS_QUERY,
        ]);
        let name: &'static [u8] = b"tsx";
        TkyTsGrammar {
            lang: tree_sitter_typescript::LANGUAGE_TSX.into_raw(),
            name: name.as_ptr(),
            name_len: name.len(),
            highlights: highlights.as_ptr(),
            highlights_len: highlights.len(),
            injections: EMPTY.as_ptr(),
            injections_len: 0,
            locals: tree_sitter_typescript::LOCALS_QUERY.as_ptr(),
            locals_len: tree_sitter_typescript::LOCALS_QUERY.len(),
        }
    })
}

#[allow(private_interfaces)]
#[unsafe(no_mangle)]
pub extern "C" fn tky_ts_anchor_typescript() -> *const TkyTsGrammar {
    typescript()
}

#[allow(private_interfaces)]
#[unsafe(no_mangle)]
pub extern "C" fn tky_ts_anchor_tsx() -> *const TkyTsGrammar {
    tsx()
}
