package com.fqapp.fqapp

/** Default means the app's Chinese voice, consistently for preview and files. */
internal fun selectSystemTtsVoice(
    name: String?,
    chinese: () -> Boolean,
    named: (String) -> Boolean,
): Boolean = if (name.isNullOrBlank()) chinese() else named(name)
