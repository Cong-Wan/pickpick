// version: 1.0
// author: wilbur
// decription: 将多尺寸应用图标嵌入 Windows 可执行文件

use std::{env, fs, path::PathBuf, process::Command};

fn main() {
    let output = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR"));
    let script = output.join("appIcon.rc");
    let resource = output.join("appIcon.res");
    println!("cargo:rerun-if-changed=../../resources/appIcon.ico");
    fs::write(&script, "1 ICON \"appIcon.ico\"\r\n").expect("写入图标资源脚本失败");
    let status = Command::new("rc.exe")
        .current_dir("../../resources")
        .args(["/nologo", "/fo"])
        .arg(&resource)
        .arg(&script)
        .status()
        .expect("找不到 Windows SDK 资源编译器 rc.exe");
    assert!(status.success(), "应用图标资源编译失败");
    println!("cargo:rustc-link-arg-bin=pickpick={}", resource.display());
}
