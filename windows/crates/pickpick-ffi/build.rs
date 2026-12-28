// version: 1.0
// author: wilbur
// decription: 能找到 libjpeg-turbo 时用 MSVC /MD 编译 JPG 解码

//! JPG 像素走仓库外已经编好的 libjpeg-turbo，不走 WIC。
//! 头文件或 vcvars 不在时不失败，Rust 侧用 `pickpick_jpeg` 配置项区分。
//! similarityCore 的 C ABI 不在这里链接。那份静态库还要带上 OpenCV。

use std::env;
use std::path::PathBuf;

fn main() {
    println!("cargo::rustc-check-cfg=cfg(pickpick_jpeg)");
    println!("cargo::rustc-check-cfg=cfg(pickpick_native)");
    println!("cargo:rerun-if-changed=native/jpeg_decode.c");
    link_analyze_bridge();
    println!("cargo:rerun-if-env-changed=PICKPICK_LIBJPEG_LIB");
    println!("cargo:rerun-if-env-changed=PICKPICK_LIBJPEG_INCLUDE");
    println!("cargo:rerun-if-env-changed=PICKPICK_LIBJPEG_SRC");
    println!("cargo:rerun-if-env-changed=INCLUDE");

    let lib = env::var("PICKPICK_LIBJPEG_LIB").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(r"C:\Users\wilbur\Documents\third_party\opencv-4.14.0-msvc\x64\vc17\staticlib\libjpeg-turbo.lib")
    });
    let include = env::var("PICKPICK_LIBJPEG_INCLUDE").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(r"C:\Users\wilbur\Documents\third_party\opencv-4.14.0-msvc-final-build\3rdparty\libjpeg-turbo")
    });
    let src = env::var("PICKPICK_LIBJPEG_SRC").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(r"C:\Users\wilbur\Documents\third_party\opencv-4.14.0\3rdparty\libjpeg-turbo\src")
    });
    let header = src.join("jpeglib.h");
    let config = include.join("jconfig.h");
    if !lib.is_file() || !header.is_file() || !config.is_file() {
        println!("cargo:warning=未链入 libjpeg-turbo，JPG 像素解码会返回缺口说明");
        return;
    }
    if env::var_os("INCLUDE").is_none() {
        println!("cargo:warning=没有 vcvars64 的 INCLUDE，跳过 libjpeg 编译");
        return;
    }

    let mut bridge = cc::Build::new();
    bridge
        .file("native/jpeg_decode.c")
        .include(&include)
        .include(&src)
        .flag("/utf-8")
        .flag("/MD")
        .debug(false)
        .opt_level(2);
    bridge.compile("pickpick_jpeg");

    let Some(dir) = lib.parent() else {
        println!("cargo:warning=libjpeg-turbo 静态库没有所在目录");
        return;
    };
    println!("cargo:rustc-link-search=native={}", dir.display());
    println!("cargo:rustc-link-lib=static=libjpeg-turbo");
    println!("cargo:rustc-cfg=pickpick_jpeg");
}

fn link_analyze_bridge() {
    println!("cargo:rerun-if-env-changed=PICKPICK_BRIDGE_DIR");
    let dir = env::var("PICKPICK_BRIDGE_DIR").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(r"C:\Users\wilbur\Documents\third_party\pickpick-native-build")
    });
    let dll = dir.join("pickpick_bridge.dll");
    let import = dir.join("pickpick_bridge.lib");
    if !dll.is_file() || !import.is_file() {
        println!("cargo:warning=未找到 pickpick_bridge.dll，真实图库分析保持未链接");
        return;
    }
    println!("cargo:rustc-link-search=native={}", dir.display());
    println!("cargo:rustc-link-lib=dylib=pickpick_bridge");
    println!("cargo:rustc-cfg=pickpick_native");
    let profile = env::var("PROFILE").unwrap_or_else(|_| "debug".to_string());
    let exe_dir = env::var("CARGO_TARGET_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../target"))
        .join(profile);
    let _ = std::fs::create_dir_all(&exe_dir);
    let _ = std::fs::copy(&dll, exe_dir.join("pickpick_bridge.dll"));
    let cudart = PathBuf::from(r"C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v13.5\bin\x64\cudart64_13.dll");
    if cudart.is_file() {
        let _ = std::fs::copy(&cudart, exe_dir.join("cudart64_13.dll"));
    }
}
