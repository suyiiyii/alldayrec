package com.suyiiyii.live_record

import com.google.crypto.tink.subtle.Ed25519Sign
import com.google.crypto.tink.subtle.Ed25519Verify
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

class TenantCertStoreTest {
    @get:Rule val temp = TemporaryFolder()
    private val root = Ed25519Sign.KeyPair.newKeyPair()
    private val issued = mutableListOf<String>()
    private val name = "LR-R2C-CAFE"
    private var online = true
    private var requests = 0
    private var corrupt: (JSONObject) -> Unit = {}
    private var current = true

    private fun issue(tenant: String, pub: String): JSONObject {
        issued.add(pub)
        val now = System.currentTimeMillis() / 1000
        val expires = now + TenantCertAuth.LIFETIME
        val hash = sha256(tenant.toByteArray())
        val header = ByteBuffer.allocate(113).order(ByteOrder.LITTLE_ENDIAN).put(1)
            .put(hash).put(root.publicKey).put(pub.binary(32)).putLong(now).putLong(expires).array()
        val cert = header + Ed25519Sign(root.privateKey).sign("LR2/CERT".toByteArray() + header)
        return JSONObject().put("ok", true).put("protocol_version", 2).put("cert_version", 1)
            .put("tenant_id", tenant).put("tenant_id_hash", hash.encoded()).put("tenant_root_pub", root.publicKey.encoded())
            .put("issued_at", now).put("expires_at", expires).put("phone_pub", pub).put("cert", cert.encoded()).also(corrupt)
    }

    private var configVersions = "[2]"
    private val client = OkHttpClient.Builder().addInterceptor { chain ->
        requests++
        if (!online) throw java.io.IOException("offline")
        val req = chain.request()
        assertTrue(req.isHttps)
        val tenant = checkNotNull(req.header("Authorization")).removePrefix("Bearer ")
        val reply = when (req.url.encodedPath) {
            "/base/api/client-config" -> JSONObject("""{"recorder_ownership":{"tenant_uid":"$tenant",
                "instance_id":"example","protocol_versions":$configVersions,
                "certificate_endpoint":"/api/recorder-ownership/certificate"}}""")
            "/base/api/recorder-ownership/certificate" -> {
                assertEquals("POST", req.method)
                val request = JSONObject(Buffer().also { req.body!!.writeTo(it) }.readUtf8())
                assertEquals(1, request.length())
                issue(tenant, request.getString("phone_pub"))
            }
            else -> error("unexpected request: ${req.url.encodedPath}")
        }
        Response.Builder().protocol(Protocol.HTTP_1_1).code(200).message("OK").request(req)
            .header("Cache-Control", "no-store").body(reply.toString().toResponseBody()).build()
    }.build()

    private inner class Phone(val dir: File, val tenant: String = "A", val base: String = "https://example.invalid/base") {
        val store = preferences(mutableMapOf())
        val fields = mutableMapOf<String, Any>("server" to base, "token" to tenant, "bleName" to name, "bleAddress" to "device")
        val prefs = preferences(fields)
        fun warm() = TenantCertStore(dir, store, client, prefs.uploadTarget()!!, null, tenant) { current }.obtain()
        fun link(explicit: Boolean = false) = Ownership(prefs, store, name, "device", 32, explicit,
            { 0L }, { current }, client, dir).also { it.prepareLink(confirmErase = { true }); it.discover(true, true) }
    }

    private inner class Peripheral(val state: Int, val erase: Boolean = false, val reject: Int = 0) {
        var pairs = 0
        var audio = 0
        private val incoming = ArrayDeque<ByteArray>()
        private val challenge = byteArrayOf(1, state.toByte()) + java.security.SecureRandom().generateSeed(32)
        private val ready = byteArrayOf(if (erase) 1 else 0) + java.security.SecureRandom().generateSeed(32)
        private lateinit var cert: ByteArray
        private lateinit var verify: Ed25519Verify

        fun connect(access: Ownership): Int {
            var message = byteArrayOf()
            fun reply(type: Int, bytes: ByteArray) { incoming.addAll(TenantCertAuth.frames(type, bytes)) }
            val outcome = access.proveV2({ type, frame, _ ->
                assertFalse(access.active())
                if (type == 5 && message.isEmpty()) pairs++
                message += frame.copyOfRange(6, frame.size)
                if (message.size == ByteBuffer.wrap(frame).order(ByteOrder.LITTLE_ENDIAN).getShort(4).toInt()) {
                    when (type) {
                        1 -> { assertArrayEquals(byteArrayOf(0), message); reply(2, challenge) }
                        3 -> {
                            cert = message.copyOf(177)
                            Ed25519Verify(root.publicKey).verify(cert.copyOfRange(113, 177), "LR2/CERT".toByteArray() + cert.copyOf(113))
                            verify = Ed25519Verify(cert.copyOfRange(65, 97))
                            verify.verify(message.copyOfRange(177, 241), "LR2/PROOF".toByteArray() + challenge + sha256(cert))
                            if (reject != 0) reply(7, byteArrayOf(reject.toByte(), 3)) else reply(4, ready)
                        }
                        5 -> {
                            verify.verify(message, "LR2/SEC".toByteArray() + challenge + ready + sha256(cert))
                            reply(6, byteArrayOf(0, if (erase) 3 else intArrayOf(1, 0, 2)[state].toByte()))
                        }
                        else -> error("unexpected command")
                    }
                    message = byteArrayOf()
                }
            }, { incoming.removeFirst() })
            check(access.active())
            audio++
            return outcome
        }
    }

    @Test fun twoPhonesOfflineNoHttpAndDeniedBeforePairingOrAudio() {
        val phones = listOf(Phone(temp.newFolder("A1")), Phone(temp.newFolder("A2")))
        phones.forEach { it.warm() }
        assertEquals(2, issued.distinct().size)
        assertEquals(4, requests)
        online = false
        requests = 0
        for ((i, phone) in phones.withIndex()) {
            val link = phone.link()
            val peer = Peripheral(i)
            assertEquals(1 - i, peer.connect(link))
            assertEquals(1, peer.pairs)
            assertEquals(1, peer.audio)
            current = false
            assertFalse(link.active())
            current = true
            link.close()
            assertFalse(link.active())
            for (status in listOf(8, 5)) {
                val denied = Peripheral(1, reject = status)
                val other = phone.link()
                assertThrows(Exception::class.java) { denied.connect(other) }
                assertFalse(other.active())
                assertEquals(0, denied.pairs)
                assertEquals(0, denied.audio)
            }
        }
        assertEquals(0, requests)
    }

    @Test fun rebindPreservesMirrorAndOnlyConfirmedTransferRotatesIt() {
        val phone = Phone(temp.newFolder())
        val first = phone.link()
        Peripheral(1).connect(first)
        first.close()
        online = false
        val same = phone.link()
        assertEquals(2, Peripheral(2).connect(same))
        assertEquals(first.generation, same.generation)
        same.close()
        val background = Peripheral(2, erase = true)
        assertThrows(Exception::class.java) { background.connect(phone.link()) }
        assertEquals(0, background.pairs)
        val transfer = phone.link(explicit = true)
        assertEquals(3, Peripheral(2, erase = true).connect(transfer))
        assertNotEquals(first.generation, transfer.generation)
        val reconnect = phone.link()
        Peripheral(1).connect(reconnect)
        assertEquals(transfer.generation, reconnect.generation)
    }

    @Test fun cacheSeparatedByTenantAndServerNoDowngradeOrHttpForUploadOnly() {
        val dir = temp.newFolder()
        val phone = Phone(dir)
        phone.warm()
        Phone(dir, "B").warm()
        Phone(dir, base = "https://another.invalid/base").warm()
        assertEquals(3, issued.distinct().size)
        requests = 0
        phone.link()
        val missing = Ownership(phone.prefs, phone.store, name, "device", 0, false, { 0L }, { true }, client, dir)
        missing.prepareLink()
        assertThrows(Exception::class.java) { missing.discover(false, false) }
        phone.fields["managedAuth"] = true
        phone.fields["token"] = "upload"
        val peer = Peripheral(1)
        assertThrows(TenantCertStore.Unavailable::class.java) { peer.connect(phone.link()) }
        assertEquals(0, peer.pairs + peer.audio)
        assertThrows(Exception::class.java) { Phone(dir, base = "http://example.invalid/base").warm() }
        assertEquals(0, requests)
    }

    @Test fun managedOfflineRestoreUsesOnlyItsBoundAccount() {
        val phone = Phone(temp.newFolder())
        phone.fields.putAll(mapOf("token" to "upload", "accountId" to "signed-in", "managedAuth" to true))
        TenantCertStore(phone.dir, phone.store, client, phone.prefs.uploadTarget()!!, "signed-in", "A") { true }.obtain()
        online = false
        requests = 0
        assertEquals(0, Peripheral(1).connect(phone.link()))
        phone.fields["accountId"] = "another"
        val denied = Peripheral(1)
        assertThrows(Exception::class.java) { denied.connect(phone.link()) }
        assertEquals(0, denied.pairs + denied.audio)
        assertEquals(0, requests)
    }

    @Test fun noCertificateOfflineAndAccountChangeDuringIssuanceCannotPair() {
        val phone = Phone(temp.newFolder())
        val peer = Peripheral(1)
        online = false
        assertThrows(TenantCertStore.Unavailable::class.java) { peer.connect(phone.link()) }
        assertEquals(1, requests)
        online = true
        corrupt = { current = false }
        assertThrows(TenantCertStore.Unavailable::class.java) { peer.connect(phone.link()) }
        assertEquals(0, peer.pairs + peer.audio)
        current = true
        online = false
        assertThrows(Exception::class.java) { phone.warm() }
    }

    @Test fun invalidCachedCertificateIsRenewedOnlineAndUnavailableOffline() {
        val phone = Phone(temp.newFolder())
        phone.warm()
        val file = phone.dir.listFiles()!!.single { it.name.startsWith("lr-") }
        val seed = file.readBytes().copyOf(32)
        val old = JSONObject().put("cert", issue("A", Ed25519Sign.KeyPair.newKeyPairFromSeed(seed).publicKey.encoded()).getString("cert"))
        file.writeBytes(seed + notValidNow(old).getString("cert").binary(177))
        online = false
        val offline = Peripheral(1)
        val refused = assertThrows(TenantCertStore.Unavailable::class.java) { offline.connect(phone.link()) }
        assertEquals("accountUnverified", Ownership.deniedCode(refused))
        assertEquals(0, offline.pairs + offline.audio)
        online = true
        assertEquals(0, Peripheral(1).connect(phone.link()))
        online = false
        assertEquals(0, Peripheral(1).connect(phone.link()))  // the renewed one is cached
    }

    /** The same certificate issued an hour ahead: one that lasts 100 years cannot have run out yet, and both are refused alike. */
    private fun notValidNow(reply: JSONObject): JSONObject {
        val cert = reply.getString("cert").binary(177)
        val issued = System.currentTimeMillis() / 1000 + 3600
        ByteBuffer.wrap(cert).order(ByteOrder.LITTLE_ENDIAN).putLong(97, issued).putLong(105, issued + TenantCertAuth.LIFETIME)
        val body = cert.copyOf(113)
        return reply.put("cert", (body + Ed25519Sign(root.privateKey).sign("LR2/CERT".toByteArray() + body)).encoded())
    }

    @Test fun rejectedResponsesNeverCachedAndRetryUsesPersistentPhoneKey() {
        val phone = Phone(temp.newFolder())
        for (key in listOf("ok", "tenant_id", "tenant_id_hash", "tenant_root_pub", "phone_pub", "protocol_version",
            "cert_version", "issued_at", "expires_at", "cert")) {
            corrupt = { it.put(key, "invalid") }
            assertThrows(Exception::class.java) { phone.warm() }
        }
        corrupt = { it.put("cert", it.getString("cert").binary(177).also { bytes -> bytes[176]++ }.encoded()) }
        assertThrows(Exception::class.java) { phone.warm() }
        corrupt = {}
        phone.warm()
        assertEquals(12, issued.size)
        assertEquals(1, issued.distinct().size)
    }

    @Test fun rejectsClientConfigWithoutV2Protocol() {
        configVersions = "[1]"
        assertThrows(Exception::class.java) { Phone(temp.newFolder()).warm() }
        configVersions = "[]"
        assertThrows(Exception::class.java) { Phone(temp.newFolder()).warm() }
        configVersions = "[2]"
        Phone(temp.newFolder()).warm()
    }
}
