// version: 1.0
// author: wilbur
// decription: Windows 自绘界面入口

//! winit 加 wgpu。页面和状态机可以在没有窗口的 `cargo test` 里检查。
//! 颜色不跟系统深色主题。快捷键不在界面里另做一套解释。

#![forbid(unsafe_code)]

mod canvas;
mod copy;
mod pages;
mod present;
mod samples;
mod session;
mod theme;
mod window;

pub use canvas::{histogram_origin, DisplaySource, OriginalRequestKey, ZOOM_FIT, ZOOM_MAX, ZOOM_STEP};
pub use pages::{catalog_names, Surface, CATALOG};
pub use session::{ControlId, Shell, TrashPhase, TrashUi};
pub use theme::{
    INITIAL_HEIGHT, INITIAL_WIDTH, MIN_HEIGHT, MIN_WIDTH, FONT_CJK, FONT_LATIN, FOLLOWS_SYSTEM_THEME,
};
pub use window::run;

pub fn run_with_version(version: &'static str) -> Result<(), String> {
    copy::set_version(version);
    run()
}
