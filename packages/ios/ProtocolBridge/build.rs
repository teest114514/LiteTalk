fn main() {
    println!("cargo:rerun-if-changed=src/keychain.c");
    println!("cargo:rerun-if-changed=src/wxgf_decode.c");
    let os = std::env::var("CARGO_CFG_TARGET_OS");
    if matches!(os.as_deref(), Ok("ios" | "macos")) {
        cc::Build::new()
            .file("src/wxgf_decode.c")
            .compile("xm_wxgf");
        for framework in ["VideoToolbox", "CoreMedia", "CoreVideo", "CoreFoundation"] {
            println!("cargo:rustc-link-lib=framework={framework}");
        }
    }
    if os.as_deref() == Ok("ios") {
        cc::Build::new()
            .file("src/keychain.c")
            .compile("xm_keychain");
        println!("cargo:rustc-link-lib=framework=Security");
    }
}
