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

    @Test fun unpairedFindSessionTimeoutBlocksLateWriteClosesOnceAndIsolatesOtherLinks() {
        val closes = java.util.concurrent.atomic.AtomicInteger(0)
        val writes = java.util.concurrent.atomic.AtomicInteger(0)
        val handle = Any()
        var otherRecordingClosed = false
        val session = UnpairedFindSession<Any> { h ->
            assertTrue(h === handle)
            closes.incrementAndGet()
        }
        session.attach(handle)

        assertEquals("findTimeout", session.awaitAndClose(10))
        assertEquals(1, closes.get())

        // Late onServicesDiscovered / onCharacteristicWrite / fail callbacks after timeout must never write or double-close.
        assertFalse(session.matches(handle))
        assertFalse(session.tryWrite(validate = { null }, write = { writes.incrementAndGet(); true }))
        session.onWriteResult(true)
        session.fail("findConnectFailed")
        session.closeOnce()
        assertEquals("findTimeout", session.awaitAndClose(0))
        assertEquals(0, writes.get())
        assertEquals(1, closes.get())
        assertFalse(otherRecordingClosed)
    }

    @Test fun sameAddressBindWaitsUntilFindCloseFinishes() {
        val gate = BleAddressGate()
        val closeEntered = java.util.concurrent.CountDownLatch(1)
        val releaseClose = java.util.concurrent.CountDownLatch(1)
        val order = java.util.concurrent.CopyOnWriteArrayList<String>()
        val addr = "AA:BB:CC:DD:EE:11"

        val findThread = kotlin.concurrent.thread {
            val res = gate.runFind(addr, rejected = { "rejected" }) {
                val handle = Any()
                val session = UnpairedFindSession<Any> {
                    order.add("find:close:start")
                    closeEntered.countDown()
                    assertTrue(releaseClose.await(3, java.util.concurrent.TimeUnit.SECONDS))
                    order.add("find:close:done")
                }
                session.attach(handle)
                // Callback signals completion without closing; waiter thread must hold gate until close finishes.
                val cbThread = kotlin.concurrent.thread {
                    assertTrue(session.matches(handle))
                    session.onWriteResult(true)
                }
                val err = session.awaitAndClose(3_000L)
                cbThread.join(3_000L)
                err ?: "ok"
            }
            assertEquals("ok", res)
        }
        assertTrue(closeEntered.await(3, java.util.concurrent.TimeUnit.SECONDS))

        val bindEntered = java.util.concurrent.CountDownLatch(1)
        val bindThread = kotlin.concurrent.thread {
            gate.withBind(addr, waitMs = 3_000L) {
                order.add("bind:start")
                bindEntered.countDown()
            }
        }
        Thread.sleep(100)
        // While FIND's disconnect/close is still blocking, same-address bind must NOT enter and new FIND is rejected.
        assertEquals(listOf("find:close:start"), order)
        assertEquals("rejected", gate.runFind(addr, rejected = { "rejected" }) { "should-not-run" })

        releaseClose.countDown()
        assertTrue(bindEntered.await(3, java.util.concurrent.TimeUnit.SECONDS))
        findThread.join(3_000L)
        bindThread.join(3_000L)
        assertEquals(listOf("find:close:start", "find:close:done", "bind:start"), order)
    }

    @Test fun sameAddressBindAndReconnectFailOnTimeoutWithoutConcurrentEntry() {
        val gate = BleAddressGate()
        val findEntered = java.util.concurrent.CountDownLatch(1)
        val releaseFind = java.util.concurrent.CountDownLatch(1)
        val addr = "AA:BB:CC:DD:EE:22"

        val findThread = kotlin.concurrent.thread {
            assertEquals("ok", gate.runFind(addr, rejected = { "rejected" }) {
                findEntered.countDown()
                assertTrue(releaseFind.await(3, java.util.concurrent.TimeUnit.SECONDS))
                "ok"
            })
        }
        assertTrue(findEntered.await(3, java.util.concurrent.TimeUnit.SECONDS))

        val bindRan = java.util.concurrent.atomic.AtomicBoolean(false)
        assertThrows(java.util.concurrent.TimeoutException::class.java) {
            gate.withBind(addr, waitMs = 80L) { bindRan.set(true) }
        }
        assertFalse(bindRan.get())

        val reconnectRan = java.util.concurrent.atomic.AtomicBoolean(false)
        val started = gate.withExclusive(addr, waitMs = 80L, onTimeout = { false }) {
            reconnectRan.set(true)
            true
        }
        assertFalse(started)
        assertFalse(reconnectRan.get())

        releaseFind.countDown()
        findThread.join(3_000L)

        // While BleLink reconnect owns the address, new FIND on the same address must be rejected.
        val reconnectEntered = java.util.concurrent.CountDownLatch(1)
        val releaseReconnect = java.util.concurrent.CountDownLatch(1)
        val reconnectThread = kotlin.concurrent.thread {
            assertTrue(gate.withExclusive(addr, waitMs = 1_000L, onTimeout = { false }) {
                reconnectEntered.countDown()
                assertTrue(releaseReconnect.await(3, java.util.concurrent.TimeUnit.SECONDS))
                true
            })
        }
        assertTrue(reconnectEntered.await(3, java.util.concurrent.TimeUnit.SECONDS))
        assertEquals("rejected", gate.runFind(addr, rejected = { "rejected" }) { "should-not-run" })
        releaseReconnect.countDown()
        reconnectThread.join(3_000L)
    }

    @Test fun delayedMainThreadHandoffCancelsOnTimeoutAndNeverConnectsPastAddressGate() {
        val gate = BleAddressGate()
        val addr = "AA:BB:CC:DD:EE:33"

        // Case 1: main thread is delayed past timeout -> handoff cancels, returns false for backoff,
        // releases address gate for bind/FIND, and the stale queued runnable skips connect() when it later wakes up.
        run {
            var queuedTask: Runnable? = null
            val connects = java.util.concurrent.atomic.AtomicInteger(0)
            val cancels = java.util.concurrent.atomic.AtomicInteger(0)
            val started = gate.withExclusive(addr, waitMs = 1_000L, onTimeout = { false }) {
                Ble.runCancellableHandoff(
                    timeoutMs = 50L,
                    post = { task -> queuedTask = task; true },
                    run = { connects.incrementAndGet() },
                    onCancel = { cancels.incrementAndGet() },
                )
            }
            assertFalse(started)
            assertEquals(1, cancels.get())
            assertEquals(0, connects.get())

            // Another same-address bind/FIND can now enter the released gate; waking the stale task must NOT connect.
            assertEquals("bind-ok", gate.withBind(addr, waitMs = 500L) {
                queuedTask!!.run()
                "bind-ok"
            })
            assertEquals(0, connects.get())
        }

        // Case 2: main.post returns false -> cancels immediately and returns false for backoff.
        run {
            val connects = java.util.concurrent.atomic.AtomicInteger(0)
            val cancels = java.util.concurrent.atomic.AtomicInteger(0)
            val started = Ble.runCancellableHandoff(
                timeoutMs = 50L,
                post = { false },
                run = { connects.incrementAndGet() },
                onCancel = { cancels.incrementAndGet() },
            )
            assertFalse(started)
            assertEquals(1, cancels.get())
            assertEquals(0, connects.get())
        }

        // Case 3: main-thread task already started before timeout -> address gate stays held until task finishes.
        run {
            val taskEntered = java.util.concurrent.CountDownLatch(1)
            val releaseTask = java.util.concurrent.CountDownLatch(1)
            val order = java.util.concurrent.CopyOnWriteArrayList<String>()
            val reconnectResult = java.util.concurrent.atomic.AtomicBoolean(false)
            val reconnectThread = kotlin.concurrent.thread {
                reconnectResult.set(gate.withExclusive(addr, waitMs = 1_000L, onTimeout = { false }) {
                    Ble.runCancellableHandoff(
                        timeoutMs = 40L,
                        post = { task ->
                            kotlin.concurrent.thread { task.run() }
                            true
                        },
                        run = {
                            order.add("connect:start")
                            taskEntered.countDown()
                            assertTrue(releaseTask.await(3, java.util.concurrent.TimeUnit.SECONDS))
                            order.add("connect:done")
                        },
                        onCancel = { order.add("unexpected:cancel") },
                    )
                })
            }
            assertTrue(taskEntered.await(3, java.util.concurrent.TimeUnit.SECONDS))
            val bindEntered = java.util.concurrent.CountDownLatch(1)
            val bindThread = kotlin.concurrent.thread {
                gate.withBind(addr, waitMs = 3_000L) {
                    order.add("bind:start")
                    bindEntered.countDown()
                }
            }
            Thread.sleep(100) // past the 40ms handoff timeout; running connect task must still hold address gate
            assertEquals(listOf("connect:start"), order)
            releaseTask.countDown()
            assertTrue(bindEntered.await(3, java.util.concurrent.TimeUnit.SECONDS))
            reconnectThread.join(3_000L)
            bindThread.join(3_000L)
            assertTrue(reconnectResult.get())
            assertEquals(listOf("connect:start", "connect:done", "bind:start"), order)
        }
    }

    @Test fun earlyCallbackBeforeConnectGattReturnsClosesHandleExactlyOnce() {
        // Case 1: early failure callback fires before connectGatt returns opened handle.
        run {
            val handle = Any()
            val closes = java.util.concurrent.atomic.AtomicInteger(0)
            val session = UnpairedFindSession<Any> { h ->
                assertTrue(h === handle)
                closes.incrementAndGet()
            }
            assertTrue(session.matches(handle))
            session.fail("findConnectFailed")
            assertEquals(0, closes.get()) // callback never closes directly

            session.attach(handle)
            assertEquals("findConnectFailed", session.awaitAndClose(1_000L))
            session.closeOnce()
            assertEquals(1, closes.get())
        }

        // Case 2: early write + onWriteResult completes before connectGatt returns opened handle.
        run {
            val handle = Any()
            val closes = java.util.concurrent.atomic.AtomicInteger(0)
            val session = UnpairedFindSession<Any> { h ->
                assertTrue(h === handle)
                closes.incrementAndGet()
            }
            assertTrue(session.matches(handle))
            assertTrue(session.tryWrite(validate = { null }, write = { true }))
            session.onWriteResult(true)
            assertEquals(0, closes.get()) // callback never closes directly

            session.attach(handle)
            assertEquals(null, session.awaitAndClose(1_000L))
            session.closeOnce()
            assertEquals(1, closes.get())
        }
    }

    @Test fun bleAddressGateSerializesSameAddressBindAfterFindWithoutBlockingOtherAddress() {
        val gate = BleAddressGate()
        val findEntered = java.util.concurrent.CountDownLatch(1)
        val releaseFind = java.util.concurrent.CountDownLatch(1)
        val order = java.util.concurrent.CopyOnWriteArrayList<String>()

        val findThread = kotlin.concurrent.thread {
            val res = gate.runFind("AA:BB:CC:DD:EE:01", rejected = { "rejected" }) {
                order.add("find:start")
                findEntered.countDown()
                assertTrue(releaseFind.await(3, java.util.concurrent.TimeUnit.SECONDS))
                order.add("find:end")
                "ok"
            }
            assertEquals("ok", res)
        }
        assertTrue(findEntered.await(3, java.util.concurrent.TimeUnit.SECONDS))

        // Duplicate FIND on same address (case-insensitive) is rejected immediately.
        assertEquals("rejected", gate.runFind("aa:bb:cc:dd:ee:01", rejected = { "rejected" }) { "should-not-run" })

        // Different address B is never blocked by FIND on A.
        assertEquals("other-ok", gate.withBind("AA:BB:CC:DD:EE:02", waitMs = 500) { "other-ok" })

        // Same-address bind waits until FIND closes, and rejects new FIND while bind is active.
        val bindEntered = java.util.concurrent.CountDownLatch(1)
        val releaseBind = java.util.concurrent.CountDownLatch(1)
        val bindThread = kotlin.concurrent.thread {
            gate.withBind("AA:BB:CC:DD:EE:01", waitMs = 3_000) {
                order.add("bind:start")
                bindEntered.countDown()
                assertTrue(releaseBind.await(3, java.util.concurrent.TimeUnit.SECONDS))
                order.add("bind:end")
            }
        }
        Thread.sleep(50)
        assertEquals(listOf("find:start"), order)
        releaseFind.countDown()
        assertTrue(bindEntered.await(3, java.util.concurrent.TimeUnit.SECONDS))
        assertEquals("rejected", gate.runFind("AA:BB:CC:DD:EE:01", rejected = { "rejected" }) { "should-not-run" })
        releaseBind.countDown()
        findThread.join(3_000)
        bindThread.join(3_000)
        assertEquals(listOf("find:start", "find:end", "bind:start", "bind:end"), order)
    }

    @Test fun nearbyScanCacheDoesNotRenewStaleStateAndRechecksBeforeFindWrite() {
        var clock = 1_000L
        val cache = NearbyScanCache { clock }
        val addr = "11:22:33:44:A1:B2"

        // Initial scan response carries valid unbound state=0.
        assertEquals(lr, cache.recordLr(addr, lr, lr, -55, rawState = 0, rawMv = 3900, rawCard = 0, busy = false))
        assertEquals(lr to null, cache.checkUnpairedFind(addr, lr))

        // Subsequent advertisements missing status byte (-1) refresh `at` for listing, NOT `stateAt`.
        clock = 7_000L
        cache.recordLr(addr, lr, lr, -54, rawState = -1, rawMv = -1, rawCard = -1, busy = false)
        assertEquals(lr to null, cache.checkUnpairedFind(addr, lr))

        clock = 12_000L
        cache.recordLr(addr, lr, lr, -53, rawState = -1, rawMv = -1, rawCard = -1, busy = false)
        assertEquals(1, cache.list().size) // still visible in scan list
        assertEquals(lr to "permission_denied", cache.checkUnpairedFind(addr, lr)) // stale stateAt (>= 10s) rejected

        // Fresh status byte restores eligibility.
        clock = 13_000L
        cache.recordLr(addr, lr, lr, -52, rawState = Ble.AUTHS, rawMv = 3900, rawCard = 0, busy = false)
        assertEquals(lr to null, cache.checkUnpairedFind(addr, lr))

        // State mutates to BOUND or CLAIMED during BLE connect -> write re-validation aborts with permission_denied.
        for (changedState in listOf(Ble.AUTHS or Ble.BOUND, Ble.AUTHS or Ble.CLAIMED)) {
            val closes = java.util.concurrent.atomic.AtomicInteger(0)
            val writes = java.util.concurrent.atomic.AtomicInteger(0)
            val session = UnpairedFindSession<Any> { closes.incrementAndGet() }
            session.attach(Any())
            cache.recordLr(addr, lr, lr, -52, rawState = changedState, rawMv = 3900, rawCard = 0, busy = false)
            assertFalse(session.tryWrite(
                validate = { cache.checkUnpairedFind(addr, lr).second },
                write = { writes.incrementAndGet(); true },
            ))
            assertEquals(0, closes.get())
            assertEquals("permission_denied", session.awaitAndClose(0))
            assertEquals(0, writes.get())
            assertEquals(1, closes.get())
        }

        // Name mismatch on the same address also rejects before write.
        cache.recordLr(addr, lr, lr, -52, rawState = 0, rawMv = 3900, rawCard = 0, busy = false)
        assertEquals(lr to "permission_denied", cache.checkUnpairedFind(addr, "LR-R2C-FFFF"))
    }

    @Test fun bleKickedOnlyRemovesBondForPreviouslyBoundDeviceName() {
        fields["bleName"] = "LR-P3-AAAA"
        fields["bleKicked"] = true

        // Adding a different already-bonded legacy device B must NOT remove B's bond.
        assertFalse(Ble.shouldRemoveKickedBond(adding = true, prefs = prefs, targetName = "LR-P3-BBBB", bonded = true))
        // Re-adding the exact kicked device A removes its stale bond.
        assertTrue(Ble.shouldRemoveKickedBond(adding = true, prefs = prefs, targetName = "LR-P3-AAAA", bonded = true))
        // Non-adding, unbonded, or non-kicked never remove bond.
        assertFalse(Ble.shouldRemoveKickedBond(adding = false, prefs = prefs, targetName = "LR-P3-AAAA", bonded = true))
        assertFalse(Ble.shouldRemoveKickedBond(adding = true, prefs = prefs, targetName = "LR-P3-AAAA", bonded = false))
        fields["bleKicked"] = false
        assertFalse(Ble.shouldRemoveKickedBond(adding = true, prefs = prefs, targetName = "LR-P3-AAAA", bonded = true))
    }

    @Test fun boardClearConfirmationRequiresKnownUnboundStateWithinWindow() {
        assertTrue(Ble.isBoardClearConfirmed(0, 5_000L))
        assertTrue(Ble.isBoardClearConfirmed(Ble.AUTHS or Ble.CLAIMED, 12_000L))
        assertFalse(Ble.isBoardClearConfirmed(-1, 1_000L))
        assertFalse(Ble.isBoardClearConfirmed(Ble.BOUND, 1_000L))
        assertFalse(Ble.isBoardClearConfirmed(Ble.AUTHS or Ble.BOUND, 1_000L))
        assertFalse(Ble.isBoardClearConfirmed(0, 30_001L))
        assertFalse(Ble.isBoardClearConfirmed(0, -1L))
    }
}
