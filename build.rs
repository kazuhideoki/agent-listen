fn main() {
    for path in ["macos/tap.m", "macos/apps.m"] {
        println!("cargo:rerun-if-changed={path}");
    }
    cc::Build::new()
        .files(["macos/tap.m", "macos/apps.m"])
        .flag("-fblocks")
        .flag("-fobjc-arc")
        .compile("capture");
    for name in ["Foundation", "CoreAudio", "AppKit", "AVFoundation"] {
        println!("cargo:rustc-link-lib=framework={name}");
    }
}
