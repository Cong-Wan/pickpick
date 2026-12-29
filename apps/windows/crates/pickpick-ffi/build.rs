// version: 1.0
// author: wilbur
// decription: Link the required JPEG and analysis bridges for MSVC.
#![allow(non_snake_case)]

use std::env;
use std::path::PathBuf;

fn requiredPath(key: &str) -> PathBuf {
    println!("cargo:rerun-if-env-changed={key}");
    let path = PathBuf::from(env::var_os(key).unwrap_or_else(|| panic!("set {key} using scripts/windows/build.ps1")));
    assert!(path.is_absolute() && path.exists(), "invalid {key}: {}", path.display());
    if key != "PICKPICK_BRIDGE_DIR" {
        println!("cargo:rerun-if-changed={}", path.display());
    }
    path
}

fn main() {
    println!("cargo::rustc-check-cfg=cfg(pickpick_jpeg)");
    println!("cargo::rustc-check-cfg=cfg(pickpick_native)");
    println!("cargo:rerun-if-changed=native/jpeg_decode.c");
    println!("cargo:rerun-if-changed=../../native/bridge/wic_still.cpp");
    println!("cargo:rerun-if-env-changed=INCLUDE");
    assert!(env::var_os("INCLUDE").is_some(), "run vcvars64.bat first");
    let lib = requiredPath("PICKPICK_LIBJPEG_LIB");
    let include = requiredPath("PICKPICK_LIBJPEG_INCLUDE");
    let src = requiredPath("PICKPICK_LIBJPEG_SRC");
    assert!(lib.is_file() && lib.ends_with("libjpeg-turbo.lib"));
    assert!(include.join("jconfig.h").is_file() && src.join("jpeglib.h").is_file());
    let orientation = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap()).join("../../native/bridge/jpeg_orientation.h");
    assert!(orientation.is_file(), "missing {}", orientation.display());
    println!("cargo:rerun-if-changed={}", orientation.display());
    let mut bridge = cc::Build::new();
    bridge
        .file("native/jpeg_decode.c")
        .include(&include)
        .include(&src)
        .include(orientation.parent().unwrap())
        .flag("/utf-8")
        .flag("/MD")
        .debug(false)
        .opt_level(2);
    bridge.compile("pickpick_jpeg");
    let mut wic = cc::Build::new();
    wic.cpp(true)
        .file("../../native/bridge/wic_still.cpp")
        .flag("/std:c++17")
        .flag("/utf-8")
        .flag("/MD")
        .debug(false)
        .opt_level(2);
    wic.compile("pickpick_wic");
    println!("cargo:rustc-link-lib=windowscodecs");
    println!("cargo:rustc-link-lib=ole32");
    println!("cargo:rustc-link-lib=shlwapi");

    let dir = lib.parent().expect("JPEG library directory");
    println!("cargo:rustc-link-search=native={}", dir.display());
    println!("cargo:rustc-link-lib=static=libjpeg-turbo");
    println!("cargo:rustc-cfg=pickpick_jpeg");

    let native = requiredPath("PICKPICK_BRIDGE_DIR");
    let dll = native.join("pickpick_bridge.dll");
    let import = native.join("pickpick_bridge.lib");
    for file in [&dll, &import] {
        assert!(file.is_file(), "missing {}", file.display());
        println!("cargo:rerun-if-changed={}", file.display());
    }
    println!("cargo:rustc-link-search=native={}", native.display());
    println!("cargo:rustc-link-lib=dylib=pickpick_bridge");
    println!("cargo:rustc-cfg=pickpick_native");
    // Cargo 1.101 splits the package name and hash below build/. Keep the optional target triple.
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let profile = env::var_os("PROFILE").unwrap();
    let bin = out.ancestors()
        .find(|path| path.ends_with("build"))
        .and_then(|build| build.parent())
        .filter(|path| path.file_name() == Some(profile.as_os_str()))
        .expect("expected a Cargo profile directory above build/");
    let runtime = requiredPath("PICKPICK_CUDART");
    assert!(runtime.is_file() && runtime.ends_with("cudart64_13.dll"));
    for file in [dll, runtime] {
        let to = bin.join(file.file_name().unwrap());
        std::fs::copy(&file, &to).unwrap_or_else(|e| panic!("copy to {}: {e}", to.display()));
    }
}
