// version: 1.0
// author: wilbur
// decription: JPG 的 libjpeg 路径与未链接的分析 C ABI

//! JPG 像素只走 libjpeg-turbo。指定 JPG 失败时调用方不能改去读 RAW。
//! `pickpick_analyze_*` 这一层 C ABI 当前没有链进本 crate：静态库还依赖 OpenCV。
//! 窗口和选片状态机不靠这次链接才能编译。

mod analyze;
mod jpeg;

pub use analyze::{native_analyze_status, AnalyzeStatus, NATIVE_ANALYZE_LINKED};
pub use jpeg::{decode_jpeg_bytes, decode_jpeg_file, jpeg_linked, JpegImage};
