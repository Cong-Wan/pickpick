// version: 1.0
// author: wilbur
// decription: 用 MSVC /MD 编译 exiv2 时间桥

//! 链接仓库外的 exiv2 0.28.5 静态库。库本身用 MSVC `/MD` 编过，
//! 桥也固定 `/MD`，避免 `cargo test` 的 debug 配置改成 `/MDd`。

use std::env;
use std::path::PathBuf;

fn main() {
    let root = env::var("PICKPICK_EXIV2_ROOT")
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from(r"C:\Users\wilbur\Documents\third_party\exiv2-0.28.5-md"));
    let include = root.join("include");
    let lib = root.join("lib");
    let header = include.join("exiv2").join("exiv2.hpp");
    let archive = lib.join("exiv2.lib");
    if !header.is_file() || !archive.is_file() {
        panic!(
            "找不到 MSVC /MD 的 exiv2：{} 。设置 PICKPICK_EXIV2_ROOT，或先编 third_party 里的 exiv2 0.28.5",
            root.display()
        );
    }
    if env::var_os("INCLUDE").is_none() {
        panic!("编译 exiv2 桥需要 vcvars64.bat 提供的 INCLUDE，当前环境没有");
    }

    let mut bridge = cc::Build::new();
    bridge
        .cpp(true)
        .file("native/exif_bridge.cpp")
        .include(&include)
        .define("exiv2lib_STATIC", None)
        .define("NDEBUG", None)
        .flag("/std:c++17")
        .flag("/EHsc")
        .flag("/utf-8")
        .flag("/MD")
        .debug(false)
        .opt_level(2);
    bridge.compile("pickpick_exif_bridge");

    println!("cargo:rerun-if-changed=native/exif_bridge.cpp");
    println!("cargo:rerun-if-env-changed=PICKPICK_EXIV2_ROOT");
    println!("cargo:rustc-link-search=native={}", lib.display());
    println!("cargo:rustc-link-lib=static=exiv2");
    println!("cargo:rustc-link-lib=psapi");
    println!("cargo:rustc-link-lib=ws2_32");
    println!("cargo:rustc-link-lib=shell32");
}
