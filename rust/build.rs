use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Path, PathBuf},
};

fn main() {
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap();
    if target_os == "android" && std::env::var_os("CARGO_FEATURE_APP").is_some() {
        record_android_source_digest();
    }
    if target_os == "windows"
        && std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("gnu")
        && std::env::var_os("CARGO_FEATURE_SERVICE").is_some()
        && std::env::var_os("CARGO_FEATURE_APP").is_none()
    {
        // This library has no C exports. Prevent MinGW from exporting the WASM runtime.
        println!("cargo:rustc-cdylib-link-arg=-Wl,--exclude-all-symbols");
    }

    // The standalone service build has no Flutter bridge or desktop media
    // surface. Keep its native dependency footprint to the Rust crates alone.
    if std::env::var_os("CARGO_FEATURE_APP").is_none() {
        return;
    }

    // The encrypted-media C implementation (the same sources `CryptoDataSource`
    // links) is needed on iOS and macOS too: `desktop_media` exports the
    // `sp_stream_*` entry points and the build fails without it.
    if !matches!(target_os.as_str(), "windows" | "linux" | "ios" | "macos") {
        return;
    }
    let sources = [
        "crypto_core/sp_error.c",
        "crypto_core/sp_stream.c",
        "crypto_core/mp4_cenc.c",
        "crypto_core/sp_aes.c",
        "third_party/tiny_aes/aes.c",
    ];
    let mut build = cc::Build::new();
    build
        .include("../native/crypto_core")
        .std("c11")
        .pic(target_os == "linux")
        .flag_if_supported("/experimental:c11atomics")
        .define("CBC", "0")
        .define("CTR", "0")
        .define("ECB", "1");
    for source in sources {
        let path = format!("../native/{source}");
        println!("cargo:rerun-if-changed={path}");
        build.file(path);
    }
    println!("cargo:rerun-if-changed=../native/crypto_core");
    println!("cargo:rerun-if-changed=../native/third_party/tiny_aes");
    build.compile("sp_crypto_core");
}

fn record_android_source_digest() {
    let manifest_dir = PathBuf::from(std::env::var_os("CARGO_MANIFEST_DIR").unwrap());
    let workspace = manifest_dir.parent().unwrap();
    let mut files = [
        ".cargo/config.toml",
        "rust/Cargo.lock",
        "rust/Cargo.toml",
        "rust/build.rs",
    ]
    .map(|path| workspace.join(path))
    .to_vec();
    collect_rust_sources(&manifest_dir.join("src"), &mut files);

    println!("cargo:rerun-if-changed=src");
    for input in [
        "../.cargo/config.toml",
        "Cargo.lock",
        "Cargo.toml",
        "build.rs",
    ] {
        println!("cargo:rerun-if-changed={input}");
    }

    let mut inputs: Vec<_> = files
        .into_iter()
        .map(|path| {
            let relative = path
                .strip_prefix(workspace)
                .unwrap()
                .to_str()
                .unwrap()
                .replace('\\', "/");
            (relative, path)
        })
        .collect();
    inputs.sort_unstable_by(|left, right| left.0.cmp(&right.0));

    // Keep the input set and encoding in sync with androidRustSourceDigest in Gradle.
    let mut digest = Sha256::new();
    for (relative, path) in inputs {
        digest.update(relative.as_bytes());
        digest.update([0]);
        digest
            .update(fs::read(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display())));
        digest.update([0]);
    }
    println!(
        "cargo:rustc-env=FQAPP_ANDROID_RUST_SOURCE_SHA256={:x}",
        digest.finalize()
    );
}

fn collect_rust_sources(directory: &Path, files: &mut Vec<PathBuf>) {
    for entry in
        fs::read_dir(directory).unwrap_or_else(|error| panic!("{}: {error}", directory.display()))
    {
        let entry = entry.unwrap();
        let path = entry.path();
        let kind = entry.file_type().unwrap();
        if kind.is_dir() {
            collect_rust_sources(&path, files);
        } else if kind.is_file() && path.extension().is_some_and(|extension| extension == "rs") {
            files.push(path);
        }
    }
}
