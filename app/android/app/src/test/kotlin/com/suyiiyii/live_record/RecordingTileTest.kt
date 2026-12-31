package com.suyiiyii.live_record

import org.junit.Assert.assertEquals
import org.junit.Test

class RecordingTileTest {
    @Test fun stateFollowsSelectedSource() {
        assertEquals(true, tileRecording(false, true, false, false, null, false))
        assertEquals(false, tileRecording(false, false, true, true, true, false))
        assertEquals(null, tileRecording(true, true, false, true, true, false))
        assertEquals(false, tileRecording(true, false, true, true, false, false))
        assertEquals(true, tileRecording(true, false, true, true, true, false))
        assertEquals(false, tileRecording(true, false, true, true, true, true))
        assertEquals(true, tileRecording(true, false, true, false, null, false))
    }
}
