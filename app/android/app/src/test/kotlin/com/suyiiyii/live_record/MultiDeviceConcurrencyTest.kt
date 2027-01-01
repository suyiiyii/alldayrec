package com.suyiiyii.live_record

import android.content.SharedPreferences
import android.content.pm.ServiceInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class MultiDeviceConcurrencyTest {
    @get:Rule val tmp = TemporaryFolder()

    private class MemPrefs : SharedPreferences {
        val data = LinkedHashMap<String, Any?>()
        override fun getAll(): MutableMap<String, *> = LinkedHashMap(data)
        override fun getString(key: String, defValue: String?): String? = data[key] as? String ?: defValue
        @Suppress("UNCHECKED_CAST")
        override fun getStringSet(key: String, defValues: MutableSet<String>?): MutableSet<String>? =
            (data[key] as? Set<String>)?.toMutableSet() ?: defValues
        override fun getInt(key: String, defValue: Int): Int = data[key] as? Int ?: defValue
        override fun getLong(key: String, defValue: Long): Long = data[key] as? Long ?: defValue
        override fun getFloat(key: String, defValue: Float): Float = data[key] as? Float ?: defValue
        override fun getBoolean(key: String, defValue: Boolean): Boolean = data[key] as? Boolean ?: defValue
        override fun contains(key: String): Boolean = data.containsKey(key)
        override fun edit(): SharedPreferences.Editor = object : SharedPreferences.Editor {
            private val ops = ArrayList<() -> Unit>()
            override fun putString(k: String, v: String?) = apply { ops += { if (v == null) data.remove(k) else data[k] = v } }
            override fun putStringSet(k: String, v: MutableSet<String>?) = apply { ops += { if (v == null) data.remove(k) else data[k] = v.toSet() } }
            override fun putInt(k: String, v: Int) = apply { ops += { data[k] = v } }
            override fun putLong(k: String, v: Long) = apply { ops += { data[k] = v } }
            override fun putFloat(k: String, v: Float) = apply { ops += { data[k] = v } }
            override fun putBoolean(k: String, v: Boolean) = apply { ops += { data[k] = v } }
            override fun remove(k: String) = apply { ops += { data.remove(k) } }
            override fun clear() = apply { ops += { data.clear() } }
            override fun commit(): Boolean { ops.forEach { it() }; return true }
            override fun apply() { commit() }
        }
        override fun registerOnSharedPreferenceChangeListener(l: SharedPreferences.OnSharedPreferenceChangeListener?) {}
        override fun unregisterOnSharedPreferenceChangeListener(l: SharedPreferences.OnSharedPreferenceChangeListener?) {}
    }

    @Test
    fun slicerPhoneMicFileNamesNeverCarryHardwareTag() {
        val plain = Slicer.piecePartName(1_700_000_000_000L, 0)
        val gained = Slicer.piecePartName(1_700_000_005_000L, 6)
        assertEquals("1700000000000.part", plain)
        assertEquals("1700000005000_g6.part", gained)
        assertFalse(plain.contains("@"))
        assertFalse(gained.contains("@"))

        val dir = tmp.newFolder()
        val mic = File(dir, "1700000000000.ogg").apply { writeBytes(byteArrayOf(1)) }
        val at = "@"
        val beanA = File(dir, "1700000000000${at}D3200-1111.ogg").apply { writeBytes(byteArrayOf(1)) }
        val lrB = File(dir, "1700000000000${at}LR-P1-2222.ogg").apply { writeBytes(byteArrayOf(1)) }
        assertEquals("", Uploader.deviceOf(mic))
        assertEquals("D3200-1111", Uploader.deviceOf(beanA))
        assertEquals("LR-P1-2222", Uploader.deviceOf(lrB))
    }

    @Test
    fun uploaderPrioritizesAnyDeviceLiveAheadOfAnyDeviceBacklog() {
        val dir = tmp.newFolder()
        val now = 1_800_000_000_000L
        val backlogA1 = File(dir, "${now - 3_600_000L}@D3200-AAAA.ogg").apply { writeBytes(byteArrayOf(1)) }
        val backlogA2 = File(dir, "${now - 3_595_000L}@D3200-AAAA.ogg").apply { writeBytes(byteArrayOf(1)) }
        val oldMic = File(dir, "${now - 1_800_000L}.ogg").apply { writeBytes(byteArrayOf(1)) }
        val liveMic = File(dir, "${now - 10_000L}.ogg").apply { writeBytes(byteArrayOf(1)) }
        val liveB = File(dir, "${now - 8_000L}@LR-P1-BBBB.ogg").apply { writeBytes(byteArrayOf(1)) }
        val liveA = File(dir, "${now - 5_000L}@D3200-AAAA.ogg").apply { writeBytes(byteArrayOf(1)) }

        val ordered = Uploader.prioritizeQueue(
            q = Uploader.queue(dir),
            holdOf = { dev -> if (dev == "D3200-AAAA") now - 15_000L else null },
            liveFromOf = { dev -> if (dev == "LR-P1-BBBB") now - 20_000L else null },
            nowMs = now,
        )
        assertEquals(
            listOf(liveMic.name, liveB.name, liveA.name, backlogA1.name, backlogA2.name, oldMic.name),
            ordered.map { it.name },
        )
    }

    @Test
    fun beanWifiMutexAllowsOnlyOneBeanAtATime() {
        BeanWifiMutex.reset()
        try {
            assertNull(BeanWifiMutex.holder())
            assertTrue(BeanWifiMutex.tryAcquire("D3200-AAAA"))
            assertEquals("D3200-AAAA", BeanWifiMutex.holder())
            assertFalse(BeanWifiMutex.isBusyFor("D3200-AAAA"))
            assertTrue(BeanWifiMutex.isBusyFor("D3200-BBBB"))

            // Second bean refused cleanly; re-entrant acquire by owner allowed
            assertFalse(BeanWifiMutex.tryAcquire("D3200-BBBB"))
            assertTrue(BeanWifiMutex.tryAcquire("D3200-AAAA"))

            // Non-owner cannot release
            BeanWifiMutex.release("D3200-BBBB")
            assertEquals("D3200-AAAA", BeanWifiMutex.holder())

            // Owner releases -> second bean can acquire
            BeanWifiMutex.release("D3200-AAAA")
            assertNull(BeanWifiMutex.holder())
            assertTrue(BeanWifiMutex.tryAcquire("D3200-BBBB"))
            assertEquals("D3200-BBBB", BeanWifiMutex.holder())
        } finally {
            BeanWifiMutex.reset()
        }
    }

    @Test
    fun boundDeviceStoreMigratesLegacySingleSourceWithoutUnexpectedAutoStart() {
        // Case 1: Legacy user with stopped phone mic
        val p1 = MemPrefs().apply {
            edit().putString("source", "mic").putBoolean("active", false).commit()
        }
        BoundDeviceStore.ensureMigrated(p1)
        assertFalse(BoundDeviceStore.isMicEnabled(p1))
        assertTrue(BoundDeviceStore.list(p1).isEmpty())

        // Case 2: Legacy user with active phone mic
        val p2 = MemPrefs().apply {
            edit().putString("source", "mic").putBoolean("active", true).commit()
        }
        BoundDeviceStore.ensureMigrated(p2)
        assertTrue(BoundDeviceStore.isMicEnabled(p2))
        assertTrue(BoundDeviceStore.list(p2).isEmpty())

        // Case 3: Legacy user with 1 bound D3200 active on BLE
        val p3 = MemPrefs().apply {
            edit().putString("source", "ble").putBoolean("active", true)
                .putString("bleName", "D3200-1111").putString("bleAddress", "AA:BB:CC:DD:EE:01").commit()
        }
        BoundDeviceStore.ensureMigrated(p3)
        assertFalse(BoundDeviceStore.isMicEnabled(p3))
        val d3 = BoundDeviceStore.list(p3)
        assertEquals(1, d3.size)
        assertEquals("D3200-1111", d3[0].name)
        assertTrue(d3[0].enabled)

        // Case 4: Legacy user had 1 bound D3200, then switched to phone mic (stopped) -> binding kept, neither auto-started
        val p4 = MemPrefs().apply {
            edit().putString("source", "mic").putBoolean("active", false)
                .putString("bleName", "D3200-1111").putString("bleAddress", "AA:BB:CC:DD:EE:01").commit()
        }
        BoundDeviceStore.ensureMigrated(p4)
        assertFalse(BoundDeviceStore.isMicEnabled(p4))
        val d4 = BoundDeviceStore.list(p4)
        assertEquals(1, d4.size)
        assertEquals("D3200-1111", d4[0].name)
        assertFalse(d4[0].enabled)
    }

    @Test
    fun boundDeviceStoreEnforcesCapOfThreeAndIndependentRemove() {
        val prefs = MemPrefs()
        BoundDeviceStore.upsert(prefs, "D3200-0001", "AA:00:00:00:00:01")
        BoundDeviceStore.upsert(prefs, "LR-P1-0002", "AA:00:00:00:00:02")
        BoundDeviceStore.upsert(prefs, "D3200-0003", "AA:00:00:00:00:03")
        assertEquals(3, BoundDeviceStore.list(prefs).size)
        assertFalse(BoundDeviceStore.canAdd(prefs, "LR-P1-0004"))
        assertTrue(BoundDeviceStore.canAdd(prefs, "LR-P1-0002")) // re-adding existing allowed

        var threw = false
        try {
            BoundDeviceStore.upsert(prefs, "LR-P1-0004", "AA:00:00:00:00:04")
        } catch (_: BoundDeviceStore.DeviceLimitException) {
            threw = true
        }
        assertTrue("Expected DeviceLimitException at 4th device", threw)

        // Disable device 2 independently; devices 1 and 3 stay enabled
        BoundDeviceStore.setEnabled(prefs, "LR-P1-0002", false)
        assertFalse(BoundDeviceStore.find(prefs, "LR-P1-0002")!!.enabled)
        assertTrue(BoundDeviceStore.find(prefs, "D3200-0001")!!.enabled)
        assertTrue(BoundDeviceStore.find(prefs, "D3200-0003")!!.enabled)

        // Remove device 1 -> 2 remain, primary mirror shifts to remaining enabled device
        assertTrue(BoundDeviceStore.remove(prefs, "D3200-0001"))
        assertEquals(2, BoundDeviceStore.list(prefs).size)
        assertNull(BoundDeviceStore.find(prefs, "D3200-0001"))
        assertEquals("D3200-0003", prefs.getString("bleName", null))
        assertTrue(BoundDeviceStore.canAdd(prefs, "LR-P1-0004"))
    }

    @Test
    fun todayLedgerDeduplicatesConcurrentDevicesByTimeIntervalUnion() {
        val base = 1_767_312_000_000L // arbitrary fixed day start
        val dayKey = "2026-01-02"
        val ledger = TodayLedger(
            dayFormatter = { dayKey },
            dayStartResolver = { base },
        )
        // Phone mic [0s, 10s), D3200 [5s, 15s), LR [8s, 12s) -> union is [0s, 15s) = 15s
        val at = "@"
        val beanSpan = "bean1${at}D3200-1.ogg"
        val lrSpan = "lr1${at}LR-P1-2.ogg"
        ledger.addLiveSpan("mic1.ogg", base, 10.0)
        ledger.addLiveSpan(beanSpan, base + 5_000L, 10.0)
        ledger.addLiveSpan(lrSpan, base + 8_000L, 4.0)
        assertEquals(15, ledger.secondsForDay(dayKey))

        // Active .part overlapping [10s, 18s) -> union is [0s, 18s) = 18s
        assertEquals(18, ledger.secondsForDay(dayKey, activeStartMs = base + 10_000L, nowMs = base + 18_000L))

        // After phone mic uploads & deletes, union with live bean+lr stays 15s
        ledger.recordDeletedSpan("mic1.ogg", base, 10.0)
        assertEquals(15, ledger.secondsForDay(dayKey))

        // After bean & lr upload & delete, persisted intervals merge cleanly to single [0, 15s)
        ledger.recordDeletedSpan(beanSpan, base + 5_000L, 10.0)
        ledger.recordDeletedSpan(lrSpan, base + 8_000L, 4.0)
        assertEquals(15, ledger.secondsForDay(dayKey))
        val snap = ledger.snapshotDeletedIntervals()
        assertEquals(1, snap[dayKey]!!.size)
        assertEquals(base, snap[dayKey]!![0][0])
        assertEquals(base + 15_000L, snap[dayKey]!![0][1])

        // Round-trip restore
        val restored = TodayLedger(dayFormatter = { dayKey }, dayStartResolver = { base })
        restored.restoreDeletedIntervals(snap)
        assertEquals(15, restored.secondsForDay(dayKey))
    }

    @Test
    fun resolveFgsTypeCombinesAndDegradesGracefully() {
        assertEquals(
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
            RecorderService.resolveFgsType(micActive = true, bleActive = false, hasMicPermission = true, hasBlePermission = true),
        )
        assertEquals(
            ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
            RecorderService.resolveFgsType(micActive = false, bleActive = true, hasMicPermission = true, hasBlePermission = true),
        )
        assertEquals(
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
            RecorderService.resolveFgsType(micActive = true, bleActive = true, hasMicPermission = true, hasBlePermission = true),
        )
        // Missing Bluetooth permission must degrade cleanly to MICROPHONE without crashing
        assertEquals(
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
            RecorderService.resolveFgsType(micActive = true, bleActive = true, hasMicPermission = true, hasBlePermission = false),
        )
        assertEquals(
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
            RecorderService.resolveFgsType(micActive = false, bleActive = false, hasMicPermission = true, hasBlePermission = true),
        )
    }

    @Test
    fun staleBeanLiveMarkerFromFourHoursAgoNeverPreemptsCurrentPhoneMicLivePiece() {
        val dir = tmp.newFolder("p14")
        val now = 1_800_000_000_000L
        val fourHoursAgo = now - 4L * 3_600_000L
        val at = "@"
        // D3200 has an old liveFrom from 4h+ ago (BeanSync never clears it) and just synced a 4h-old backlog piece.
        val beanBacklog = File(dir, "${fourHoursAgo}${at}D3200-AAAA.ogg").apply { writeBytes(byteArrayOf(1)) }
        val micLive = File(dir, "${now - 5_000L}_g6.ogg").apply { writeBytes(byteArrayOf(1)) }

        val ordered = Uploader.prioritizeQueue(
            q = listOf(beanBacklog, micLive),
            holdOf = { null },
            liveFromOf = { if (it == "D3200-AAAA") fourHoursAgo - 60_000L else null },
            nowMs = now,
        )
        assertEquals(listOf(micLive, beanBacklog), ordered)
    }

    @Test
    fun notificationHeadlineNeverShowsPausedWhilePhoneMicOrAnotherDeviceRecords() {
        val now = 1_800_000_000_000L
        val str: (Int, Array<out Any?>) -> String = { id, args -> "$id:${args.joinToString(",")}" }
        // Primary LR is paused, but phone mic is actively recording -> must NOT show paused headline.
        val withMic = mapOf(
            "running" to true,
            "connected" to true,
            "pausedUntil" to (now + 300_000L),
            "mic" to mapOf("running" to true),
            "devices" to listOf(
                mapOf("name" to "LR-P1-1111", "kind" to "lr", "connected" to true, "pausedUntil" to (now + 300_000L)),
            ),
        )
        assertNull(RecorderService.headline(withMic, now, str))

        // No mic, LR-1 paused, but D3200-2 connected & recording -> must NOT show paused headline.
        val withOtherHw = mapOf(
            "running" to true,
            "connected" to true,
            "pausedUntil" to (now + 300_000L),
            "mic" to mapOf("running" to false),
            "devices" to listOf(
                mapOf("name" to "LR-P1-1111", "kind" to "lr", "connected" to true, "pausedUntil" to (now + 300_000L)),
                mapOf("name" to "D3200-2222", "kind" to "bean", "connected" to true, "pausedUntil" to 0L, "hw" to mapOf("recording" to true)),
            ),
        )
        assertNull(RecorderService.headline(withOtherHw, now, str))

        // All active sources paused (mic off, only LR-1 connected & paused) -> shows paused headline.
        val allPaused = mapOf(
            "running" to true,
            "connected" to true,
            "pausedUntil" to (now + 300_000L),
            "mic" to mapOf("running" to false),
            "devices" to listOf(
                mapOf("name" to "LR-P1-1111", "kind" to "lr", "connected" to true, "pausedUntil" to (now + 300_000L)),
            ),
        )
        assertTrue(RecorderService.headline(allPaused, now, str)!!.startsWith("${R.string.notice_paused_title}:5"))
    }

    @Test
    fun beanWifiMutexUsesUniqueLeasesAndWidgetSourceSupportsBoth() {
        BeanWifiMutex.reset()
        val lease1 = BeanWifiMutex.acquire("D3200-1111")
        assertNotNull(lease1)
        assertEquals(lease1, BeanWifiMutex.acquire("D3200-1111", lease = lease1))
        assertNull(BeanWifiMutex.acquire("D3200-2222"))
        // Wrong lease cannot release
        BeanWifiMutex.release("D3200-1111", lease = "stale-lease")
        assertEquals("D3200-1111", BeanWifiMutex.holder())
        BeanWifiMutex.release("D3200-1111", lease = lease1)
        assertNull(BeanWifiMutex.holder())

        // P1-3: activeSource="both" always resolves to "mic" for desktop widgets (even if prefs="ble" vs snapshot="mic")
        assertEquals("mic", WidgetTogglePlanner.resolveSource(prefsSource = "mic", snapshotSource = "mic", activeSource = "both"))
        assertEquals("mic", WidgetTogglePlanner.resolveSource(prefsSource = "ble", snapshotSource = "mic", activeSource = "both"))
        assertEquals("mic", WidgetTogglePlanner.resolveSource(prefsSource = "ble", snapshotSource = "ble", activeSource = "both"))
    }

    @Test
    fun todayLedgerPreservesPreUpgradeSameDaySecondsAlongsideNewIntervals() {
        val base = 1_767_312_000_000L
        val dayKey = "2026-01-02"
        val ledger = TodayLedger(dayFormatter = { dayKey }, dayStartResolver = { base })
        ledger.restoreDeleted(mapOf(dayKey to 1800.0))
        ledger.restoreDeletedIntervals(mapOf(dayKey to listOf(longArrayOf(base, base + 60_000L))))
        // 1800s pre-upgrade base + 60s new interval = 1860s (never dropped to 60s)
        assertEquals(1860, ledger.secondsForDay(dayKey))
        assertEquals(1800.0, ledger.snapshotLegacyDeleted()[dayKey]!!, 0.001)
    }
}
