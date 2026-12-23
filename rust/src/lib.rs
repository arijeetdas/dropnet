use std::ffi::{CStr, CString};
use std::os::raw::c_char;

pub mod model;
pub mod crypto;
pub mod discovery;
pub mod transfer;
pub mod engine;

/// Callback invoked from Rust Tokio tasks to push JSON-encoded EngineEvents
/// asynchronously into Dart via `NativeCallable.listener`.
pub type EventCallback = extern "C" fn(*mut c_char);

/// Returns the Rust core version string. Caller must free via `dropnet_free_string`.
#[no_mangle]
pub extern "C" fn dropnet_core_version() -> *mut c_char {
    CString::new(env!("CARGO_PKG_VERSION"))
        .unwrap_or_default()
        .into_raw()
}

/// Frees a C string previously allocated and returned by Rust.
#[no_mangle]
pub unsafe extern "C" fn dropnet_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

/// Registers the Dart event listener callback (`NativeCallable.listener`).
#[no_mangle]
pub extern "C" fn dropnet_set_event_callback(cb: Option<EventCallback>) {
    engine::set_event_callback(cb);
}

/// Dispatches a JSON-encoded command into the Rust DropNet engine and returns
/// a JSON-encoded response (`{"ok": true, "data": ...}` or `{"ok": false, "error": "..."}`).
/// Caller must free the returned string via `dropnet_free_string`.
#[no_mangle]
pub unsafe extern "C" fn dropnet_dispatch(command_json: *const c_char) -> *mut c_char {
    let response = if command_json.is_null() {
        serde_json::json!({ "ok": false, "error": "Null command pointer." }).to_string()
    } else {
        match CStr::from_ptr(command_json).to_str() {
            Ok(raw) => engine::dispatch_json(raw),
            Err(err) => serde_json::json!({
                "ok": false,
                "error": format!("Invalid UTF-8 command: {err}")
            })
            .to_string(),
        }
    };
    CString::new(response).unwrap_or_default().into_raw()
}
