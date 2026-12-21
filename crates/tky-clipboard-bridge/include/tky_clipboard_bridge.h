#ifndef TKY_CLIPBOARD_BRIDGE_H
#define TKY_CLIPBOARD_BRIDGE_H

#ifdef __cplusplus
extern "C" {
#endif

/* Returns a thread-local NUL-terminated JSON string:
 *   {"ok":true,"text":"..."} or {"ok":false,"message":"..."} */
const char* tky_clipboard_get_text(void);

/* Sets clipboard text from a NUL-terminated UTF-8 string.
 * Returns a thread-local NUL-terminated JSON string:
 *   {"ok":true} or {"ok":false,"message":"..."} */
const char* tky_clipboard_set_text(const char* text_ptr);

#ifdef __cplusplus
}
#endif

#endif /* TKY_CLIPBOARD_BRIDGE_H */
