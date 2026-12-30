// version: 1.3
// author: wilbur
// decription: Link the required JPEG and analysis bridges, track the shared JPEG warning and budget headers and validate SIMD configuration for MSVC.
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
    assert_eq!(env::var("TARGET").as_deref(), Ok("x86_64-pc-windows-msvc"), "Windows bridge requires the x64 MSVC Rust target");
    assert!(env::var_os("INCLUDE").is_some(), "run vcvars64.bat first");
    let lib = requiredPath("PICKPICK_LIBJPEG_LIB");
    let include = requiredPath("PICKPICK_LIBJPEG_INCLUDE");
    let src = requiredPath("PICKPICK_LIBJPEG_SRC");
    assert!(lib.is_file() && lib.ends_with("libjpeg-turbo.lib"), "expected libjpeg-turbo.lib: {}", lib.display());
    for header in [
        include.join("jconfig.h"),
        include.join("jconfigint.h"),
        src.join("jpeglib.h"),
        src.join("jmorecfg.h"),
        src.join("jerror.h"),
    ] {
        assert!(header.is_file(), "missing JPEG header {}", header.display());
    }
    let config = std::fs::read_to_string(include.join("jconfig.h")).expect("read JPEG jconfig.h");
    assert!(config.lines().any(|line| line.split_whitespace().eq(["#define", "LIBJPEG_TURBO_VERSION_NUMBER", "3001002"])),
        "expected libjpeg-turbo 3.1.2");
    assert!(config.lines().any(|line| line.split_whitespace().eq(["#define", "WITH_SIMD", "1"])),
        "expected NASM SIMD libjpeg-turbo");
    let configInt = std::fs::read_to_string(include.join("jconfigint.h")).expect("read JPEG jconfigint.h");
    assert!(configInt.lines().any(|line| line.split_whitespace().eq(["#define", "THREAD_LOCAL", "__declspec(thread)"])),
        "expected MSVC thread-local SIMD dispatch");
    // Fail before invoking the C/C++ compiler when a required bridge/runtime is absent.
    let native = requiredPath("PICKPICK_BRIDGE_DIR");
    let dll = native.join("pickpick_bridge.dll");
    let import = native.join("pickpick_bridge.lib");
    for file in [&dll, &import] {
        assert!(file.is_file(), "missing {}", file.display());
        println!("cargo:rerun-if-changed={}", file.display());
    }
    let runtime = requiredPath("PICKPICK_CUDART");
    assert!(runtime.is_file() && runtime.ends_with("cudart64_13.dll"), "expected cudart64_13.dll: {}", runtime.display());
    let bridgeHeaders = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap()).join("../../native/bridge");
    for name in ["jpeg_orientation.h", "jpeg_warning.h", "jpeg_decode_budget.h"] {
        let header = bridgeHeaders.join(name);
        assert!(header.is_file(), "missing {}", header.display());
        println!("cargo:rerun-if-changed={}", header.display());
    }
    let mut bridge = cc::Build::new();
    bridge
        .file("native/jpeg_decode.c")
        .include(&include)
        .include(&src)
        .include(bridgeHeaders)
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
    for file in [dll, runtime] {
        let to = bin.join(file.file_name().unwrap());
        std::fs::copy(&file, &to).unwrap_or_else(|e| panic!("copy to {}: {e}", to.display()));
    }
}
