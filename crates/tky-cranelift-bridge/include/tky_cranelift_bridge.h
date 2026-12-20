#ifndef TKY_CRANELIFT_BRIDGE_H
#define TKY_CRANELIFT_BRIDGE_H

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Compile a JSON-encoded MirWireProgram directly into a native host object file
 * (.o Mach-O/ELF/COFF) at `object_path` using Cranelift.
 *
 * Returns a pointer to a thread-local NUL-terminated UTF-8 string:
 *   - "" (empty string) on success
 *   - non-empty error description on failure
 *
 * The returned pointer remains valid until the next call to
 * `tky_cranelift_emit_object_cstr` on the same thread.
 */
const char* tky_cranelift_emit_object_cstr(const char* mir_json, const char* object_path);

#ifdef __cplusplus
}
#endif

#endif /* TKY_CRANELIFT_BRIDGE_H */
