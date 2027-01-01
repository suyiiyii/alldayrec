package com.suyiiyii.live_record

import android.content.SharedPreferences
import com.google.crypto.tink.subtle.Ed25519Sign
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.MediaType.Companion.toMediaType
import org.json.JSONObject
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.nio.file.StandardCopyOption

internal fun JSONObject.protocols(): Set<Int> {
    val versions = getJSONArray("protocol_versions")
    return (0 until versions.length()).map { versions.get(it) as Int }.toSet().also {
        check(it.size == versions.length() && it.all { v -> v == 1 || v == 2 })
    }
}

/** The index contains no key material. Seeds and certificates live only in noBackupFilesDir.
 * A managed offline restore may have only the account's upload credential. It can look up a
 * previously verified binding but must never send that credential to the issuer. */
internal class TenantCertStore(
    private val dir: File, private val store: SharedPreferences, private val client: OkHttpClient,
    account: UploadTarget, accountId: String?, private val bearer: String?,
    private val current: () -> Boolean,
) {
    class Unavailable : Exception()

    private val base = account.server.trimEnd('/')
    private fun digest(value: String) = RecorderAuth.hash(value.toByteArray()).encoded()
    private val binding = "tenant:" + digest("$base\u0000${accountId.orEmpty()}\u0000${account.token}")
    private val loginKey = bearer?.let { "$binding:${digest(it)}" } ?: binding
    private fun file(tenant: String) = File(dir, "lr-" + digest("$base\u0000$tenant"))

    private fun request(body: JSONObject? = null): JSONObject {
        check(current())
        val path = if (body == null) "/api/client-config" else ENDPOINT
        val request = Request.Builder().url(base + path)
            .header("Authorization", "Bearer ${checkNotNull(bearer)}").header("Cache-Control", "no-store")
        if (body != null) request.post(body.toString().toRequestBody("application/json".toMediaType()))
        return client.newCall(request.build()).execute().use {
            check(it.code == 200 && (body == null || it.cacheControl.noStore))
            JSONObject(checkNotNull(it.body).string()).also { check(current()) }
        }
    }

    private fun persist(file: File, bytes: ByteArray) {
        val temp = File(dir, file.name + ".new")
        temp.outputStream().use { it.write(bytes); it.fd.sync() }
        Files.move(temp.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
    }

    private fun cached(tenant: String): TenantCertAuth? {
        val file = file(tenant)
        if (!file.exists()) return null
        val bytes = file.readBytes()
        if (bytes.size != 32 + 177) return null
        val phone = Ed25519Sign.KeyPair.newKeyPairFromSeed(bytes.copyOf(32))
        return runCatching {
            TenantCertAuth.verify(tenant, phone, bytes.copyOfRange(32, bytes.size), System.currentTimeMillis() / 1000)
        }.getOrNull()
    }

    // Serialize first issuance with login warm-up. Never block a cached link on another tenant's HTTP.
    fun obtain(): TenantCertAuth {
        check(current() && base.startsWith("https://", ignoreCase = true))
        fun lookup() = store.getString(loginKey, null)?.let { cached(it) }
        lookup()?.let { return it }
        synchronized(issuance) {
            check(current())
            lookup()?.let { return it }
            val cap = request().getJSONObject("recorder_ownership")
            check(cap.number("ownership_version") == 1L && 2 in cap.protocols() && cap.get("certificate_endpoint") == ENDPOINT)
            val rights = cap.getJSONArray("permissions")
            check((0 until rights.length()).any { rights.get(it) == "use" })
            val instance = cap.id("instance_id")
            check(store.getString("instance:$base", instance) == instance)
            val tenant = cap.id("tenant_uid")
            val auth = cached(tenant) ?: issue(tenant)
            check(current())
            check(store.edit().putString("instance:$base", instance).putString(binding, tenant)
                .putString(loginKey, tenant).commit())
            return auth
        }
    }

    private fun issue(tenant: String): TenantCertAuth {
        val file = file(tenant)
        val phone = if (file.exists()) {
            val bytes = file.readBytes()
            check(bytes.size >= 32)
            Ed25519Sign.KeyPair.newKeyPairFromSeed(bytes.copyOf(32))
        } else Ed25519Sign.KeyPair.newKeyPair().also { persist(file, it.privateKey) }
        val pub = phone.publicKey.encoded()
        val response = request(JSONObject().put("phone_pub", pub))
        check(response.get("ok") == true && response.number("protocol_version") == 2L &&
            response.number("cert_version") == 1L && response.get("tenant_id") == tenant && response.get("phone_pub") == pub)
        val cert = (response.get("cert") as String).binary(177)
        val times = ByteBuffer.wrap(cert).order(ByteOrder.LITTLE_ENDIAN)
        check(response.number("issued_at") == times.getLong(97) && response.number("expires_at") == times.getLong(105) &&
            response.get("tenant_id_hash") == cert.copyOfRange(1, 33).encoded() &&
            response.get("tenant_root_pub") == cert.copyOfRange(33, 65).encoded())
        val auth = TenantCertAuth.verify(tenant, phone, cert, System.currentTimeMillis() / 1000)
        check(current())
        persist(file, phone.privateKey + cert)
        return auth
    }

    companion object {
        private const val ENDPOINT = "/api/recorder-ownership/certificate"
        private val issuance = Any()
    }
}
