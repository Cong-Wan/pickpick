// version: 1.0
// author: wilbur
// decription: 用 MSVC /MD 编译 exiv2 时间桥

//! 链接指定的 exiv2 0.28.5 静态库。库本身用 MSVC `/MD` 编过，
//! 桥也固定 `/MD`，避免 `cargo test` 的 debug 配置改成 `/MDd`。

use std::env;
use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-env-changed=PICKPICK_EXIV2_ROOT");
    println!("cargo:rerun-if-env-changed=INCLUDE");
    assert_eq!(env::var("TARGET").as_deref(), Ok("x86_64-pc-windows-msvc"), "Exif bridge requires the x64 MSVC Rust target");
    let root = PathBuf::from(env::var_os("PICKPICK_EXIV2_ROOT").expect("set PICKPICK_EXIV2_ROOT using scripts/windows/build.ps1"));
    assert!(root.is_absolute(), "PICKPICK_EXIV2_ROOT must be absolute: {}", root.display());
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
    let config_path = include.join("exiv2/exv_conf.h");
    assert!(config_path.is_file(), "missing {}", config_path.display());
    let config = std::fs::read_to_string(&config_path).expect("read exv_conf.h");
    for part in ["MAJOR_VERSION (0U)", "MINOR_VERSION (28U)", "PATCH_VERSION (5U)"] {
        assert!(config.contains(&format!("#define EXIV2_{part}")), "expected Exiv2 0.28.5");
    }
    println!("cargo:rerun-if-changed={}", include.display());
    println!("cargo:rerun-if-changed={}", archive.display());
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
    println!("cargo:rustc-link-search=native={}", lib.display());
    println!("cargo:rustc-link-lib=static=exiv2");
    println!("cargo:rustc-link-lib=psapi");
    println!("cargo:rustc-link-lib=ws2_32");
    println!("cargo:rustc-link-lib=shell32");
}
