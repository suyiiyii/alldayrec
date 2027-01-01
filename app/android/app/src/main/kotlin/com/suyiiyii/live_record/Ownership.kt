package com.suyiiyii.live_record

import android.content.Context
import android.content.SharedPreferences
import android.os.SystemClock
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.MediaType.Companion.toMediaType
import org.json.JSONObject
import java.security.SecureRandom
import java.util.Base64
import java.util.concurrent.TimeUnit

internal fun ByteArray.encoded() = Base64.getUrlEncoder().withoutPadding().encodeToString(this)
internal fun String.binary(size: Int) = Base64.getUrlDecoder().decode(this).also {
    check(it.size == size && it.encoded() == this)
}
internal fun JSONObject.number(key: String): Long {
    val n = get(key)
    check(n is Int || n is Long)
    return (n as Number).toLong()
}
internal fun JSONObject.id(key: String) = (get(key) as String).also { check(it.matches(Regex("[A-Za-z0-9_-]{1,64}"))) }
private fun randomId() = ByteArray(16).also { SecureRandom().nextBytes(it) }.encoded()

/** Addresses locate a radio. Only a unique confirmed name can resolve a rotating locator. */
internal data class RecorderScan(val address: String, val flags: Int) {
    companion object {
        fun unique(rows: List<Map<String, *>>, name: String, address: String, rotation: Boolean): RecorderScan {
            val row = rows.single { it["name"] == name }
            val found = row["address"] as String
            val bean = Bean.isBean(name)
            check(found.isNotBlank() && row["fullNameConfirmed"] == true && row["busy"] == false)
            if (!bean) {
                check(found == address || rotation && name.startsWith("LR-R2C-"))
                check(name.endsWith("-" + found.takeLast(5).replace(":", "").uppercase()))
            }
            return RecorderScan(found, row[if (bean) "flags" else "state"] as Int)
        }
    }
}

/** Created per physical link. All HTTP is performed on its worker, never on a Bluetooth callback. */
internal class Ownership(private val prefs: SharedPreferences, private val store: SharedPreferences,
                         val name: String, address: String, private val flags: Int, val explicit: Boolean,
                         private val now: () -> Long, private val sameAccount: () -> Boolean,
                         private val client: OkHttpClient = http, private val certDir: java.io.File? = null) {
    var address = address
        private set
    constructor(ctx: Context, prefs: SharedPreferences, name: String, address: String, flags: Int, explicit: Boolean = false) :
        this(prefs, ctx.getSharedPreferences("recorder-ownership", Context.MODE_PRIVATE), name, address, flags,
            explicit, SystemClock::elapsedRealtime, accountGuard(ctx, prefs), certDir = ctx.noBackupFilesDir)

    companion object {
        private fun accountGuard(ctx: Context, p: SharedPreferences): () -> Boolean {
            val epoch = RecordingAccount.epoch(ctx)
            return { RecordingAccount.epoch(ctx) == epoch && RecordingAccount.prefs(ctx) === p }
        }
        // A one-shot handoff from an authorized LR link to the bootloader. Main thread consumes it.
        @Volatile private var dfu: Ownership? = null
        private var waiting = false
        @Synchronized fun takeDfu(): Boolean {
            if (!waiting || dfu?.active() != true) return false
            waiting = false
            return true
        }
        @Synchronized fun finishDfu() {
            val old = dfu
            dfu = null
            waiting = false
            old?.close()
        }
        // Only a successful candidate can switch an existing microphone session to BLE.
        @Volatile private var selection: Selection? = null
        private class Selection(val prefs: SharedPreferences, val name: String, val address: String,
                                val epoch: Long, val until: Long)
        fun maySwitch(ctx: Context): Boolean {
            val p = RecordingAccount.prefs(ctx)
            if (p.getString("source", null) == "ble") return p.contains("bleName")
            val s = selection ?: return false
            return s.prefs === p && s.epoch == RecordingAccount.epoch(ctx) && s.until > SystemClock.elapsedRealtime() &&
                s.name == p.getString("bleName", null) && s.address == p.getString("bleAddress", null)
        }
        fun clearSelection() { selection = null }
        @Volatile private var login: Login? = null
        private class Login(val prefs: SharedPreferences, val bearer: String)
        fun login(ctx: Context, value: String?) {
            val p = RecordingAccount.prefs(ctx)
            migrate(p)
            if (login?.prefs !== p || login?.bearer != value) login = value?.takeIf { it.isNotBlank() }?.let { Login(p, it) }
            val account = p.uploadTarget() ?: return
            val session = login
            val bearer = if (p.getBoolean("managedAuth", false)) session?.bearer ?: return else account.token
            val guard = accountGuard(ctx, p)
            val cache = TenantCertStore(ctx.noBackupFilesDir, ctx.getSharedPreferences("recorder-ownership", Context.MODE_PRIVATE),
                http, account, p.getString("accountId", null), bearer) {
                login === session && guard() && p.getString("server", null) == account.server &&
                    p.getString("token", null) == account.token
            }
            // Old servers and offline starts must not block login. A v2 link retries on a cache miss.
            Thread { runCatching { cache.obtain() } }.start()
        }
        private val http = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
            .retryOnConnectionFailure(false).callTimeout(10, TimeUnit.SECONDS).build()

        fun scan(ctx: Context, name: String, address: String, clear: Boolean = false): RecorderScan {
            val nearby = Nearby(ctx)
            nearby.start()
            try {
                Thread.sleep(if (clear) 5000 else 2500)
                return nearby.unique(name, address, clear)
            } finally { nearby.stop() }
        }

        // Use a short-lived, isolated link for a candidate. It never starts the recorder or changes source.
        @android.annotation.SuppressLint("MissingPermission")
        fun perform(ctx: Context, name: String, address: String, find: Int? = null, scan: Nearby? = null,
                    media: String? = null, select: Boolean = false, confirmErase: (Long) -> Boolean = { false }) {
            val p = RecordingAccount.prefs(ctx)
            val dir = java.io.File(RecordingAccount.root(ctx), "chunks")
            val bean = Bean.isBean(name)
            repeat(2) {
                val seen = if (media != null) RecorderScan(address, -1)
                    else if (it == 0 && scan != null) scan.unique(name, address) else Ownership.scan(ctx, name, address)
                check(RecordingAccount.prefs(ctx) === p)
                val a = Ownership(ctx, p, name, seen.address, seen.flags, select)
                try {
                    val repair = !bean && select && p.getString("bleName", null) == name && p.contains("owner:$name") &&
                        (p.getString("bleAddress", null) != address || p.getBoolean("bleKicked", false))
                    if (!bean && media == null) a.prepareLink(repair, confirmErase = confirmErase)
                    else a.open(repair, media)
                    if (media != null) a.locateRelease { Ownership.scan(ctx, name, address, clear = true) }
                    if (!a.managed && a.action in listOf("claim", "release")) a.commit()
                    else {
                        val device = ctx.getSystemService(android.bluetooth.BluetoothManager::class.java).adapter.getRemoteDevice(a.address)
                        if (bean) {
                            check(find == null)
                            BeanLink(ctx, p, dir, { 5 }, {}, {}, { _, _ -> }, name).trial(device, a)
                        } else {
                            if (!select && media == null) check(device.bondState == android.bluetooth.BluetoothDevice.BOND_BONDED)
                            BleLink(ctx, p, dir, dir, { 5 }, {}, {}, { _, _ -> }).trial(device, a, find)
                        }
                    }
                    if (a.action != "claim") {
                        if (select || bean && media == null && a.active()) {
                            if (p.getString("bleName", null) != name) {
                                p.edit().remove("bleBoot").remove("bleBootAddress")
                                    .remove("bleOtaTransport").remove("bleOtaTransportAddress")
                                    .remove("bleModel").remove("bleFw").apply()
                            }
                            a.select()
                        }
                        if (find == null && media == null && a.active())
                            selection = Selection(p, name, a.address, RecordingAccount.epoch(ctx), SystemClock.elapsedRealtime() + 30000)
                        return
                    }
                } finally { a.close(wait = true) }
            }
            error("permission_denied")
        }

        fun migrate(p: SharedPreferences) {
            val pending = p.getBoolean("bindPending", false) || p.getBoolean("bindForce", false)
            p.edit().apply {
                remove("bindPending").remove("bindForce")
                if (pending) {
                    remove("bleName").remove("bleAddress").remove("bleBoot").remove("bleBootAddress")
                        .remove("bleOtaTransport").remove("bleOtaTransportAddress")
                        .remove("bleModel").remove("bleFw")
                    if (p.getString("source", null) == "ble") remove("source").putBoolean("active", false)
                }
            }.apply()
        }
    }
    private val account = checkNotNull(prefs.uploadTarget())
    private val session = login
    private val bearer = if (prefs.getBoolean("managedAuth", false))
        session?.takeIf { it.prefs === prefs }?.bearer else account.token
    private val base = account.server.trimEnd('/')
    private val bean = Bean.isBean(name)
    private val common = JSONObject().put("ownership_version", 1).put("session_id", randomId())
    private val target = JSONObject().put("family", if (bean) "bean" else "lr").put("device_name", name)
    private var issuer = byteArrayOf()
    private var permissions = emptySet<String>()
    private var owner = false
    private var legacy = false
    private var refKey = ""
    private var pin = ""
    private var use: Permit? = null
    // The worker serializes HTTP transitions with teardown. A callback only marks the link ended.
    private lateinit var pending: Permit
    private var cancellable: Permit? = null
    private class Permit(val op: String, val request: String, val lease: String, val until: Long, val expires: Long)
    @Volatile private var deadline = 0L
    @Volatile private var ended = false
    @Volatile var committed = false
        private set
    private var discoveryOnly = false
    private var repairLink = false
    private var existingBond = false
    private var confirmErase: (Long) -> Boolean = { false }
    @Volatile var v2 = false
        private set
    val managed get() = v2 || issuer.isNotEmpty()
    // Only an explicit bind can confirm an erase. Keep discovery and the trial on the same budget.
    val trialTimeoutMs get() = if (explicit) 240_000L else 100_000L
    val action get() = if (legacy || v2 || discoveryOnly) "connect" else pending.op
    val due get() = !v2 && !legacy && left() <= 120000
    val generation get() = if (legacy) "" else pin
    val floor get() = if (legacy || v2) 0L else prefs.getLong("floor:$pin", Long.MAX_VALUE)
    fun left() = deadline - now()
    private fun current() = login === session && !ended && sameAccount() &&
        prefs.getString("server", null) == account.server && prefs.getString("token", null) == account.token
    fun valid() = current() && left() > 0
    fun active() = committed && valid() && prefs.getString("bleName", null) == name && (bean || prefs.getString("bleAddress", null) == address)
    private fun call(path: String, body: JSONObject? = null): JSONObject {
        val cleanup = path == "close" || path == "commit" && body?.optString("outcome") in listOf("cancelled", "uncertain")
        if (!cleanup) check(current())
        val req = Request.Builder().url("$base/api/" + if (body == null) "client-config" else "recorder-ownership/$path")
            .header("Authorization", "Bearer ${checkNotNull(bearer)}").header("Cache-Control", "no-store")
        if (body != null) req.post(body.toString().toRequestBody("application/json".toMediaType()))
        return client.newCall(req.build()).execute().use {
            check(it.code == 200)
            val data = JSONObject(checkNotNull(it.body).string())
            // Retain the lease id even if disconnect raced the HTTP response.
            if (!cleanup && path in listOf("config", "query", "grant", "result")) check(current())
            data
        }
    }

    private fun post(path: String, request: String, op: String, decision: String, args: JSONObject = JSONObject()): JSONObject {
        for (k in common.keys()) args.put(k, common.get(k))
        args.put("request_id", request)
        val r = call(path, args)
        check(r.number("ownership_version") == 1L && r.get("request_id") == request &&
            r.get("action") == op && r.get("decision") == decision)
        check(if (decision == "uncertain") r.get("reason") == "verify_required" else r.get("reason") === JSONObject.NULL)
        return r
    }
    private fun reference(p: Permit) = JSONObject(target.toString()).put("lease_id", p.lease).put("action", p.op)
    private fun echoes(r: JSONObject, grant: Boolean = false) {
        for (k in target.keys()) check(r.get(k) == target.get(k) || k == "owner_epoch" && r.number(k) == target.number(k))
        check(r.number("min_protocol") == (if (managed) 1L else 0L))
        check(r.number("server_time") > 0 && r.number("expires_at") > 0)
        check(r.number("expires_at") - r.number("server_time") in (if (grant) 1L..300L else 300L..300L))
    }
    @Synchronized private fun reserve(op: String, media: String? = null) {
        val args = JSONObject(target.toString())
        val path = when (op) {
            "renew" -> { args.put("lease_id", checkNotNull(use).lease); op }
            "claim", "release" -> { args.put("confirmed", true).put("media", media); op }
            else -> {
                args.put("action", op)
                if (op == "board_clear") args.put("confirmed", true).put("previous_lease_id", checkNotNull(use).lease)
                "lease"
            }
        }
        val id = randomId()
        val start = now()
        val r = post(path, id, op, "permitted", args)
        echoes(r)
        val key = r.get("lease_id") as String
        key.binary(16)
        pending = Permit(op, id, key, start + 300000, r.number("expires_at"))
        cancellable = pending.takeUnless { op == "board_clear" }
        deadline = minOf(use?.until ?: Long.MAX_VALUE, pending.until)
        if (!valid()) { close(); error("permission_denied") }
    }

    // Discovery grants no business access. Do not contact the lease service until the
    // characteristics distinguish an old LR or a previously enrolled v1 board.
    fun prepareLink(repair: Boolean = false, oldBond: Boolean = false, confirmErase: (Long) -> Boolean = { false }) {
        check(current() && !bean && Ble.fullName(name) && deadline == 0L)
        if (flags >= 0 && flags and 32 != 0) store.edit().putBoolean("managed:$name", true).apply()
        discoveryOnly = true
        repairLink = repair
        existingBond = oldBond
        if (explicit) this.confirmErase = confirmErase
        deadline = now() + trialTimeoutMs
    }

    fun open(repair: Boolean = false, media: String? = null, oldBond: Boolean = false) {
        check(current() && (bean || Ble.fullName(name) && !store.contains("v2:$name")))
        val config = call("config")
        val adv = !bean && flags >= 0 && flags and 32 != 0
        if (adv) store.edit().putBoolean("managed:$name", true).apply()
        if (!config.has("recorder_ownership")) {
            check(!explicit && !repair && media == null && oldBond && !store.contains("v1:$base") &&
                !store.contains("managed:$name") && prefs.getString("bleName", null) == name &&
                (bean || prefs.getString("bleAddress", null) == address) && !prefs.getBoolean("bleKicked", false))
            legacy = true
            deadline = Long.MAX_VALUE
            return
        }
        store.edit().putBoolean("v1:$base", true).apply()
        val cap = config.getJSONObject("recorder_ownership")
        check(cap.number("ownership_version") == 1L)
        for (k in listOf("instance_id", "tenant_uid", "subject_id")) common.put(k, cap.id(k))
        if (cap.get("credential_id") !== JSONObject.NULL) cap.id("credential_id")
        val instance = cap.id("instance_id")
        check(store.getString("instance:$base", instance) == instance)
        synchronized(Ownership::class.java) {
            val install = store.getString("install", null) ?: randomId()
            store.edit().putString("install", install).putString("instance:$base", instance).apply()
            common.put("install_id", install)
        }
        val rights = cap.getJSONArray("permissions")
        permissions = (0 until rights.length()).map { rights.get(it) as String }.toSet()
        check(permissions.all { it == "use" || it == "manage" })
        val versions = cap.protocols()
        refKey = "$instance:$name"
        val known = store.getString("ref:$refKey", null)
        if (repair) check(known != null)
        target.put("device_ref", known ?: JSONObject.NULL).put("hardware_id", store.getString("hw:$refKey", null) ?: JSONObject.NULL)
        val view = post("query", randomId(), "query", "ok", JSONObject(target.toString()))
        val record = view.getJSONObject("record")
        val state = view.get("state")
        owner = state == "owned_by_me"
        if (owner) for (k in listOf("instance_id", "tenant_uid", "subject_id"))
            check(record.getJSONObject("owner_subject").get(k) == common.get(k))
        check(record.get("family") == target.get("family") && record.get("device_name") == name)
        val ref = record.id("device_ref")
        check(known == null || known == ref)
        val e = record.number("owner_epoch")
        check(e in 0..0xffffffffL && record.get("shared_scope") in listOf("tenant", "private"))
        target.put("device_ref", ref).put("owner_epoch", e)
        pin = "$instance.$ref.$e"
        if (record.number("min_protocol") == 1L) {
            store.edit().putBoolean("managed:$name", true).apply()
            check(!bean && (flags < 0 || adv) && record.get("identity_level") == "verified" &&
                1 in versions && base.startsWith("https://"))
            val hw = record.id("hardware_id")
            hw.binary(32)
            val key = cap.id("issuer_key")
            issuer = key.binary(32)
            check(store.getString("issuer:$instance", key) == key && store.getString("hw:$refKey", hw) == hw)
            target.put("hardware_id", hw)
            store.edit().putString("issuer:$instance", key).putString("hw:$refKey", hw).apply()
        } else check(!store.contains("managed:$name") && record.number("min_protocol") == 0L &&
            record.get("identity_level") == "legacy" && record.get("hardware_id") === JSONObject.NULL)
        store.edit().putString("ref:$refKey", ref).apply()
        if (media != null) {
            check(owner && "manage" in permissions && media in listOf("cleared", "replaced"))
            reserve("release", media)
        } else if (state == "unowned") {
            check(explicit && !repair && "manage" in permissions && "use" in permissions && record.get("owner_subject") === JSONObject.NULL)
            reserve("claim")
        } else {
            check("use" in permissions && (owner || state == "shared_with_me" && record.get("shared_scope") == "tenant"))
            if (!owner) check(!record.has("owner_subject"))
            if (repair) check(prefs.getString("owner:$name", null) == pin)
            reserve(if (repair) "repair" else "connect")
        }
    }

    fun locateRelease(scan: () -> RecorderScan) {
        check(action == "release" && valid())
        if (!managed) return
        val seen = scan()
        check(seen.flags >= 0 && seen.flags and 32 != 0 && valid())
        address = seen.address // The challenge must still prove the pinned hardware key.
    }

    fun discover(auth: Boolean, secure: Boolean) {
        check(valid())
        if (auth || secure) store.edit().putBoolean("managed:$name", true).apply()
        check(auth == secure)
        if (discoveryOnly) {
            val instance = store.getString("instance:$base", null)
            val enrolled = instance != null && store.contains("hw:$instance:$name")
            if (auth && !enrolled) {
                check(instance == null || !store.contains("ref:$instance:$name"))
                check(store.edit().putBoolean("v2:$name", true).commit())
                v2 = true
            } else {
                check(auth || !store.contains("managed:$name"))
                open(repairLink, oldBond = existingBond)
            }
            discoveryOnly = false
        }
        check(valid() && auth == managed)
    }

    fun proveV2(send: (Int, ByteArray, Long) -> Unit, receive: (Long) -> ByteArray): Int {
        check(valid() && v2 && !committed)
        val cache = TenantCertStore(checkNotNull(certDir), store, client, account, prefs.getString("accountId", null), bearer, ::valid)
        val auth = try { cache.obtain() } catch (_: Exception) {
            throw TenantCertStore.Unavailable()
        }
        val outcome = auth.exchange({ check(valid()); now() }, send, receive, confirmErase)
        check(valid())
        // The mirror belongs to the anchor, not the phone certificate. Never erase pending uploads.
        val key = "mirror:$name:${auth.anchor}"
        val previous = prefs.getString(key, null)
        pin = if (previous != null && outcome != 1 && outcome != 3) previous else "v2-" + randomId()
        check(prefs.edit().putString(key, pin).commit())
        check(valid())
        deadline = Long.MAX_VALUE
        committed = true
        return outcome
    }

    fun next(clear: Boolean) {
        check(active() && !v2 && !legacy && (!clear || !bean && owner && "manage" in permissions))
        committed = false
        reserve(if (clear) "board_clear" else "renew")
    }
    fun prove(send: (Int, ByteArray, Long) -> Unit, receive: (Long) -> ByteArray): ByteArray {
        val p = pending
        return RecorderAuth.exchange(p.op, p.request.binary(16), target.id("hardware_id").binary(32),
            target.number("owner_epoch"), issuer, { if (valid()) left() else 0 }, send, receive, { hello, challenge ->
                val args = reference(p).put("hello", hello.encoded()).put("challenge", challenge.encoded())
                synchronized(this) {
                    check(valid())
                    // A lost response does not prove the issuer never signed.
                    if (p.op == "claim" || p.op == "release") cancellable = null
                }
                val r = post("grant", p.request, p.op, "permitted", args)
                echoes(r, true)
                check(r.get("lease_id") == p.lease && r.number("expires_at") == p.expires)
                val ticket = (r.get("grant") as String).binary(151)
                check((ticket[85].toInt() and 255) + 256L * (ticket[86].toInt() and 255) == p.expires - r.number("server_time") - 1)
                ticket to r.id("board_key").binary(32)
            })
    }
    @Synchronized fun commit(result: ByteArray? = null) {
        check(valid() && !v2 && !discoveryOnly)
        if (legacy) { committed = true; return }
        val p = pending
        check(managed == (result != null))
        val args = reference(p).put("outcome", "ok").put("result", result?.encoded())
        fun submit() = post("commit", p.request, p.op, "committed", args)
        val view = try { submit() } catch (_: java.io.IOException) {
            val status = call("result", JSONObject(common.toString()).put("request_id", p.request))
            check(status.get("action") == p.op && status.get("request_id") == p.request && valid())
            if (status.get("decision") == "permitted") submit() else status
        }
        check(view.get("decision") == "committed" && view.number("ownership_version") == 1L)
        cancellable = null
        use = p.takeIf { it.op in listOf("connect", "renew", "repair") }
        check(valid())
        val r = view.getJSONObject("record")
        val changed = p.op == "claim" || p.op == "release"
        check(view.get("reason") === JSONObject.NULL && r.get("family") == target.get("family") && r.get("device_name") == name &&
            r.number("min_protocol") == (if (managed) 1L else 0L) &&
            r.get("device_ref") == target.get("device_ref") && r.get("hardware_id") == target.get("hardware_id") &&
            r.number("owner_epoch") == target.number("owner_epoch") + (if (changed) 1 else 0))
        check(view.get("state") == when { p.op == "release" -> "unowned"; owner || p.op == "claim" -> "owned_by_me"; else -> "shared_with_me" })
        if (use == null) return
        deadline = p.until
        if (!prefs.contains("floor:$pin")) prefs.edit().putLong("floor:$pin", System.currentTimeMillis()).apply()
        committed = true
    }
    fun select() {
        check(valid() && committed)
        prefs.edit().putString("bleName", name).putString("bleAddress", address).putString("owner:$name", pin)
            .remove("bleKicked").apply()
    }
    fun uncertain(): Boolean = runCatching {
        val p = pending
        post("commit", p.request, p.op, "uncertain", reference(p).put("outcome", "uncertain"))
    }.isSuccess
    fun prepareDfu(): Boolean = synchronized(Companion) {
        if (bean || legacy || !active() || left() <= 120000 || dfu != null) return false
        dfu = this
        waiting = true
        val handler = android.os.Handler(android.os.Looper.getMainLooper())
        handler.postDelayed({ if (dfu === this && waiting) finishDfu() }, 15000)
        handler.postDelayed({ if (dfu === this) finishDfu() }, if (v2) 300000L else left())
        true
    }
    fun close(wait: Boolean = false) {
        if (dfu === this) return
        ended = true
        committed = false
        if (wait) releaseLeases() else Thread { releaseLeases() }.start()
    }

    @Synchronized private fun releaseLeases() {
        val reservation = cancellable
        val active = use
        cancellable = null
        use = null
        committed = false
        // A failed renewal has two leases. Cancel its reservation before closing the previous one.
        reservation?.let { p ->
            runCatching { post("commit", p.request, p.op, "cancelled", reference(p).put("outcome", "cancelled")) }
        }
        active?.let { p -> runCatching { post("close", p.request, p.op, "ok", reference(p)) } }
    }
}
