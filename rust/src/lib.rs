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
//   upstream  - signed HTTP access, device rotation, DH/CM key exchange
//   device    - persistent device pool + registration
//   sign      - request signing primitives
//
// See docs/migration/rust-migration-contracts.md for the behaviour contract and
// docs/rust-migration-progress.md for the current verification state.

#[cfg(feature = "app")]
pub mod api;
pub mod config;
pub mod core_log;
pub mod crypto;
#[cfg(any(test, source_handlers))]
pub mod device;
#[cfg(any(test, source_handlers))]
pub(crate) use device::pool_crypto;
#[cfg(not(target_os = "wasi"))]
pub mod dispatch;
pub mod endpoints;
pub mod error;
#[cfg(any(test, source_handlers))]
pub mod filter;
pub mod json;
#[cfg(not(target_os = "wasi"))]
mod network;
#[cfg(all(
    target_os = "android",
    any(feature = "novel-android-fanqie", feature = "novel-android-shuqi")
))]
mod novel_android;
#[cfg(target_os = "wasi")]
mod novel_guest;
#[cfg(any(
    target_os = "wasi",
    feature = "novel-android-fanqie",
    feature = "novel-android-shuqi"
))]
mod novel_profile;
#[cfg(any(test, source_handlers))]
#[path = "novel_guest/source_config.rs"]
pub mod novel_source_config;
#[cfg(all(not(target_os = "wasi"), any(feature = "app", feature = "service")))]
mod novel_wasm;
#[cfg(not(any(test, source_handlers)))]
#[path = "device/pool_crypto.rs"]
mod pool_crypto;
#[cfg(feature = "app")]
pub mod server;
#[cfg(feature = "service")]
pub mod service;
#[cfg(any(test, source_handlers))]
pub mod sign;
#[cfg(not(target_os = "wasi"))]
pub mod static_files;
pub mod timeutil;
#[cfg(any(test, source_handlers))]
pub mod upstream;
#[cfg(not(any(test, source_handlers)))]
mod upstream {
    #[path = "budget.rs"]
    pub(crate) mod budget;
}

#[cfg(feature = "app")]
mod frb_generated;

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
