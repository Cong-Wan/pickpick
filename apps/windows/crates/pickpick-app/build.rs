// version: 1.1
// author: wilbur
// decription: 从应用包版本生成 Windows 版本资源并嵌入多尺寸图标

use std::{env, fs, path::PathBuf, process::Command};

fn main() {
    let output = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR"));
    let script = output.join("appIcon.rc");
    let resource = output.join("appIcon.res");
    let major = env!("CARGO_PKG_VERSION_MAJOR");
    let minor = env!("CARGO_PKG_VERSION_MINOR");
    let patch = env!("CARGO_PKG_VERSION_PATCH");
    let version = env!("CARGO_PKG_VERSION");
    let display = format!("V{}", version.strip_suffix(".0").unwrap_or(version));
    println!("cargo:rustc-env=PICKPICK_DISPLAY_VERSION={display}");
    println!("cargo:rerun-if-changed=Cargo.toml");
    println!("cargo:rerun-if-changed=../../resources/appIcon.ico");
    let contents = format!(r#"1 ICON "appIcon.ico"
1 VERSIONINFO
 FILEVERSION {major},{minor},{patch},0
 PRODUCTVERSION {major},{minor},{patch},0
 FILEOS 0x40004L
 FILETYPE 0x1L
BEGIN
    BLOCK "StringFileInfo"
    BEGIN
        BLOCK "040904B0"
        BEGIN
            VALUE "FileDescription", "pickpick"
            VALUE "FileVersion", "{version}.0"
            VALUE "InternalName", "pickpick"
            VALUE "OriginalFilename", "pickpick.exe"
            VALUE "ProductName", "pickpick"
            VALUE "ProductVersion", "{display}"
        END
    END
    BLOCK "VarFileInfo"
    BEGIN
        VALUE "Translation", 0x0409, 1200
    END
END
"#);
    fs::write(&script, contents).expect("写入应用资源脚本失败");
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
