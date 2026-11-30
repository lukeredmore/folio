use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::ptr;

use super::ffi_catch_unwind;
use crate::markdown::{render_gfm_to_html, render_markdown_to_html};

/// Renders Markdown to HTML using the `cmark-gfm` parser.
///
/// # Safety
/// `markdown_utf8` and `extensions_space_separated_utf8` must be null or valid null-terminated C strings.
#[no_mangle]
pub unsafe extern "C" fn ot_engine_render_markdown_html(
    markdown_utf8: *const c_char,
    extensions_space_separated_utf8: *const c_char,
) -> *mut c_char {
    ffi_catch_unwind(ptr::null_mut(), || {
        let markdown = if markdown_utf8.is_null() {
            ""
        } else {
            CStr::from_ptr(markdown_utf8).to_str().unwrap_or("")
        };

        let html = if extensions_space_separated_utf8.is_null() {
            render_gfm_to_html(markdown)
        } else {
            let ext_str = CStr::from_ptr(extensions_space_separated_utf8)
                .to_str()
                .unwrap_or("");
            let exts: Vec<&str> = ext_str.split_whitespace().collect();
            render_markdown_to_html(markdown, &exts)
        };

        CString::new(html).unwrap_or_default().into_raw()
    })
}
