use std::env;
use std::path::{Path, PathBuf};

fn emit_link(lib_path: &Path) {
    if let Some(dir) = lib_path.parent() {
        println!("cargo:rustc-link-search=native={}", dir.display());
        println!("cargo:rustc-link-lib=static=tky_rt");
    }
}

fn main() {
    println!("cargo:rerun-if-env-changed=TKY_RT_LIB_PATH");
    println!("cargo:rerun-if-env-changed=TKY_NATIVE_LIB_DIR");

    if let Ok(path) = env::var("TKY_RT_LIB_PATH") {
        let p = PathBuf::from(&path);
        if p.is_file() {
            println!("cargo:rerun-if-changed={}", p.display());
            emit_link(&p);
            return;
        }
    }

    if let Ok(dir) = env::var("TKY_NATIVE_LIB_DIR") {
        let p = PathBuf::from(&dir).join("libtky_rt.a");
        if p.is_file() {
            println!("cargo:rerun-if-changed={}", p.display());
            emit_link(&p);
        }
    }
}
