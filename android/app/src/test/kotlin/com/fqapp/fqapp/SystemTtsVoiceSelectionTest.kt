package com.fqapp.fqapp

import org.junit.Assert.*
import org.junit.Test

class SystemTtsVoiceSelectionTest {
    @Test fun unsetVoiceSelectsChineseEvenIfEngineDefaultsToEnglish() {
        for (name in listOf(null, "", " ")) {
            var selected = "en-US"
            assertTrue(selectSystemTtsVoice(name,
                chinese = { selected = "zh-CN"; true },
                named = { selected = it; true },
            ))
            assertEquals("zh-CN", selected)
        }
    }

    @Test fun missingChineseDoesNotSilentlyUseEnglish() {
        var namedCalled = false
        assertFalse(selectSystemTtsVoice(null,
            chinese = { false },
            named = { namedCalled = true; true },
        ))
        assertFalse(namedCalled)
    }

    @Test fun explicitVoiceIsPreservedAndMissingVoiceFails() {
        var chineseCalled = false
        val select: (String) -> Boolean = { it == "chosen-voice" }
        assertTrue(selectSystemTtsVoice("chosen-voice",
            chinese = { chineseCalled = true; true }, named = select))
        assertFalse(selectSystemTtsVoice("missing",
            chinese = { chineseCalled = true; true }, named = select))
        assertFalse(chineseCalled)
    }
}
