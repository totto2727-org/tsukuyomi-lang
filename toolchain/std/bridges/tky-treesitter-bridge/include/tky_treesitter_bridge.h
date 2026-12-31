#ifndef TKY_TREESITTER_BRIDGE_H
#define TKY_TREESITTER_BRIDGE_H

#ifdef __cplusplus
extern "C" {
#endif

/* Highlight source text for the given language name or alias.
 * Returns a thread-local NUL-terminated JSON string:
 *   {"ok":true,"language":"rust","spans":[{"start":0,"end":2,"scope":"keyword"},...]}
 * or:
 *   {"ok":false,"kind":"unsupported_language|invalid_input|parse_failed","message":"..."}
 * All span offsets are UTF-8 byte indices into source_ptr. */
const char* tky_treesitter_highlight(const char* language_ptr, const char* source_ptr);

/* Return a thread-local NUL-terminated JSON string listing canonical languages:
 *   {"ok":true,"languages":["bash","css","html",...]} */
const char* tky_treesitter_languages(void);

#ifdef __cplusplus
}
#endif

#endif /* TKY_TREESITTER_BRIDGE_H */
