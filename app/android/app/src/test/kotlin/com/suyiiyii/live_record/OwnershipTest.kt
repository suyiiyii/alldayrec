package com.suyiiyii.live_record

import android.content.SharedPreferences
import com.sun.net.httpserver.HttpServer
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.lang.reflect.Proxy
import java.net.InetSocketAddress

/** Local HTTP peer for the real native permit client. No Android services or wall-clock sleeps. */
class OwnershipTest {
    private val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
    private val lr = "LR-R2C-A1B2"
    private val fields = mutableMapOf<String, Any>("bleName" to lr, "bleAddress" to "old",
        "server" to "http://127.0.0.1:" + server.address.port + "/base", "token" to "example")
    private val prefs = preferences(fields)
    private val store = preferences(mutableMapOf())
    private var now = 0L
    private var same = true
    private var version = true
    private var state = "owned_by_me"
    private var epoch = 1
    private var ref = "board"
    private var lifetime = 300
    private val actions = mutableListOf<String>()
    private fun preferences(v: MutableMap<String, Any>): SharedPreferences {
        val loader = javaClass.classLoader
        val edit = Proxy.newProxyInstance(loader, arrayOf(SharedPreferences.Editor::class.java)) { proxy, m, a ->
            when (m.name) {
                "apply" -> null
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

    @Before fun start() {
        server.createContext("/base/api/") { e ->
            e.use {
                check(e.requestHeaders.getFirst("Authorization") == "Bearer example")
                val path = e.requestURI.path.substringAfterLast("/")
                val data = if (path == "client-config") {
                    if (version) """{"recorder_ownership":{"ownership_version":1,"instance_id":"i","tenant_uid":"t",
                      "subject_id":"s","credential_id":null,"permissions":["use","manage"],"protocol_versions":[]}}""" else "{}"
                } else {
                    val q = JSONObject(e.requestBody.reader().readText())
                    val op = q.optString("action", path)
                    actions.add("$path/$op")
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
                val bytes = data.toByteArray()
                e.sendResponseHeaders(200, bytes.size.toLong())
                e.responseBody.write(bytes)
            }
        }
        server.start()
    }
    @After fun stop() = server.stop(0)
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
            state = "unknown"
            denied { link("D3200-CAFE", flags = bit).open() }
            state = "owned_by_me"
            val a = link("D3200-CAFE", flags = bit)
            a.open(); a.commit(); a.select()
            assertTrue(a.active())
            denied { a.next(true) }
        }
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
