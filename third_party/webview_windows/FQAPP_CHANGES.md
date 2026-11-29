Based on webview_windows 0.4.0, copyright jnschulze and contributors (see LICENSE).

The local fork adds named WebView2 profiles, an HTTPS navigation allowlist, and
a URL-scoped cookie query for login. A source uses its own profile and the cookie
scope declared by its installed module.

The Windows build uses standard C++20 coroutines instead of MSVC /await, which
selects the retired coroutine TS and fails with Visual Studio 2026.
