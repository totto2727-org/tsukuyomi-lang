fn main() {
    println!("cargo:rerun-if-changed=c/grammar_link.c");
    if std::env::var("CARGO_CFG_TARGET_OS").ok().as_deref() != Some("macos") {
        println!("cargo:rustc-link-lib=dylib=dl");
    }
    cc::Build::new()
        .file("c/grammar_link.c")
        .warnings(true)
        .extra_warnings(false)
        .compile("tky_ts_link");
}
