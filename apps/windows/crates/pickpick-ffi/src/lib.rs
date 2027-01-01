// version: 1.1
// author: wilbur
// decription: JPEG 解码、原生分析与配置指纹接口

//! JPG 像素只走 libjpeg-turbo。指定 JPG 失败时调用方不能改去读 RAW。
//! 分析走 `pickpick_bridge.dll`。构建时找不到这份 DLL，真实图库就停在失败页。

mod analyze;
mod jpeg;
mod raw_display;
mod still;

pub use analyze::{analysisFingerprint, native_analyze_status, start_analysis, AnalysisProgress, AnalyzeStatus, NativeAnalysis, NATIVE_ANALYZE_LINKED};
pub use jpeg::{decode_jpeg_bytes, decode_jpeg_file, decode_jpeg_scaled, jpeg_linked, JpegImage};
pub use raw_display::{develop_raw_display, RawDisplay};
pub use still::{decode_still_bytes, decode_still_scaled};
