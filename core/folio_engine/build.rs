use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

fn command_succeeds(program: &Path, arg: &str) -> bool {
    Command::new(program)
        .arg(arg)
        .output()
        .is_ok_and(|out| out.status.success())
}

fn resolve_c_toolchain() -> Option<(PathBuf, Vec<String>, PathBuf)> {
    let is_wasm = env::var("CARGO_CFG_TARGET_ARCH").as_deref() == Ok("wasm32");
    if !is_wasm {
        return Some((PathBuf::from("cc"), Vec::new(), PathBuf::from("ar")));
    }

    if let Ok(wasi_sdk) = env::var("WASI_SDK_PATH") {
        let sdk_dir = PathBuf::from(wasi_sdk);
        let clang = sdk_dir.join("bin/wasm32-wasip2-clang");
        let ar = sdk_dir.join("bin/llvm-ar");
        let sysroot = sdk_dir.join("share/wasi-sysroot");
        if clang.exists() && ar.exists() {
            return Some((
                clang,
                vec![
                    "--target=wasm32-wasip2".to_string(),
                    format!("--sysroot={}", sysroot.display()),
                ],
                ar,
            ));
        }
    }

    let cc = env::var_os("CC_wasm32_wasip2")
        .or_else(|| env::var_os("CC_wasm32_wasi"))
        .map_or_else(|| PathBuf::from("wasm32-wasip2-clang"), PathBuf::from);
    if !command_succeeds(&cc, "--version") {
        return None;
    }

    let ar = env::var_os("AR_wasm32_wasip2")
        .or_else(|| env::var_os("AR_wasm32_wasi"))
        .map_or_else(|| PathBuf::from("llvm-ar"), PathBuf::from);
    if !command_succeeds(&ar, "--version") {
        return None;
    }

    Some((cc, vec!["--target=wasm32-wasip2".to_string()], ar))
}

fn main() {
    println!("cargo:rerun-if-env-changed=WASI_SDK_PATH");
    println!("cargo:rerun-if-env-changed=CC_wasm32_wasip2");
    println!("cargo:rerun-if-env-changed=AR_wasm32_wasip2");

    let Some((cc_bin, target_flags, ar_bin)) = resolve_c_toolchain() else {
        return;
    };

    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let repo_root = manifest_dir.join("../..");
    let cmark_root = repo_root.join("third_party/cmark_gfm");
    let spec_root = repo_root.join("third_party/markdown_spec");
    let src_dir = cmark_root.join("src");
    let ext_dir = cmark_root.join("extensions");
    if !src_dir.join("cmark-gfm.h").exists() || !spec_root.join("gfm_spec.txt").exists() {
        let updater = repo_root.join("tools/update_markdown_spec.py");
        if updater.exists() {
            let status = Command::new("python3")
                .arg(&updater)
                .status()
                .expect("Failed to execute tools/update_markdown_spec.py");
            assert!(
                status.success(),
                "tools/update_markdown_spec.py failed to fetch upstream cmark-gfm sources"
            );
        }
    }
    if !src_dir.exists() {
        return;
    }

    println!("cargo:rerun-if-changed={}", src_dir.display());
    println!("cargo:rerun-if-changed={}", ext_dir.display());

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let mut obj_files = Vec::new();

    for dir in [&src_dir, &ext_dir] {
        let entries = fs::read_dir(dir).expect("Failed to read cmark_gfm directory");
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|s| s.to_str()) != Some("c") {
                continue;
            }
            if path.file_name().and_then(|s| s.to_str()) == Some("main.c") {
                continue;
            }
            let stem = path
                .file_stem()
                .and_then(|s| s.to_str())
                .expect("valid C file stem");
            let obj_path = out_dir.join(format!("cmark_{stem}.o"));
            let status = Command::new(&cc_bin)
                .args(&target_flags)
                .args([
                    "-std=c99",
                    "-O2",
                    "-DCMARK_GFM_STATIC_DEFINE",
                    "-DCMARK_GFM_EXTENSIONS_STATIC_DEFINE",
                    "-Wno-unused-parameter",
                    "-I",
                ])
                .arg(&src_dir)
                .arg("-I")
                .arg(&ext_dir)
                .arg("-c")
                .arg(&path)
                .arg("-o")
                .arg(&obj_path)
                .status()
                .expect("Failed to invoke C compiler for cmark_gfm");
            assert!(
                status.success(),
                "C compiler failed compiling {}",
                path.display()
            );
            obj_files.push(obj_path);
        }
    }

    let lib_path = out_dir.join("libcmark_gfm_cargo.a");
    let _ = fs::remove_file(&lib_path);
    let status = Command::new(&ar_bin)
        .arg("rcs")
        .arg(&lib_path)
        .args(&obj_files)
        .status()
        .expect("Failed to invoke archiver for libcmark_gfm_cargo.a");
    assert!(
        status.success(),
        "archiver failed creating libcmark_gfm_cargo.a"
    );

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=cmark_gfm_cargo");
}
