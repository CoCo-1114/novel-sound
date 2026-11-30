fn main() {
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap();
    // Provider handlers belong to the source builds and the direct-source test harness.
    // Every platform's Flutter application routes source requests to ZIPs.
    println!("cargo:rustc-check-cfg=cfg(legacy_catalog_handlers)");
    println!("cargo:rustc-check-cfg=cfg(source_handlers)");
    if target_os == "wasi"
        || [
            "SOURCE_TESTS",
            "NOVEL_ANDROID_FANQIE",
            "NOVEL_ANDROID_SHUQI",
        ]
        .iter()
        .any(|feature| std::env::var_os(format!("CARGO_FEATURE_{feature}")).is_some())
    {
        println!("cargo:rustc-cfg=source_handlers");
    }
    let legacy_catalog_handlers = match target_os.as_str() {
        "wasi" => std::env::var_os("CARGO_FEATURE_NOVEL_WASM_FANQIE").is_some(),
        "android" => {
            std::env::var_os("CARGO_FEATURE_SOURCE_TESTS").is_some()
                || std::env::var_os("CARGO_FEATURE_NOVEL_ANDROID_FANQIE").is_some()
        }
        _ => std::env::var_os("CARGO_FEATURE_SOURCE_TESTS").is_some(),
    };
    if legacy_catalog_handlers {
        println!("cargo:rustc-cfg=legacy_catalog_handlers");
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
