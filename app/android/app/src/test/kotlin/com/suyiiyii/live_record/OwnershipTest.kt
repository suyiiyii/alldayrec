package com.suyiiyii.live_record

import android.content.SharedPreferences
import okhttp3.OkHttpClient
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.lang.reflect.Proxy
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketException
import kotlin.concurrent.thread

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

/** Local HTTP peer for the real native permit client. No Android services or wall-clock sleeps. */
class OwnershipTest {
    private val server = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
    private lateinit var peer: Thread
    private val lr = "LR-R2C-A1B2"
    private val fields = mutableMapOf<String, Any>("bleName" to lr, "bleAddress" to "old",
        "server" to "http://127.0.0.1:" + server.localPort + "/base", "token" to "example")
    private val prefs = preferences(fields)
    private val store = preferences(mutableMapOf())
    private var now = 0L
    private var same = true
    @Volatile private var version = true
    @Volatile private var v2 = false
    @Volatile private var state = "owned_by_me"
    @Volatile private var epoch = 1
    @Volatile private var ref = "board"
    @Volatile private var lifetime = 300
    @Volatile private var managed = false
    @Volatile private var beforeLeaseReply: (() -> Unit)? = null
    private val key = "A".repeat(43)
    private val actions = java.util.concurrent.CopyOnWriteArrayList<String>()
    @Before fun start() {
        peer = thread(name = "ownership-test") {
            while (!server.isClosed) {
                val socket = try { server.accept() } catch (e: SocketException) {
                    if (server.isClosed) break else throw e
                }
                socket.use {
                    it.soTimeout = 5000
                    val input = it.getInputStream().bufferedReader(Charsets.US_ASCII)
                    val url = input.readLine().split(' ')[1]
                    check(url.startsWith("/base/api/"))
                    val headers = generateSequence { input.readLine() }.takeWhile { line -> line.isNotEmpty() }
                        .associate { line -> line.substringBefore(':').lowercase() to line.substringAfter(':').trim() }
                    check(headers["authorization"] == "Bearer example")
                    val body = CharArray(headers["content-length"]?.toInt() ?: 0) { input.read().toChar() }
                    val data = response(url.substringAfterLast('/'), String(body)).toByteArray()
                    val head = listOf("HTTP/1.1 200 OK", "Content-Type: application/json", "Cache-Control: no-store",
                        "Content-Length: ${data.size}", "Connection: close", "", "").joinToString("\r\n")
                    it.getOutputStream().write(head.toByteArray() + data)
                }
            }
        }
    }

    @After fun stop() {
        server.close()
        peer.join(6000)
        assertFalse(peer.isAlive)
    }

    private fun response(path: String, body: String): String {
        return if (path == "client-config") {
            if (managed) """{"recorder_ownership":{"ownership_version":1,"instance_id":"i","tenant_uid":"t",
                "subject_id":"s","credential_id":null,"permissions":["use","manage"],"issuer_key":"$key","protocol_versions":${if (v2) "[1,2]" else "[1]"}}}"""
            else if (version) """{"recorder_ownership":{"ownership_version":1,"instance_id":"i","tenant_uid":"t",
              "subject_id":"s","credential_id":null,"permissions":["use","manage"],"protocol_versions":${if (v2) "[2]" else "[]"}}}""" else "{}"
        } else {
            val q = JSONObject(body)
            val op = q.optString("action", path)
            val outcome = q.optString("outcome")
            actions.add("$path/$op")
            if (path == "lease") beforeLeaseReply?.invoke()
            if (outcome == "cancelled" || outcome == "uncertain") {
                actions.add("$outcome/$op")
                return JSONObject().put("ownership_version", 1).put("request_id", q.getString("request_id"))
                    .put("action", op).put("decision", outcome)
                    .put("reason", if (outcome == "uncertain") "verify_required" else JSONObject.NULL).toString()
            }
            val view = path == "query" || path == "commit"
            if (path == "commit" && op in listOf("claim", "release")) {
                epoch++
                state = if (op == "claim") "owned_by_me" else "unowned"
            }
            val decision = if (path == "commit") "committed" else if (view || path == "close") "ok" else "permitted"
            val r = JSONObject().put("ownership_version", 1).put("request_id", q.getString("request_id"))
                .put("action", op).put("reason", JSONObject.NULL).put("decision", decision)
            val record = JSONObject().put("device_ref", ref).put("hardware_id", JSONObject.NULL)
                .put("owner_epoch", epoch).put("min_protocol", 0).put("identity_level", "legacy")
                .put("device_name", q.getString("device_name")).put("family", q.getString("family"))
                .put("shared_scope", if (state == "shared_with_me") "tenant" else "private")
            if (managed) record.put("min_protocol", 1).put("identity_level", "verified").put("hardware_id", key)
            if (state == "unowned") record.put("owner_subject", JSONObject.NULL)
            if (state == "owned_by_me") record.put("owner_subject",
                JSONObject("""{"instance_id":"i","tenant_uid":"t","subject_id":"s"}"""))
            if (view) r.put("state", state).put("record", if (state in listOf("unknown", "owned_by_other")) JSONObject.NULL else record)
            else {
                for (k in record.keys()) r.put(k, record.get(k))
                r.put("lease_id", "AAAAAAAAAAAAAAAAAAAAAA").put("server_time", 1234).put("expires_at", 1234 + lifetime)
            }
            r.toString()
        }
    }

    private fun link(name: String = lr, address: String = "old", flags: Int = 1, explicit: Boolean = false) =
        Ownership(prefs, store, name, address, flags, explicit, { now }, { same })
    private fun denied(block: () -> Unit) = assertThrows(Exception::class.java, block)

    @Test fun deniedBeforePairingOrAudio() {
        var pairs = 0
        var audio = 0
        for (s in listOf("unknown", "owned_by_other", "unowned", "future")) {
            state = s
            denied {
                val a = link()
                a.open()
                pairs++
                a.commit()
                audio++
            }
        }
        assertEquals(0, pairs + audio)
        assertTrue(actions.all { it == "query/query" })
        assertEquals(lr, fields["bleName"])
    }

    @Test fun renewCannotExtendBeforeCommitOrSurviveAccountChange() {
        val a = link()
        a.open(); assertFalse(a.active())
        a.discover(false, false); a.commit(); assertTrue(a.active())
        now = 180000; assertTrue(a.due)
        a.next(false); assertFalse(a.active())
        assertEquals(120000L, a.left())
        a.commit(); assertEquals(300000L, a.left())
        same = false; assertFalse(a.active())
        same = true; now += 300000
        assertFalse(a.valid()); denied { a.next(false) }
    }

    @Test fun repairAndDfuReconnectKeepTheOriginalReferenceAndGeneration() {
        val a = link()
        a.open(); a.commit(); a.select()
        val b = link(address = "new", explicit = true)
        b.open(repair = true); assertEquals("repair", b.action)
        assertEquals("old", fields["bleAddress"])
        b.commit(); b.select()
        assertEquals(a.generation, b.generation)
        assertEquals("new", fields["bleAddress"])
        ref = "other"
        denied { link(address = "new").open() }
        ref = "board"; epoch++
        denied { link(explicit = true).open(repair = true) }
    }

    @Test fun transferAndReclaimDoNotResurrectOldCoverage() {
        val a = link()
        a.open(); a.commit(); a.select()
        val release = link()
        release.open(media = "replaced"); release.commit()
        assertFalse(release.active())
        val claim = link(explicit = true)
        claim.open(); claim.commit(); assertFalse(claim.active())
        val next = link()
        next.open(); next.commit()
        assertNotEquals(a.generation, next.generation)
        assertTrue(actions.containsAll(listOf("release/release", "claim/claim", "lease/connect")))
        next.next(true); next.commit()
        assertFalse(next.active())
        assertTrue(actions.contains("lease/board_clear"))
    }

    @Test fun vendorBitsCannotAuthorizeOrClear() {
        for (bit in listOf(0, 128)) {
            v2 = bit == 128
            state = "unknown"
            denied { link("D3200-CAFE", flags = bit).open() }
            state = "owned_by_me"
            val a = link("D3200-CAFE", flags = bit)
            a.open(); a.commit(); a.select()
            assertTrue(a.active())
            denied { a.next(true) }
        }
    }

    @Test fun beanUsesUniqueCurrentRadioAndPublishesOnlyAfterCommit() {
        val bean = "D3200-CAFE"
        fields["bleName"] = bean
        val row = mapOf("name" to bean, "address" to "fresh", "fullNameConfirmed" to true, "busy" to false, "flags" to 128)
        val seen = RecorderScan.unique(listOf(row), bean, "old", false)
        denied { RecorderScan.unique(listOf(row, row + ("address" to "other")), bean, "old", false) }
        denied { RecorderScan.unique(listOf(row + ("busy" to true)), bean, "old", false) }
        denied { RecorderScan.unique(listOf(row + ("fullNameConfirmed" to false)), bean, "old", false) }
        val a = link(bean, seen.address, seen.flags)
        a.open()
        assertEquals("connect", a.action)
        assertEquals("old", fields["bleAddress"])
        a.commit(); assertTrue(a.active()); a.select()
        assertEquals("fresh", fields["bleAddress"])
        a.close(wait = true)
        val b = link(bean, "next")
        b.open(); b.commit(); assertTrue(b.active()); b.select()
        assertEquals("next", fields["bleAddress"])
        assertEquals(a.generation, b.generation)
    }

    @Test fun closeRacingLeaseReplyReturnsReservationExactlyOnce() {
        val requested = CountDownLatch(1)
        val resume = CountDownLatch(1)
        beforeLeaseReply = { requested.countDown(); resume.await(3, TimeUnit.SECONDS) }
        val a = link()
        val worker = thread { runCatching { a.open() } }
        assertTrue(requested.await(3, TimeUnit.SECONDS))
        a.close()
        resume.countDown()
        worker.join(5000)
        a.close(wait = true)
        assertFalse(a.valid())
        assertEquals(1, actions.count { it == "cancelled/connect" })
        assertFalse(actions.contains("close/connect"))
    }

    @Test fun pendingRenewalAndIrreversibleClearHaveDifferentTeardown() {
        val a = link()
        a.open(); a.commit(); a.next(false)
        a.close(wait = true)
        assertEquals(listOf("commit/renew", "cancelled/renew", "close/connect"), actions.takeLast(3))
        val b = link()
        b.open(); b.commit(); b.next(true)
        assertTrue(b.uncertain())
        b.close(wait = true)
        assertTrue(actions.contains("uncertain/board_clear"))
        assertFalse(actions.contains("cancelled/board_clear"))
    }

    @Test fun discoveryRoutesOldLrAndRemembersPartialAuth() {
        v2 = true
        val a = link()
        a.prepareLink(oldBond = true)
        assertTrue(actions.isEmpty())
        a.discover(false, false)
        assertFalse(a.managed)
        a.commit()
        assertTrue(a.active())
        a.close(wait = true)
        for (pair in listOf(true to false, false to true, false to false)) {
            val b = link()
            b.prepareLink(oldBond = true)
            denied { b.discover(pair.first, pair.second) }
            assertFalse(b.active())
        }
        assertEquals(1, actions.count { it == "query/query" })
    }

    @Test fun legacyReleaseDoesNotScan() {
        val a = link()
        a.open(media = "cleared")
        a.locateRelease { error("radio unavailable") }
        a.commit(); a.close(wait = true)
        assertEquals(listOf("query/query", "release/release", "commit/release"), actions)
    }

    private fun localClient() = OkHttpClient.Builder().addInterceptor { chain ->
            val r = chain.request()
            chain.proceed(r.newBuilder().url(r.url.newBuilder().scheme("http").host("127.0.0.1")
                .port(server.localPort).build()).build())
        }.build()

    @Test fun pinnedV1StillUsesLeaseWhenBothVersionsAdvertised() {
        managed = true
        v2 = true
        fields["server"] = "https://example.invalid/base"
        val local = localClient()
        store.edit().putString("instance:https://example.invalid/base", "i").putString("hw:i:$lr", key).apply()
        val a = Ownership(prefs, store, lr, "old", 32, false, { now }, { same }, local)
        a.prepareLink(oldBond = true)
        a.discover(true, true)
        assertTrue(a.managed)
        assertFalse(a.v2)
        assertFalse(a.active())
        assertEquals(listOf("query/query", "lease/connect"), actions)
        a.close(wait = true)
    }

    @Test fun managedReleaseResolvesRotatedR2cAndCannotCancelAfterGrantRequest() {
        managed = true
        // Keep the real ownership client and route only this test's HTTP requests to the local peer.
        fields["server"] = "https://example.invalid/base"
        val local = localClient()
        val a = Ownership(prefs, store, lr, "old", -1, false, { now }, { same }, local)
        a.open(media = "replaced")
        val row = mapOf("name" to lr, "address" to "new-A1:B2", "fullNameConfirmed" to true, "busy" to false, "state" to 32)
        denied { RecorderScan.unique(listOf(row), lr, "old", false) }
        a.locateRelease { RecorderScan.unique(listOf(row), lr, "old", true) }
        assertEquals("new-A1:B2", a.address)
        val challenge = ByteArray(133).also { it[0] = 3; it[33] = 1 }
        val frames = RecorderAuth.frames(2, challenge).iterator()
        denied { a.prove({ _, _, _ -> }, { frames.next() }) } // peer omits the signed ticket
        a.close(wait = true)
        assertTrue(actions.contains("grant/release"))
        assertFalse(actions.contains("cancelled/release"))
    }

    @Test fun oldServerAndMalformedOrMissingCapabilities() {
        version = false
        denied { link().open() }
        denied { link(explicit = true).open(oldBond = true) }
        val a = link()
        a.open(oldBond = true); a.commit(); assertTrue(a.active())
        denied { a.next(true) }
        version = true; lifetime = 301
        denied { link().open() }
        version = false
        denied { link().open(oldBond = true) }
    }

    @Test fun staleForceAndSharedClear() {
        fields.putAll(mapOf("bindPending" to true, "bindForce" to true, "bleKicked" to true, "source" to "mic"))
        Ownership.migrate(prefs)
        assertFalse(fields.keys.any { it in listOf("bleName", "bleAddress", "bindPending", "bindForce") })
        assertEquals(true, fields["bleKicked"]); assertEquals("mic", fields["source"])
        state = "shared_with_me"
        val a = link()
        a.open(); a.commit(); a.select()
        denied { a.next(true) }
        denied { link().open(media = "cleared") }
    }
}
