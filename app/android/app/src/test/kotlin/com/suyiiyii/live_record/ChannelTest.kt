package com.suyiiyii.live_record

import org.junit.Assert.assertEquals
import org.junit.Test

/** The native switches of each build. app.yml runs this once per channel, with its -Pdart-defines and LR_TEST_CHANNEL. */
class ChannelTest {
    @Test
    fun switches() {
        // STORE: leftovers wait for the person and the battery exemption is not asked for directly (Play's rules)
        val (store, selfUpdate) = when (val channel = System.getenv("LR_TEST_CHANNEL") ?: "github") {
            "github" -> false to true
            "store" -> true to false
            "fdroid" -> false to false
            else -> error(channel)
        }
        assertEquals(store, BuildConfig.STORE)
        assertEquals(selfUpdate, BuildConfig.SELF_UPDATE)
    }
}
