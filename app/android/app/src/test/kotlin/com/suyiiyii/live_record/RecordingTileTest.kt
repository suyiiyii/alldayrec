package com.suyiiyii.live_record

import org.junit.Assert.assertEquals
import org.junit.Test

class RecordingTileTest {
    @Test fun restoringActivityNeverReplaysATileOrShareEvenWithoutHistoryFlag() {
        val history = android.content.Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY
        assertEquals(true, isFreshLaunch(restored = false, flags = 0))
        assertEquals(false, isFreshLaunch(restored = true, flags = 0))
        assertEquals(false, isFreshLaunch(restored = false, flags = history))
        assertEquals(false, isFreshLaunch(restored = true, flags = history))
    }

    @Test fun boardCannotPromiseAStop() {
        assertEquals(R.string.chip_recording, tileSubtitle(true, board = true))
        assertEquals(R.string.tile_stop, tileSubtitle(true, board = false))
        assertEquals(R.string.tile_start, tileSubtitle(false, board = true))
    }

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
