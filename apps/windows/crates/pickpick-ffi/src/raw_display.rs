// version: 1.0
// author: wilbur
// decription: 显示路径的真实 RAW 显影

//! 只调用 `pickpick_raw_display_develop`。不读取内嵌 JPEG，也不在失败后改显 JPG。
//! 成功像素是顶行在上的 RGBA8，由 Rust 复制后立即释放 C 缓冲。

use std::ffi::CString;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RawDisplay {
    pub width: u32,
    pub height: u32,
    pub source_width: u32,
    pub source_height: u32,
    pub rgba: Vec<u8>,
    pub cuda: bool,
}

pub fn develop_raw_display(path: &str, max_long_edge: i32) -> Result<RawDisplay, String> {
    if !cfg!(pickpick_native) {
        return Err("RAW 显影未链入".to_string());
    }
    develop_linked(path, max_long_edge)
}

#[cfg(pickpick_native)]
fn develop_linked(path: &str, max_long_edge: i32) -> Result<RawDisplay, String> {
    let path = CString::new(path).map_err(|_| "RAW 路径含有空字节".to_string())?;
    unsafe {
        let mut rgba = std::ptr::null_mut();
        let mut width = 0;
        let mut height = 0;
        let mut source_width = 0;
        let mut source_height = 0;
        let mut path_code = 0;
        let mut error = [0u8; 512];
        let code = pickpick_raw_display_develop(
            path.as_ptr(),
            max_long_edge,
            &mut rgba,
            &mut width,
            &mut height,
            &mut source_width,
            &mut source_height,
            &mut path_code,
            error.as_mut_ptr().cast(),
            error.len(),
        );
        if code != 0 || rgba.is_null() || width <= 0 || height <= 0 {
            return Err(error_text(&error));
        }
        let len = (width as usize)
            .checked_mul(height as usize)
            .and_then(|pixels| pixels.checked_mul(4))
            .ok_or_else(|| "无法显影此 RAW 原图".to_string())?;
        let data = std::slice::from_raw_parts(rgba, len).to_vec();
        pickpick_raw_display_free(rgba);
        Ok(RawDisplay {
            width: width as u32,
            height: height as u32,
            source_width: source_width.max(0) as u32,
            source_height: source_height.max(0) as u32,
            rgba: data,
            cuda: path_code == 1,
        })
    }
}

#[cfg(pickpick_native)]
fn error_text(bytes: &[u8]) -> String {
    let end = bytes.iter().position(|byte| *byte == 0).unwrap_or(bytes.len());
    let text = String::from_utf8_lossy(&bytes[..end]).trim().to_string();
    if text.is_empty() {
        "无法显影此 RAW 原图".to_string()
    } else {
        text
    }
}

#[cfg(not(pickpick_native))]
fn develop_linked(_path: &str, _max_long_edge: i32) -> Result<RawDisplay, String> {
    Err("RAW 显影未链入".to_string())
}

#[cfg(pickpick_native)]
extern "C" {
    fn pickpick_raw_display_develop(
        path: *const i8,
        max_long_edge: i32,
        out_rgba: *mut *mut u8,
        out_width: *mut i32,
        out_height: *mut i32,
        out_source_width: *mut i32,
        out_source_height: *mut i32,
        out_path: *mut i32,
        error: *mut i8,
        error_capacity: usize,
    ) -> i32;
    fn pickpick_raw_display_free(rgba: *mut u8);
}
