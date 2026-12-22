//! Builds the SwiftUI views (swift/NexMusic.swift) into a static library
//! linked into this crate on macOS. Nothing is built for the other
//! platforms, which use the app's own NSH views.

use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=swift/NexMusic.swift");
    println!("cargo:rerun-if-changed=swift/NexMusicStore.swift");
    println!("cargo:rerun-if-changed=swift/NexMusicSearch.swift");
    println!("cargo:rerun-if-changed=swift/NexMusicContent.swift");
    println!("cargo:rerun-if-changed=swift/NexLyricsMetal.swift");
    println!("cargo:rerun-if-changed=swift/NexAudioVisual.swift");
    println!("cargo:rerun-if-changed=swift/NexMusicPlayer.swift");
    println!("cargo:rerun-if-changed=swift/NexVariableBlur.swift");
    println!("cargo:rerun-if-changed=swift/NexMarqueeText.swift");
    println!("cargo:rerun-if-changed=swift/NexForwardLabel.swift");
    println!("cargo:rerun-if-changed=build.rs");
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    let out = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_else(|_| "aarch64".into());
    let swift_arch = match arch.as_str() {
        "aarch64" => "arm64",
        "x86_64" => "x86_64",
        other => other,
    };
    let target = format!("{swift_arch}-apple-macosx14.0");
    let manifest = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let sources = [
        manifest.join("swift").join("NexMusic.swift"),
        manifest.join("swift").join("NexMusicStore.swift"),
        manifest.join("swift").join("NexMusicSearch.swift"),
        manifest.join("swift").join("NexMusicContent.swift"),
        manifest.join("swift").join("NexLyricsMetal.swift"),
        manifest.join("swift").join("NexAudioVisual.swift"),
        manifest.join("swift").join("NexMusicPlayer.swift"),
        manifest.join("swift").join("NexVariableBlur.swift"),
        manifest.join("swift").join("NexMarqueeText.swift"),
        manifest.join("swift").join("NexForwardLabel.swift"),
    ];
    let library = out.join("libnexmusic.a");
    let swiftc = env::var("SWIFTC").unwrap_or_else(|_| "swiftc".into());
    let status = Command::new(&swiftc)
        .arg("-emit-library")
        .arg("-static")
        .arg("-parse-as-library")
        .arg("-O")
        .arg("-target")
        .arg(&target)
        .arg("-module-name")
        .arg("NexMusic")
        .arg("-o")
        .arg(&library)
        .args(&sources)
        .status()
        .unwrap_or_else(|e| panic!("could not run {swiftc}: {e}"));
    if !status.success() {
        panic!("swiftc failed to build the SwiftUI views");
    }
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=nexmusic");
    println!("cargo:rustc-link-search=native=/usr/lib/swift");
    println!("cargo:rustc-link-lib=framework=SwiftUI");
    println!("cargo:rustc-link-lib=framework=AppKit");
    println!("cargo:rustc-link-lib=framework=Foundation");
    println!("cargo:rustc-link-lib=framework=Combine");
    println!("cargo:rustc-link-lib=framework=Metal");
    println!("cargo:rustc-link-lib=framework=MetalKit");
    println!("cargo:rustc-link-lib=framework=QuartzCore");
    println!("cargo:rustc-link-lib=framework=CoreImage");
    println!("cargo:rustc-link-lib=framework=CoreText");
    println!("cargo:rustc-link-lib=framework=CoreGraphics");
    println!("cargo:rustc-link-lib=framework=AudioToolbox");
    println!("cargo:rustc-link-lib=framework=Accelerate");
    println!("cargo:rustc-link-lib=framework=AVFoundation");
}
