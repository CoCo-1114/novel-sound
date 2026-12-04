// fqapi_core - the Rust native core for the fqapp Android client.
//
// NOTE: flutter_rust_bridge must be able to find its generated module
// declaration in this file; it is declared explicitly below so code generation
// is a no-op on lib.rs. Keep this file free of inner (`//!`) crate docs: the
// generator inserts its declaration as the first line, and an inner doc comment
// after an item is a compile error (E0753).
//
// Layering:
//   api       - flutter_rust_bridge surface (transport for the Flutter app)
//   dispatch  - the single request dispatcher shared by FFI and loopback HTTP
//   endpoints - route table and business handlers
#[cfg(feature = "app")]
pub mod api;
pub mod config;
pub mod core_log;
mod crypto;
#[cfg(not(target_os = "wasi"))]
pub mod dispatch;
pub mod endpoints;
#[cfg(feature = "app")]
mod frb_generated;
#[cfg(not(target_os = "wasi"))]
mod network;
#[cfg(all(not(target_os = "wasi"), any(feature = "app", feature = "service")))]
mod novel_wasm;
mod pool_crypto;
mod request_budget;
#[cfg(feature = "app")]
pub mod server;
#[cfg(feature = "service")]
pub mod service;
#[cfg(not(target_os = "wasi"))]
pub mod static_files;
pub mod timeutil;

/// Keeps the source digest in the shared object even after Android strips symbols.
#[cfg(all(target_os = "android", feature = "app"))]
#[no_mangle]
pub extern "C" fn fqapp_android_rust_source_digest() -> *const u8 {
    concat!(
        "FQAPP_ANDROID_RUST_SOURCE_SHA256=",
        env!("FQAPP_ANDROID_RUST_SOURCE_SHA256"),
        "\0"
    )
    .as_ptr()
}

#[cfg(all(test, feature = "app"))]
mod network_proxy_tests;

// 桌面播放器在 macOS 上也要能起本地回环服务，`fq_desktop_media_*` 才会被导出；
// 漏掉 macos 时 dylib 里没有这些符号，macOS 端 FFI 一调就崩（#489）。
#[cfg(all(
    feature = "app",
    any(
        target_os = "windows",
        target_os = "linux",
        target_os = "ios",
        target_os = "macos"
    )
))]
mod desktop_fetch;
#[cfg(all(
    feature = "app",
    any(
        target_os = "windows",
        target_os = "linux",
        target_os = "ios",
        target_os = "macos"
    )
))]
mod desktop_media;
