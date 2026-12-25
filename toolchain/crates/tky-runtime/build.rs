use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let csrc_dir = manifest_dir.join("csrc");
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());

    println!(
        "cargo:rerun-if-changed={}",
        csrc_dir.join("tky_rt.h").display()
    );
    println!(
        "cargo:rerun-if-changed={}",
        csrc_dir.join("tky_rt.c").display()
    );
    println!(
        "cargo:rerun-if-changed={}",
        csrc_dir.join("tky_ctx_switch.S").display()
    );

    let rt_obj = out_dir.join("tky_rt.o");
    let ctx_obj = out_dir.join("tky_ctx_switch.o");
    let lib_path = out_dir.join("libtky_rt.a");

    let cc = env::var("CC")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            if PathBuf::from("/usr/bin/clang").exists() {
                "/usr/bin/clang".to_string()
            } else {
                "clang".to_string()
            }
        });
    let status = Command::new(&cc)
        .args([
            "-std=c11",
            "-O2",
            "-Wall",
            "-Wextra",
            "-Wno-unused-parameter",
            "-Werror=unused-variable",
            "-Werror=unused-label",
            "-Werror=unused-function",
            "-c",
        ])
        .arg(csrc_dir.join("tky_rt.c"))
        .arg("-o")
        .arg(&rt_obj)
        .status()
        .expect("failed to run clang on tky_rt.c");
    assert!(status.success(), "clang failed on tky_rt.c");

    let status = Command::new(&cc)
        .args(["-O2", "-c"])
        .arg(csrc_dir.join("tky_ctx_switch.S"))
        .arg("-o")
        .arg(&ctx_obj)
        .status()
        .expect("failed to run clang on tky_ctx_switch.S");
    assert!(status.success(), "clang failed on tky_ctx_switch.S");

    let status = Command::new("ar")
        .args(["rcs"])
        .arg(&lib_path)
        .arg(&rt_obj)
        .arg(&ctx_obj)
        .status()
        .expect("failed to run ar");
    assert!(status.success(), "ar failed to create libtky_rt.a");

    println!("cargo:rustc-env=TKY_RT_INCLUDE_DIR={}", csrc_dir.display());
    println!("cargo:rustc-env=TKY_RT_LIB_PATH={}", lib_path.display());
    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=tky_rt");
}
