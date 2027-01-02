use std::cell::RefCell;
use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};

use arboard::Clipboard;
use serde::Serialize;

thread_local! {
    static LAST_JSON: RefCell<CString> = RefCell::new(CString::default());
}

#[derive(Serialize)]
struct TextResponse<'a> {
    ok: bool,
    text: &'a str,
}

#[derive(Serialize)]
struct OkResponse {
    ok: bool,
}

#[derive(Serialize)]
struct ErrResponse<'a> {
    ok: bool,
    message: &'a str,
}

fn serialize_json<T: Serialize>(value: &T) -> String {
    serde_json::to_string(value).unwrap_or_else(|_| {
        r#"{"ok":false,"message":"clipboard JSON serialization failed"}"#.to_string()
    })
}

fn store_json(json: String) -> *const c_char {
    // serde_json escapes embedded NULs in text and error messages.
    let cstr = CString::new(json).unwrap_or_default();
    LAST_JSON.with(|slot| {
        let mut buf = slot.borrow_mut();
        *buf = cstr;
        buf.as_ptr()
    })
}

fn ffi_guard(f: impl FnOnce() -> *const c_char) -> *const c_char {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|_| {
        catch_unwind(AssertUnwindSafe(|| {
            store_json(serialize_json(&ErrResponse {
                ok: false,
                message: "internal panic caught in tky-clipboard-bridge",
            }))
        }))
        .unwrap_or(
            c"{\"ok\":false,\"message\":\"internal panic caught in tky-clipboard-bridge\"}".as_ptr(),
        )
    })
}

fn open_clipboard() -> Result<Clipboard, String> {
    Clipboard::new().map_err(|e| format!("failed to open clipboard: {e}"))
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_clipboard_get_text() -> *const c_char {
    ffi_guard(|| read_response(open_clipboard().and_then(|mut cb| read_text(cb.get_text()))))
}

fn read_text(result: Result<String, arboard::Error>) -> Result<String, String> {
    match result {
        Ok(text) => Ok(text),
        Err(arboard::Error::ContentNotAvailable) => Ok(String::new()),
        Err(e) => Err(format!("failed to read clipboard text: {e}")),
    }
}

fn read_response(result: Result<String, String>) -> *const c_char {
    let json = match result {
        Ok(text) => serialize_json(&TextResponse {
            ok: true,
            text: &text,
        }),
        Err(msg) => serialize_json(&ErrResponse {
            ok: false,
            message: &msg,
        }),
    };
    store_json(json)
}

/// # Safety
/// `text_ptr` must either be null or point to a valid NUL-terminated C string. Invalid UTF-8 is rejected.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_clipboard_set_text(text_ptr: *const c_char) -> *const c_char {
    ffi_guard(|| unsafe {
        write_response(text_ptr, |text| {
            open_clipboard()?
                .set_text(text)
                .map_err(|e| format!("failed to write clipboard text: {e}"))
        })
    })
}

unsafe fn write_response(
    text_ptr: *const c_char,
    write: fn(&str) -> Result<(), String>,
) -> *const c_char {
    if text_ptr.is_null() {
        return store_json(serialize_json(&ErrResponse {
            ok: false,
            message: "clipboard text pointer is null",
        }));
    }
    let raw = unsafe { CStr::from_ptr(text_ptr) };
    let text = match raw.to_str() {
        Ok(s) => s,
        Err(e) => {
            return store_json(serialize_json(&ErrResponse {
                ok: false,
                message: &format!("clipboard text is not valid UTF-8: {e}"),
            }));
        }
    };
    let json = match write(text) {
        Ok(()) => serialize_json(&OkResponse { ok: true }),
        Err(msg) => serialize_json(&ErrResponse {
            ok: false,
            message: &msg,
        }),
    };
    store_json(json)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_utf8_and_null_replace_only_the_calling_threads_buffer() {
        let result = unsafe { tky_clipboard_set_text(c"\xff".as_ptr()) };
        LAST_JSON.with(|slot| assert_eq!(slot.borrow().as_ptr(), result));
        std::thread::spawn(|| {
            let ptr = unsafe { tky_clipboard_set_text(std::ptr::null()) };
            let message = unsafe { CStr::from_ptr(ptr) }.to_str().expect("JSON");
            assert!(message.contains("pointer is null"));
        })
        .join()
        .expect("clipboard thread");
        LAST_JSON.with(|slot| {
            let buf = slot.borrow();
            assert_eq!(buf.as_ptr(), result);
            let parsed: serde_json::Value = serde_json::from_slice(buf.as_bytes()).expect("JSON");
            assert_eq!(parsed["ok"], false);
            assert!(
                parsed["message"]
                    .as_str()
                    .is_some_and(|s| s.contains("UTF-8"))
            );
        });
        let next = unsafe { tky_clipboard_set_text(std::ptr::null()) };
        LAST_JSON.with(|slot| {
            let buf = slot.borrow();
            assert_eq!(buf.as_ptr(), next);
            assert!(buf.to_str().expect("JSON").contains("pointer is null"));
        });
    }

    #[test]
    fn null_pointer_set_returns_error_json() {
        let ptr = unsafe { tky_clipboard_set_text(std::ptr::null()) };
        assert!(!ptr.is_null());
        let s = unsafe { CStr::from_ptr(ptr) }.to_str().expect("utf8");
        let parsed: serde_json::Value = serde_json::from_str(s).expect("valid json");
        assert_eq!(parsed["ok"], serde_json::Value::Bool(false));
        assert!(
            parsed["message"]
                .as_str()
                .unwrap_or_default()
                .contains("null")
        );
    }

    #[test]
    fn json_serialization_escapes_special_chars() {
        let s = serialize_json(&TextResponse {
            ok: true,
            text: "line1\n\"quoted\"\t\\slash",
        });
        let parsed: serde_json::Value = serde_json::from_str(&s).expect("valid json");
        assert_eq!(parsed["ok"], serde_json::Value::Bool(true));
        assert_eq!(parsed["text"], "line1\n\"quoted\"\t\\slash");
    }

    #[test]
    fn clipboard_responses_without_touching_system_contents() {
        let parse = |p| {
            serde_json::from_slice::<serde_json::Value>(unsafe { CStr::from_ptr(p) }.to_bytes())
                .expect("JSON")
        };
        let success = read_response(read_text(Ok("a\0b".into())));
        assert_eq!(parse(success)["text"], "a\0b");
        let empty = read_response(read_text(Err(arboard::Error::ContentNotAvailable)));
        assert_eq!(parse(empty), serde_json::json!({"ok":true,"text":""}));
        let failed = read_response(read_text(Err(arboard::Error::ClipboardOccupied)));
        assert!(
            parse(failed)["message"]
                .as_str()
                .unwrap_or_default()
                .contains("failed to read")
        );
        let denied = read_response(Err("denied".into()));
        assert_eq!(parse(denied)["message"], "denied");
        let ptr = c"テスト".as_ptr();
        let ok = unsafe {
            write_response(ptr, |text| {
                assert_eq!(text, "テスト");
                Ok(())
            })
        };
        assert_eq!(parse(ok), serde_json::json!({"ok":true}));
        let failed = unsafe { write_response(ptr, |_| Err("busy".into())) };
        assert_eq!(parse(failed)["message"], "busy");
        let invalid = std::collections::BTreeMap::from([((1, 2), 0)]);
        assert!(serialize_json(&invalid).contains("serialization failed"));
        let panicked = ffi_guard(|| panic!("simulated clipboard panic"));
        assert_eq!(parse(panicked)["ok"], false);
        assert!(
            parse(panicked)["message"]
                .as_str()
                .unwrap_or_default()
                .contains("internal panic caught in tky-clipboard-bridge")
        );
    }

    #[cfg(feature = "e2e")]
    #[test]
    fn get_text_returns_valid_json_envelope() {
        let ptr = tky_clipboard_get_text();
        assert!(!ptr.is_null());
        let s = unsafe { CStr::from_ptr(ptr) }.to_str().expect("utf8");
        let parsed: serde_json::Value = serde_json::from_str(s).expect("valid json");
        match parsed["ok"].as_bool() {
            Some(true) => assert!(parsed["text"].is_string()),
            Some(false) => assert!(parsed["message"].as_str().is_some_and(|s| !s.is_empty())),
            None => panic!("clipboard response lacks a boolean status"),
        }
    }
}
