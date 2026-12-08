fn main() {
    #[cfg(target_os = "macos")]
    {
        println!("cargo:rerun-if-changed=src/macos_window.m");
        cc::Build::new()
            .file("src/macos_window.m")
            .flag("-fobjc-arc")
            .compile("macos_window");
        println!("cargo:rustc-link-lib=framework=AppKit");
    }
}
