// version: 1.2
// author: wilbur
// decription: pickpick Windows 无控制台窗口可执行入口

#![windows_subsystem = "windows"]

use windows_sys::Win32::UI::WindowsAndMessaging::{MessageBoxW, MB_ICONERROR, MB_OK};

fn main() {
    if let Err(message) = pickpick_ui::run_with_version(env!("PICKPICK_DISPLAY_VERSION")) {
        let detail: Vec<u16> = format!("无法运行 pickpick。\n\n{message}\0").encode_utf16().collect();
        let title: Vec<u16> = "pickpick\0".encode_utf16().collect();
        unsafe { MessageBoxW(std::ptr::null_mut(), detail.as_ptr(), title.as_ptr(), MB_OK | MB_ICONERROR) };
        std::process::exit(1);
    }
}
