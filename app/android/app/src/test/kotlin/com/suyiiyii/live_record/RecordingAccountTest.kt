package com.suyiiyii.live_record

import android.content.SharedPreferences
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.lang.reflect.Proxy
import java.net.ServerSocket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

class RecordingAccountTest {
    @Test fun syncTraceHexKeepsEveryByteAndItsLeadingZero() {
        val all = ByteArray(256) { it.toByte() }
        assertEquals(all.joinToString("") { "%02x".format(it) }, Bean.hex(all))
        assertEquals("", Bean.hex(byteArrayOf()))
    }

    @get:Rule val tmp = TemporaryFolder()

    private fun preferences(): SharedPreferences {
        val data = ConcurrentHashMap<String, Any>()
        lateinit var edit: SharedPreferences.Editor
        edit = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { _, m, a ->
            when (m.name) {
                "putString", "putLong", "putBoolean", "putInt" -> {
                    if (a[1] == null) data.remove(a[0] as String) else data[a[0] as String] = a[1]
                    edit
                }
                "remove" -> { data.remove(a[0] as String); edit }
                "commit" -> true
                else -> null
            }
        } as SharedPreferences.Editor
        return Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
            when (m.name) {
                "getAll" -> data.toMap()
                "getString", "getLong", "getInt", "getBoolean" -> data[a[0] as String] ?: a[1]
                "contains" -> data.containsKey(a[0] as String)
                "edit" -> edit
                else -> null
            }
        } as SharedPreferences
    }

    private fun endpoint(value: String, server: String = "https://host.invalid") = UploadTarget.from(server, value)!!

    @Test fun onlySelfHostedGlancePollsEvenWhenLegacyQueueBecomesManaged() {
        val prefs = preferences()
        val target = endpoint("first")
        prefs.edit().putString("server", target.server).putString("token", target.token).apply()
        assertEquals("", Uploader.glanceQuery(true, prefs)) // no permission on upgrade
        // Legacy prefs containing glancePollTalk=true WITHOUT managedAuth key must stay disabled until Flutter rebinds.
        prefs.edit().putBoolean("glancePollTalk", true).apply()
        assertEquals("", Uploader.glanceQuery(true, prefs))
        // Explicit self-hosted flag enables polling.
        prefs.edit().putBoolean("managedAuth", false).apply()
        assertEquals("&glance=1", Uploader.glanceQuery(true, prefs))
        assertEquals("", Uploader.glanceQuery(false, prefs))
        val selected = QueueIdentity.bind(preferences(), QueueIdentity.LEGACY,
            { if (it == QueueIdentity.LEGACY) prefs else preferences() }, target, "one") {}
        assertEquals(QueueIdentity.LEGACY, selected)
        assertEquals("", Uploader.glanceQuery(true, prefs))
    }

    @Test fun legacyPreferenceWithoutManagedAuthKeyDisablesGlancePollUntilRebound() {
        val state = preferences()
        val legacyPrefs = preferences()
        val target = endpoint("legacy-tok", "https://legacy.invalid")
        // Simulate upgrade from older build that wrote glancePollTalk=true before managedAuth existed.
        legacyPrefs.edit()
            .putString("server", target.server)
            .putString("token", target.token)
            .putBoolean("glancePollTalk", true)
            .apply()
        assertFalse(legacyPrefs.contains("managedAuth"))
        assertEquals("", Uploader.glanceQuery(true, legacyPrefs))

        // Rebind without explicit pollTalk still fails closed instead of trusting legacy glancePollTalk=true.
        val scope = QueueIdentity.bind(
            state, QueueIdentity.LEGACY,
            { if (it == QueueIdentity.LEGACY) legacyPrefs else preferences() },
            target, null, allowGlancePoll = null, hasUploadToken = false,
        ) {}
        assertEquals(QueueIdentity.LEGACY, scope)
        assertEquals("", Uploader.glanceQuery(true, legacyPrefs))

        // Once Flutter explicitly rebinds as self-hosted (allowGlancePoll=true), polling resumes.
        QueueIdentity.bind(
            state, QueueIdentity.LEGACY,
            { if (it == QueueIdentity.LEGACY) legacyPrefs else preferences() },
            target, null, allowGlancePoll = true, hasUploadToken = false,
        ) {}
        assertEquals("&glance=1", Uploader.glanceQuery(true, legacyPrefs))
    }

    @Test fun managedAccountWithoutAccountIdNeverEnablesGlancePollOnStartOrColdStart() {
        val state = preferences()
        val stores = mutableMapOf<String, SharedPreferences>()
        fun prefs(scope: String) = stores.getOrPut(scope) { preferences() }
        val target = endpoint("upload-only-tok", "https://cloud.invalid")

        // 1. Managed login with empty accountId + separate uploadToken (pollTalk=false).
        val managedScope = QueueIdentity.bind(
            state, QueueIdentity.OFF, ::prefs, target, null,
            allowGlancePoll = false, hasUploadToken = true,
        ) {}
        assertTrue(prefs(managedScope).getBoolean("managedAuth", false))
        assertFalse(prefs(managedScope).getBoolean("glancePollTalk", true))
        assertEquals("", Uploader.glanceQuery(true, prefs(managedScope)))

        // 2. Restarting recording (`start` rebind) without accountId still keeps managedAuth=true & no &glance=1.
        val rebound = QueueIdentity.bind(
            state, managedScope, ::prefs, target, null,
            allowGlancePoll = null, hasUploadToken = false,
        ) {}
        assertEquals(managedScope, rebound)
        assertTrue(prefs(rebound).getBoolean("managedAuth", false))
        assertEquals("", Uploader.glanceQuery(true, prefs(rebound)))

        // 3. Cold-start Uploader reads persisted prefs directly: even if glancePollTalk were toggled stale,
        //    managedAuth=true prevents &glance=1 (avoiding upload HTTP 403).
        prefs(rebound).edit().putBoolean("glancePollTalk", true).apply()
        assertEquals("", Uploader.glanceQuery(true, prefs(rebound)))

        // 4. Self-hosted account with explicit allowGlancePoll=true enables &glance=1.
        val selfTarget = endpoint("static-tok", "https://self.invalid")
        val selfScope = QueueIdentity.bind(
            state, rebound, ::prefs, selfTarget, null,
            allowGlancePoll = true, hasUploadToken = false,
        ) {}
        assertFalse(prefs(selfScope).getBoolean("managedAuth", true))
        assertTrue(prefs(selfScope).getBoolean("glancePollTalk", false))
        assertEquals("&glance=1", Uploader.glanceQuery(true, prefs(selfScope)))
    }

    @Test fun verifiedMoveKeepsTheQueueAcrossRestartOnlyForTheSameCredential() {
        val state = preferences()
        val stores = mutableMapOf<String, SharedPreferences>()
        fun prefs(scope: String) = stores.getOrPut(scope) { preferences() }
        val a = endpoint("first")
        val b = endpoint("first", "https://new.invalid")
        val first = QueueIdentity.bind(state, QueueIdentity.OFF, ::prefs, a, null) {}
        assertFalse(QueueIdentity.rememberMove(state, first, a, b.server, a.server))
        assertTrue(QueueIdentity.rememberMove(state, first, a, a.server, b.server))
        assertEquals(first, QueueIdentity.bind(state, first, ::prefs, b, null) { fail() })
        assertEquals(b.server, prefs(first).uploadTarget()?.server)
        assertEquals(first, QueueIdentity.bind(state, first, ::prefs, b, null) { fail() })
        assertNotEquals(first, QueueIdentity.bind(state, first, ::prefs, endpoint("other", b.server), null) {})
    }

    @Test fun flatDirectoryRequiresProof() {
        val a = endpoint("alpha")
        val b = endpoint("bravo")
        val flat = File(tmp.root, "chunks/1000.ogg").apply { parentFile!!.mkdirs(); writeText("first") }
        for (old in listOf(null, b, endpoint("alpha", "https://other.invalid"))) {
            val scope = QueueIdentity.select(null, old, a, "one").scope
            assertNotEquals(QueueIdentity.LEGACY, scope)
            assertTrue(Uploader.queue(File(QueueIdentity.root(tmp.root, scope), "chunks")).isEmpty())
            assertTrue(flat.exists())
        }
        val known = QueueIdentity.select(null, a, b, "two")
        val owner = QueueIdentity.select(known.original, null, a, "one")
        assertEquals(QueueIdentity.LEGACY, owner.scope)
        assertEquals(listOf(flat), Uploader.queue(File(QueueIdentity.root(tmp.root, owner.scope), "chunks")))
        // Only the same managed account on this server can rotate that first credential.
        assertEquals(QueueIdentity.LEGACY, QueueIdentity.select(owner.original, null, b, "one").scope)
        assertNotEquals(QueueIdentity.LEGACY, QueueIdentity.select(owner.original, null, a, "two").scope)
        assertNotEquals(QueueIdentity.LEGACY, QueueIdentity.select(owner.original, null, a, null).scope)
    }

    @Test fun switchLogoutAndReturnKeepIndependentBacklogs() {
        val state = preferences()
        val stores = mutableMapOf<String, SharedPreferences>()
        fun prefs(scope: String) = stores.getOrPut(scope) { preferences() }
        var scope = QueueIdentity.OFF
        var retired = 0
        fun choose(account: UploadTarget?, id: String?) {
            scope = QueueIdentity.bind(state, scope, ::prefs, account, id) { retired++ }
        }
        fun root() = QueueIdentity.root(tmp.root, scope)
        fun epoch() = state.getLong(QueueIdentity.EPOCH, 0)
        choose(endpoint("alpha"), "one")
        val first = scope
        val issued = epoch()
        val board = "board"
        val files = listOf("chunks/1000.ogg", "chunks/2000@$board.part", "bean/board.json",
            "recorder/board/data", "devlog.jsonl", "devlog-1000.send")
        for (name in files) File(root(), name).apply { parentFile!!.mkdirs(); writeText("first") }
        prefs(scope).edit().putLong("hold:board", 10).putLong("end:board", 3000)
            .putString("bleName", "board").putBoolean("active", true).apply()
        choose(endpoint("rotate"), "one")
        assertEquals(issued, epoch())
        assertEquals(first, scope)
        assertEquals("rotate", prefs(first).uploadTarget()!!.token)
        choose(endpoint("bravo"), "two")
        assertNotEquals(first, scope)
        assertFalse(prefs(first).getBoolean("active", true))
        assertNull(prefs(first).uploadTarget())
        assertFalse(prefs(scope).contains("end:board"))
        assertFalse(prefs(scope).contains("hold:board"))
        assertNull(prefs(scope).getString("bleName", null))
        files.forEach { assertFalse(File(root(), it).exists()) }
        File(root(), files.first()).apply { parentFile!!.mkdirs(); writeText("second") }
        choose(null, null)
        assertEquals(QueueIdentity.OFF, scope)
        assertNull(prefs(scope).uploadTarget())
        choose(endpoint("rotated"), "one")
        assertEquals(first, scope)
        assertNotEquals(issued, epoch())
        assertEquals(4, retired)
        assertEquals(10L, prefs(scope).getLong("hold:board", 0))
        assertEquals(3000L, prefs(scope).getLong("end:board", 0))
        files.forEach { assertEquals("first", File(root(), it).readText()) }
        choose(endpoint("rotated", "https://other.invalid"), "one")
        assertNotEquals(first, scope)
        choose(endpoint("self-a"), null)
        val local = scope
        choose(endpoint("self-b"), null)
        assertNotEquals(local, scope)
        choose(endpoint("self-a", "https://host.invalid/"), null)
        assertEquals(local, scope)
    }

    /** The request left under A. No answer, including a definitive decode failure or 401,
     * may mutate the outgoing queue or the global recorder now belonging to B. */
    @Test fun inFlightAnswersCannotPublishAcrossAccounts() {
        for (status in listOf(200, 400, 401)) {
            val dir = tmp.newFolder()
            val piece = File(dir, "1000.ogg").apply { writeBytes(ByteArray(4)) }
            val prefs = preferences()
            val got = CountDownLatch(1)
            val release = CountDownLatch(1)
            ServerSocket(0).use { server ->
                val endpoint = "http://127.0.0.1:${server.localPort}"
                val responder = thread(isDaemon = true) {
                    server.accept().use { socket ->
                        val input = socket.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                        val headers = generateSequence { input.readLine() }.takeWhile { it.isNotEmpty() }.toList()
                        val n = headers.first { it.startsWith("Content-Length:", true) }.substringAfter(":").trim().toInt()
                        repeat(n) { input.read() }
                        got.countDown()
                        release.await(5, TimeUnit.SECONDS)
                        val body = if (status == 400) """{"detail":"could not decode"}""" else
                            """{"seconds":1,"talk":{"state":"going"},"slice":{"foreground":1,"background":2,"screenOff":3}}"""
                        socket.getOutputStream().write(("HTTP/1.1 $status Test\r\nContent-Length: ${body.length}\r\n" +
                            "Connection: close\r\n\r\n$body").toByteArray())
                    }
                }
                val up = Uploader(prefs, dir, endpoint, "first", "phone", null)
                up.start()
                try {
                    assertTrue(got.await(5, TimeUnit.SECONDS))
                    up.retire()
                    RecorderService.talk = null
                    RecorderService.slicer = Slicer(tmp.newFolder(), 7, 8, 9)
                    release.countDown()
                    responder.join(3000)
                    up.join(3000)
                    assertFalse(up.isAlive)
                    assertTrue(piece.exists())
                    assertEquals(7, RecorderService.slicer!!.fgS)
                    assertNull(RecorderService.talk)
                    assertEquals(0L, up.haltedAt)
                    assertTrue(prefs.all.isEmpty())
                } finally {
                    up.retire()
                    release.countDown()
                    RecorderService.slicer = null
                    RecorderService.talk = null
                }
            }
        }
    }

    @Test fun aMatchingOldTokenMustNotHideAnExistingManagedDirectory() {
        val original = endpoint("old")
        val first = QueueIdentity.select(null, original, endpoint("new"), "one")
        val dir = QueueIdentity.root(tmp.root, first.scope)
        File(dir, "chunks/1000.ogg").apply { parentFile!!.mkdirs(); writeText("managed") }
        val legacy = File(tmp.root, "chunks/2000.ogg").apply { parentFile!!.mkdirs(); writeText("flat") }
        val replay = QueueIdentity.select(first.original, null, original, "one") { QueueIdentity.root(tmp.root, it).exists() }
        assertEquals(first.scope, replay.scope)
        assertEquals(first.original, replay.original)
        assertEquals("flat", legacy.readText())
        assertEquals("managed", Uploader.queue(File(QueueIdentity.root(tmp.root, replay.scope), "chunks")).single().readText())
    }

    @Test fun verifyOnlyNeverChangesTheOwnerOrAcceptsAnUnidentifiedLegacyToken() {
        val target = endpoint("native")
        val id = QueueIdentity.key(target, "one")
        assertTrue(QueueIdentity.matches(id, null, target, target.server + "/", "one"))
        assertTrue(QueueIdentity.matches(QueueIdentity.LEGACY, id, target, target.server, "one"))
        assertFalse(QueueIdentity.matches(QueueIdentity.LEGACY, null, target, target.server, "one"))
        assertFalse(QueueIdentity.matches(QueueIdentity.LEGACY, QueueIdentity.key(target, null), target, target.server, "one"))
        assertFalse(QueueIdentity.matches(id, null, target, target.server, "two"))
        assertFalse(QueueIdentity.matches(id, null, target, "https://elsewhere.invalid", "one"))
        assertFalse(QueueIdentity.matches(id, null, null, target.server, "one"))
        assertFalse(QueueIdentity.matches(id, null, target, target.server, ""))
        assertFalse(QueueIdentity.matches(QueueIdentity.OFF, null, target, target.server, "one"))
    }

    @Test fun coldStartRecoversPartOnlyQueuesBeforeStatusAndUpload() {
        val dir = tmp.newFolder()
        val board = "board"
        val unfinished = File(dir, "1000@$board.part").apply { writeText("interrupted") }
        QueueRecovery.prepare(dir, authorized = false, producing = false)
        QueueRecovery.prepare(dir, authorized = true, producing = true)
        assertTrue(unfinished.exists())
        assertTrue(Uploader.queue(dir).isEmpty())
        QueueRecovery.prepare(dir, authorized = true, producing = false)
        assertEquals("interrupted", Uploader.queue(dir).single().readText())
        assertFalse(unfinished.exists())
        val active = File(dir, "2000.part").apply { writeText("open") }
        QueueRecovery.prepare(dir, authorized = true, producing = false)
        assertTrue(active.exists())
    }

    @Test fun coldStartNeverOverwritesACollision() {
        val dir = tmp.newFolder()
        val good = File(dir, "1000.ogg").apply { writeText("final") }
        val conflicting = File(dir, "1000.part").apply { writeText("partial") }
        val invalid = File(dir, "unrelated.part").apply { writeText("unrelated") }
        QueueRecovery.prepare(dir, authorized = true, producing = false)
        assertEquals(listOf(good), Uploader.queue(dir))
        assertEquals("final", good.readText())
        assertEquals("partial", conflicting.readText())
        assertTrue(invalid.exists())
    }

    @Test fun selfHostedQueueOwnerAdoptsInPlaceAcrossFlatPerTokenAndMovedQueuesWithoutTouchingAccountId() {
        val state = preferences()
        val stores = mutableMapOf<String, SharedPreferences>()
        fun prefs(scope: String) = stores.getOrPut(scope) { preferences() }

        // 1. Flat legacy queue adopted in-place when queueOwner arrives with matching valid token.
        val legacyDir = File(tmp.root, "chunks").apply { mkdirs() }
        val flatPiece = File(legacyDir, "1000.ogg").apply { writeText("flat-audio") }
        val tok1 = endpoint("tok-1", "http://lan-a.example.invalid:8770")
        prefs(QueueIdentity.LEGACY).edit().putString("server", tok1.server).putString("token", tok1.token).apply()

        val adopted = QueueIdentity.bind(
            state, QueueIdentity.LEGACY, ::prefs, tok1, accountId = null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            allowGlancePoll = true, hasUploadToken = false,
            queueOwner = "qo_alice", instanceId = "inst_home", serverId = "srv_home",
        ) { fail("in-place adoption must not detach") }
        assertEquals(QueueIdentity.LEGACY, adopted)
        assertNull(prefs(adopted).getString("accountId", null))
        assertFalse(prefs(adopted).getBoolean("managedAuth", true))
        assertEquals("&glance=1", Uploader.glanceQuery(true, prefs(adopted)))
        assertEquals("flat-audio", flatPiece.readText())

        // 2. Re-login with NEW token for the SAME (instanceId, path, queueOwner) keeps the exact same directory.
        val epochBefore = state.getLong(QueueIdentity.EPOCH, 0)
        val tok2 = endpoint("tok-2", "http://lan-a.example.invalid:8770")
        val rebound = QueueIdentity.bind(
            state, adopted, ::prefs, tok2, accountId = null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            allowGlancePoll = true, hasUploadToken = false,
            queueOwner = "qo_alice", instanceId = "inst_home", serverId = "srv_home",
        ) { fail("same queueOwner re-login must stay in place") }
        assertEquals(QueueIdentity.LEGACY, rebound)
        assertEquals(tok2.token, prefs(rebound).uploadTarget()?.token)
        assertEquals(epochBefore, state.getLong(QueueIdentity.EPOCH, 0))

        // 3. Trusted address change (new LAN IP, same instanceId & queueOwner) preserves the same queue.
        val moved = endpoint("tok-2", "http://lan-b.example.invalid:8770")
        assertTrue(QueueIdentity.rememberMove(state, rebound, tok2, tok2.server, moved.server))
        val afterMove = QueueIdentity.bind(
            state, rebound, ::prefs, moved, accountId = null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            allowGlancePoll = true, hasUploadToken = false,
            queueOwner = "qo_alice", instanceId = "inst_home", serverId = "srv_home",
        ) { fail("trusted move must preserve queue") }
        assertEquals(QueueIdentity.LEGACY, afterMove)
        assertEquals(moved.server, prefs(afterMove).uploadTarget()?.server)

        // 4. Different queueOwner (Bob) on the SAME server strictly isolates into a separate queue.
        var detached = 0
        val bobTok = endpoint("tok-bob", moved.server)
        val bobScope = QueueIdentity.bind(
            state, afterMove, ::prefs, bobTok, accountId = null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            allowGlancePoll = true, hasUploadToken = false,
            queueOwner = "qo_bob", instanceId = "inst_home", serverId = "srv_home",
        ) { detached++ }
        assertEquals(1, detached)
        assertNotEquals(QueueIdentity.LEGACY, bobScope)
        assertTrue(flatPiece.exists())
        assertTrue(Uploader.queue(File(QueueIdentity.root(tmp.root, bobScope), "chunks")).isEmpty())

        // 5. Logging back into Alice (with a 3rd token!) returns right back to Alice's original queue.
        val tok3 = endpoint("tok-3", moved.server)
        val aliceBack = QueueIdentity.bind(
            state, bobScope, ::prefs, tok3, accountId = null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            allowGlancePoll = true, hasUploadToken = false,
            queueOwner = "qo_alice", instanceId = "inst_home", serverId = "srv_home",
        ) { detached++ }
        assertEquals(2, detached)
        assertEquals(QueueIdentity.LEGACY, aliceBack)
        assertEquals(tok3.token, prefs(aliceBack).uploadTarget()?.token)
        assertTrue(flatPiece.exists())
    }

    @Test fun sameQueueOwnerWithSecondHistoricalQueueRegistersBothWithoutOverwriting() {
        val state = preferences()
        val stores = mutableMapOf<String, SharedPreferences>()
        fun prefs(scope: String) = stores.getOrPut(scope) { preferences() }

        // First queue adopted under qo_alice
        val tok1 = endpoint("tok-1", "https://srv.invalid/app")
        val s1 = QueueIdentity.bind(state, QueueIdentity.OFF, ::prefs, tok1, null) {}
        File(QueueIdentity.root(tmp.root, s1), "chunks/1000.ogg").apply { parentFile!!.mkdirs(); writeText("q1") }
        val primary = QueueIdentity.bind(
            state, s1, ::prefs, tok1, null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            queueOwner = "qo_alice", instanceId = "inst_1",
        ) {}
        assertEquals(s1, primary)

        // Second historical queue created before learning queueOwner (e.g. token-only session on same server)
        val tok2 = endpoint("tok-2", "https://srv.invalid/app")
        val s2 = QueueIdentity.bind(state, primary, ::prefs, tok2, null) {}
        assertNotEquals(primary, s2)
        File(QueueIdentity.root(tmp.root, s2), "chunks/2000.ogg").apply { parentFile!!.mkdirs(); writeText("q2") }

        // Now s2 learns it ALSO belongs to qo_alice: primary stays primary, s2 is registered for sequential drain.
        val rebound = QueueIdentity.bind(
            state, s2, ::prefs, tok2, null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            queueOwner = "qo_alice", instanceId = "inst_1",
        ) {}
        assertEquals(primary, rebound)
        val qoKey = QueueIdentity.selfOwnerKey(tok2.server, "qo_alice", "inst_1", null)
        assertEquals(listOf(s2), QueueIdentity.drainScopes(state, qoKey, primary))
        assertTrue(File(QueueIdentity.root(tmp.root, s1), "chunks/1000.ogg").exists())
        assertTrue(File(QueueIdentity.root(tmp.root, s2), "chunks/2000.ogg").exists())
    }

    @Test fun verifyServerEd25519AcceptsValidSignatureAndRejectsTampering() {
        val kp = com.google.crypto.tink.subtle.Ed25519Sign.KeyPair.newKeyPair()
        val enc = java.util.Base64.getUrlEncoder().withoutPadding()
        val pubB64 = enc.encodeToString(kp.publicKey)
        val msg = "alldayrec-verify-ed25519-v1\nsrv-1\ninst-1\nnonce-12345678901234567890123456789012\n1798848000"
        val sig = com.google.crypto.tink.subtle.Ed25519Sign(kp.privateKey).sign(msg.toByteArray(Charsets.UTF_8))
        val sigB64 = enc.encodeToString(sig)

        assertTrue(verifyServerEd25519(pubB64, sigB64, msg))
        assertFalse(verifyServerEd25519(pubB64, sigB64, msg + "x"))
        val otherKp = com.google.crypto.tink.subtle.Ed25519Sign.KeyPair.newKeyPair()
        assertFalse(verifyServerEd25519(enc.encodeToString(otherKp.publicKey), sigB64, msg))
        assertFalse(verifyServerEd25519("not-valid", sigB64, msg))
        assertFalse(verifyServerEd25519(pubB64, sigB64 + "=", msg))
    }

    @Test fun sameTokenOnDifferentServerOrDifferentOwnerNeverCrossAdopts() {
        val state = preferences()
        val stores = mutableMapOf<String, SharedPreferences>()
        fun prefs(scope: String) = stores.getOrPut(scope) { preferences() }

        // Alice on Server A owns legacy queue with token "shared-tok".
        val legacyDir = File(tmp.root, "chunks").apply { mkdirs() }
        val alicePiece = File(legacyDir, "1000.ogg").apply { writeText("alice-audio") }
        val tokA = endpoint("shared-tok", "http://srv-a.example.invalid:8770")
        prefs(QueueIdentity.LEGACY).edit().putString("server", tokA.server).putString("token", tokA.token).apply()

        val aliceScope = QueueIdentity.bind(
            state, QueueIdentity.LEGACY, ::prefs, tokA, accountId = null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            queueOwner = "qo_alice", instanceId = "inst_a",
        ) {}
        assertEquals(QueueIdentity.LEGACY, aliceScope)

        // 1. Same token on a DIFFERENT server (Server B) MUST strictly isolate (no adoption, no drain).
        val tokB = endpoint("shared-tok", "http://srv-b.example.invalid:8770")
        val srvBScope = QueueIdentity.bind(
            state, aliceScope, ::prefs, tokB, accountId = null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            queueOwner = "qo_srv_b", instanceId = "inst_b",
        ) {}
        assertNotEquals(aliceScope, srvBScope)
        val qoBKey = QueueIdentity.selfOwnerKey(tokB.server, "qo_srv_b", "inst_b", null)
        assertTrue(QueueIdentity.drainScopes(state, qoBKey, srvBScope).isEmpty())
        assertTrue(alicePiece.exists())

        // 2. Same token on the SAME server A, but DIFFERENT queue_owner (e.g. DB deleted & recreated) MUST strictly isolate.
        val aliceBack = QueueIdentity.bind(
            state, srvBScope, ::prefs, tokA, accountId = null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            queueOwner = "qo_alice", instanceId = "inst_a",
        ) {}
        assertEquals(QueueIdentity.LEGACY, aliceBack)

        val recreatedScope = QueueIdentity.bind(
            state, aliceBack, ::prefs, tokA, accountId = null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            queueOwner = "qo_recreated_db", instanceId = "inst_a",
        ) {}
        assertNotEquals(QueueIdentity.LEGACY, recreatedScope)
        val qoRecreatedKey = QueueIdentity.selfOwnerKey(tokA.server, "qo_recreated_db", "inst_a", null)
        assertTrue(QueueIdentity.drainScopes(state, qoRecreatedKey, recreatedScope).isEmpty())
        assertTrue(alicePiece.exists())

        // 3. Rebinding same credentials with clearHalt = false (e.g. hardware syncDevices) preserves persisted halt.
        prefs(recreatedScope).edit().putLong("haltedAt", 12345L).putString("haltedReason", "auth").apply()
        val sameAgain = QueueIdentity.bind(
            state, recreatedScope, ::prefs, tokA, accountId = null,
            hasDirectory = { QueueIdentity.root(tmp.root, it).exists() },
            queueOwner = "qo_recreated_db", instanceId = "inst_a",
            clearHalt = false,
        ) {}
        assertEquals(recreatedScope, sameAgain)
        assertEquals(12345L, prefs(recreatedScope).getLong("haltedAt", 0L))
        assertEquals("auth", prefs(recreatedScope).getString("haltedReason", null))

        // 4. Stale removeDrainScope for a non-active ownerKey is ignored.
        val qoAliceKey = QueueIdentity.selfOwnerKey(tokA.server, "qo_alice", "inst_a", null)!!
        state.edit().putString("qoDrain:$qoAliceKey", "old-scope").commit()
        QueueIdentity.removeDrainScope(state, qoAliceKey, "old-scope")
        assertEquals(listOf("old-scope"), QueueIdentity.drainScopes(state, qoAliceKey, aliceScope))
    }
}
