package com.suyiiyii.live_record

import android.content.SharedPreferences
import okhttp3.OkHttpClient
import org.junit.Assert.*
import org.junit.Test
import java.lang.reflect.Proxy

internal fun preferences(v: MutableMap<String, Any>): SharedPreferences {
    val loader = OwnershipTest::class.java.classLoader
    val edit = Proxy.newProxyInstance(loader, arrayOf(SharedPreferences.Editor::class.java)) { proxy, m, a ->
        when (m.name) {
            "apply" -> null
            "commit" -> true
            "remove" -> { v.remove(a[0]); proxy }
            else -> { v[a[0] as String] = a[1]; proxy }
        }
    }
    return Proxy.newProxyInstance(loader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
        when (m.name) {
            "edit" -> edit
            "contains" -> v.containsKey(a[0])
            else -> v[a[0]] ?: a[1]
        }
    } as SharedPreferences
}

/** Verifies the two-path ownership model (v2 fail-closed + offline direct legacy/bean) and unpaired FIND rules. */
class OwnershipTest {
    private val lr = "LR-R2C-A1B2"
    private val fields = mutableMapOf<String, Any>(
        "bleName" to lr,
        "bleAddress" to "old",
        "server" to "https://example.invalid/base",
        "token" to "example",
    )
    private val prefs = preferences(fields)
    private val store = preferences(mutableMapOf())
    private var now = 0L
    private var same = true
    private var httpCalls = 0
    private val offlineClient = OkHttpClient.Builder().addInterceptor {
        httpCalls++
        error("unexpected HTTP request on offline path")
    }.build()

    private fun link(name: String = lr, address: String = "old", flags: Int = 0, explicit: Boolean = false) =
        Ownership(prefs, store, name, address, flags, explicit, { now }, { same }, offlineClient)

    private fun denied(block: () -> Unit) = assertThrows(Exception::class.java, block)

    @Test fun legacyLrConnectsPurelyOfflineAndInvalidatesOnAccountChangeOrClose() {
        val a = link()
        a.prepareLink()
        assertFalse(a.active())
        a.discover(auth = false, secure = false)
        assertFalse(a.v2)
        assertFalse(a.managed)
        a.commit()
        assertTrue(a.active())
        assertEquals("", a.generation)
        same = false
        assertFalse(a.active())
        assertFalse(a.valid())
        same = true
        assertTrue(a.active())
        a.close()
        assertFalse(a.valid())
        assertFalse(a.active())
        assertEquals(0, httpCalls)
    }

    @Test fun beanConnectsPurelyOfflineRegardlessOfVendorFlagsAndPublishesAfterCommit() {
        val bean = "D3200-CAFE"
        fields["bleName"] = bean
        val row = mapOf("name" to bean, "address" to "fresh", "fullNameConfirmed" to true, "busy" to false, "flags" to 128)
        val seen = RecorderScan.unique(listOf(row), bean, "old", false)
        denied { RecorderScan.unique(listOf(row, row + ("address" to "other")), bean, "old", false) }
        denied { RecorderScan.unique(listOf(row + ("busy" to true)), bean, "old", false) }
        denied { RecorderScan.unique(listOf(row + ("fullNameConfirmed" to false)), bean, "old", false) }

        for (bit in listOf(0, 128)) {
            val a = link(bean, seen.address, flags = bit, explicit = true)
            a.openOffline()
            assertFalse(a.v2)
            assertFalse(a.active())
            assertEquals("old", fields["bleAddress"])
            a.commit()
            assertTrue(a.active())
            a.select()
            assertEquals("fresh", fields["bleAddress"])
            assertEquals("", a.generation)
            a.close()
            fields["bleAddress"] = "old"
        }
        assertEquals(0, httpCalls)
    }

    @Test fun discoveryFailsClosedOnPartialAuthOrDowngradeFromV2OrAdvAuths() {
        // Partial AUTH/AUTH_SECURE must fail closed and pin v2:$name so later discovery cannot downgrade.
        for (pair in listOf(true to false, false to true, false to false)) {
            val a = link()
            a.prepareLink()
            denied { a.discover(pair.first, pair.second) }
            assertFalse(a.active())
            assertFalse(a.v2)
        }

        // Advertising LR_AUTHS (0x20) pins v2:$name and rejects discovery without AUTH+AUTH_SECURE.
        val freshStore = preferences(mutableMapOf())
        val advertised = Ownership(prefs, freshStore, lr, "old", Ble.AUTHS, false, { now }, { same }, offlineClient)
        advertised.prepareLink()
        denied { advertised.discover(false, false) }
        assertFalse(advertised.active())

        // Legacy managed:$name record from an older install also refuses downgrade.
        val migratedStore = preferences(mutableMapOf("managed:$lr" to true))
        val migrated = Ownership(prefs, migratedStore, lr, "old", 0, false, { now }, { same }, offlineClient)
        migrated.prepareLink()
        denied { migrated.discover(false, false) }
        assertEquals(0, httpCalls)
    }

    @Test fun explicitTrialKeeps240sBudgetForConfirmedWipe() {
        assertEquals(240_000L, link(explicit = true).trialTimeoutMs)
        assertEquals(100_000L, link(explicit = false).trialTimeoutMs)
    }

    @Test fun recorderScanSupportsR2cRotationOnlyWhenRequested() {
        val row = mapOf("name" to lr, "address" to "11:22:33:44:A1:B2", "fullNameConfirmed" to true, "busy" to false, "state" to Ble.AUTHS)
        denied { RecorderScan.unique(listOf(row), lr, "00:11:22:33:A1:B2", false) }
        val rotated = RecorderScan.unique(listOf(row), lr, "00:11:22:33:A1:B2", true)
        assertEquals("11:22:33:44:A1:B2", rotated.address)
        assertEquals(Ble.AUTHS, rotated.flags)
    }

    @Test fun migrateClearsStaleBindPendingAndBindForce() {
        fields.putAll(mapOf("bindPending" to true, "bindForce" to true, "bleKicked" to true, "source" to "mic"))
        Ownership.migrate(prefs)
        assertFalse(fields.keys.any { it in listOf("bleName", "bleAddress", "bindPending", "bindForce") })
        assertEquals(true, fields["bleKicked"])
        assertEquals("mic", fields["source"])
    }

    @Test fun unpairedFindAllowsOnlyUnboundUnclaimedLrAndClampsDurationTo10s() {
        // Allowed: unbound, unclaimed LR (legacy or v2 LR_AUTHS, recording or paused)
        assertTrue(Ble.canUnpairedFind("LR-R2C-A1B2", 0))
        assertTrue(Ble.canUnpairedFind("LR-R2C-A1B2", Ble.AUTHS))
        assertTrue(Ble.canUnpairedFind("LR-P3-1234", Ble.PAUSED))
        assertTrue(Ble.canUnpairedFind("LR-R2C-A1B2", Ble.AUTHS or Ble.PAUSED or 0x18))

        // Denied: BOUND (0x01), CLAIMED (0x40), both (0x41), unknown state (-1), D3200 bean, invalid names
        assertFalse(Ble.canUnpairedFind("LR-R2C-A1B2", Ble.BOUND))
        assertFalse(Ble.canUnpairedFind("LR-R2C-A1B2", Ble.AUTHS or Ble.BOUND))
        assertFalse(Ble.canUnpairedFind("LR-R2C-A1B2", Ble.CLAIMED))
        assertFalse(Ble.canUnpairedFind("LR-R2C-A1B2", Ble.AUTHS or Ble.CLAIMED))
        assertFalse(Ble.canUnpairedFind("LR-R2C-A1B2", Ble.BOUND or Ble.CLAIMED))
        assertFalse(Ble.canUnpairedFind("LR-R2C-A1B2", -1))
        assertFalse(Ble.canUnpairedFind("D3200-CAFE", 0))
        assertFalse(Ble.canUnpairedFind("", 0))
        assertFalse(Ble.canUnpairedFind(null, 0))
        assertFalse(Ble.canUnpairedFind("Other-1234", 0))

        // Duration clamp: 0 stops, 1..10 s rings, >10 clamped to 10
        assertEquals(0, Ble.clampUnpairedFindSeconds(-5))
        assertEquals(0, Ble.clampUnpairedFindSeconds(0))
        assertEquals(5, Ble.clampUnpairedFindSeconds(5))
        assertEquals(10, Ble.clampUnpairedFindSeconds(10))
        assertEquals(10, Ble.clampUnpairedFindSeconds(15))
        assertEquals(10, Ble.clampUnpairedFindSeconds(60))
    }
}
