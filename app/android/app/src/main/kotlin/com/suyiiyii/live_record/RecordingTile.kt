package com.suyiiyii.live_record

import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

// The foreground service also runs for a stopped bean (backfill). Never infer
// that the bean is recording from the service or its last disconnected report.
internal fun tileRecording(ble: Boolean, mic: Boolean, connected: Boolean, bean: Boolean,
                          recording: Boolean?, paused: Boolean): Boolean? = when {
    !ble -> mic
    !connected -> null
    paused -> false
    bean -> recording
    else -> true
}

internal fun tileSubtitle(active: Boolean?, board: Boolean) = when (active) {
    null -> R.string.tile_disconnected
    true -> if (board) R.string.chip_recording else R.string.tile_stop
    false -> R.string.tile_start
}

class RecordingTile : TileService() {
    private val handler = Handler(Looper.getMainLooper())
    private val refresh = object : Runnable {
        override fun run() {
            val tile = qsTile ?: return
            val b = RecorderService.bean
            val board = RecorderService.link
            val micOn = RecorderService.slicer != null
            val hasEnabledHw = runCatching {
                BoundDeviceStore.list(RecordingAccount.prefs(this@RecordingTile)).any { it.enabled }
            }.getOrDefault(false)
            // When phone mic is running (including concurrent with hardware), tile reflects & toggles phone mic;
            // otherwise when enabled hardware is bound, reflect primary hardware status.
            val ble = !micOn && (hasEnabledHw || b != null || board != null)
            val active = tileRecording(ble, micOn,
                b?.connected ?: (board?.state?.get("code") == "connected"), b != null,
                b?.hw?.get("recording") as? Boolean,
                (b?.pausedUntil ?: board?.pausedUntil ?: 0L) > System.currentTimeMillis())
            tile.state = if (active == true) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
            tile.subtitle = getString(tileSubtitle(active, ble && board != null))
            tile.updateTile()
            handler.postDelayed(this, 1000)
        }
    }

    override fun onStartListening() {
        super.onStartListening()
        handler.removeCallbacks(refresh)
        refresh.run()
    }

    override fun onStopListening() {
        handler.removeCallbacks(refresh)
        super.onStopListening()
    }

    @Suppress("DEPRECATION")
    override fun onClick() {
        super.onClick()
        // Use a private alias. The exported launcher accepts shares, never commands.
        val intent = Intent().setClassName(this, TILE_ENTRY)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 0, intent, PendingIntent.FLAG_IMMUTABLE))
        } else startActivityAndCollapse(intent)
    }
}

internal const val TILE_ENTRY = "com.suyiiyii.live_record.RecordingTileEntry"
