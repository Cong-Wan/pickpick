// version: 1.0
// author: wilbur
// decription: 用 WIC 解码 PNG 等静图

//! 只服务扩展名已经不是 JPEG 的文件。JPEG 失败不能改走这里。

use crate::jpeg::JpegImage;

pub fn decode_still_bytes(bytes: &[u8]) -> Result<(JpegImage, bool), String> {
    if !cfg!(pickpick_jpeg) {
        return Err("WIC 静图解码未链入".to_string());
    }
    decode_still_scaled(bytes, 0)
}

pub fn decode_still_scaled(bytes: &[u8], max_long_edge: i32) -> Result<(JpegImage, bool), String> {
    if !cfg!(pickpick_jpeg) { return Err("WIC 静图解码未链入".to_string()); }
    decode_linked(bytes, max_long_edge)
}

#[cfg(pickpick_jpeg)]
fn decode_linked(bytes: &[u8], max_long_edge: i32) -> Result<(JpegImage, bool), String> {
    unsafe {
        let mut rgb = std::ptr::null_mut();
        let mut width = 0;
        let mut height = 0;
        let mut alpha = 0;
        let code = pickpick_wic_decode_scaled(bytes.as_ptr(), bytes.len(), max_long_edge, &mut rgb, &mut width, &mut height, &mut alpha);
        if code == 3 { return Err("静图解码超过 1280 MiB 在途额度".to_string()); }
        if code == 2 {
            return Err("此电脑不能解码这种图片".to_string());
        }
        if code != 0 || rgb.is_null() || width <= 0 || height <= 0 {
            return Err("无法解码图片".to_string());
        }
        let len = (width as usize)
            .checked_mul(height as usize)
            .and_then(|pixels| pixels.checked_mul(3))
            .ok_or_else(|| "无法解码图片".to_string())?;
        let data = std::slice::from_raw_parts(rgb, len).to_vec();
        pickpick_wic_free(rgb);
        Ok((
            JpegImage {
                width: width as u32,
                height: height as u32,
                rgb: data,
            },
            alpha != 0,
        ))
    }
}

#[cfg(not(pickpick_jpeg))]
fn decode_linked(_bytes: &[u8], _max_long_edge: i32) -> Result<(JpegImage, bool), String> {
    Err("WIC 静图解码未链入".to_string())
}

#[cfg(pickpick_jpeg)]
extern "C" {
    fn pickpick_wic_decode_scaled(
        data: *const u8,
        size: usize,
        max_long_edge: i32,
        out_rgb: *mut *mut u8,
        out_width: *mut i32,
        out_height: *mut i32,
        out_alpha: *mut i32,
    ) -> i32;
    fn pickpick_wic_free(ptr: *mut u8);
}
