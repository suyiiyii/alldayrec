package com.suyiiyii.live_record

import android.content.Context
import android.content.SharedPreferences
import android.os.SystemClock
import okhttp3.OkHttpClient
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

/** Created per physical link. Two clean paths: v2 offline tenant certificates for LR boards
 *  advertising LR_AUTHS / AUTH+AUTH_SECURE, and plain offline direct links for legacy LR
 *  firmware and D3200 beans. */
internal class Ownership(
    private val prefs: SharedPreferences,
    private val store: SharedPreferences,
    val name: String,
    address: String,
    private val flags: Int,
    val explicit: Boolean,
    private val now: () -> Long,
    private val sameAccount: () -> Boolean,
    private val client: OkHttpClient = http,
    private val certDir: java.io.File? = null,
) {
    var address = address
        private set

    constructor(ctx: Context, prefs: SharedPreferences, name: String, address: String, flags: Int, explicit: Boolean = false) :
        this(
            prefs,
            ctx.getSharedPreferences("recorder-ownership", Context.MODE_PRIVATE),
            name,
            address,
            flags,
            explicit,
            SystemClock::elapsedRealtime,
            accountGuard(ctx, prefs),
            certDir = ctx.noBackupFilesDir,
        )

    companion object {
        private fun accountGuard(ctx: Context, p: SharedPreferences): () -> Boolean {
            val epoch = RecordingAccount.epoch(ctx)
            return { RecordingAccount.epoch(ctx) == epoch && RecordingAccount.prefs(ctx) === p }
        }

        // A one-shot handoff from an authorized LR link to OTA DFU. Main thread consumes it.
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

        // Only a bound recorder can switch recording to BLE.
        @Volatile private var selection: Selection? = null
        private class Selection(
            val prefs: SharedPreferences,
            val name: String,
            val address: String,
            val epoch: Long,
            val until: Long,
        )

        fun maySwitch(ctx: Context): Boolean {
            val p = RecordingAccount.prefs(ctx)
            if (p.contains("bleName")) return true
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
            val cache = TenantCertStore(
                ctx.noBackupFilesDir,
                ctx.getSharedPreferences("recorder-ownership", Context.MODE_PRIVATE),
                http,
                account,
                p.getString("accountId", null),
                bearer,
            ) {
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

        // Use a short-lived, isolated link for binding a candidate. It never starts the recorder or changes source.
        @android.annotation.SuppressLint("MissingPermission")
        fun perform(
            ctx: Context,
            name: String,
            address: String,
            scan: Nearby? = null,
            select: Boolean = false,
            confirmErase: (Long) -> Boolean = { false },
        ) {
            val p = RecordingAccount.prefs(ctx)
            val dir = java.io.File(RecordingAccount.root(ctx), "chunks")
            val bean = Bean.isBean(name)
            val seen = if (scan != null) scan.unique(name, address) else Ownership.scan(ctx, name, address)
            check(RecordingAccount.prefs(ctx) === p)
            val a = Ownership(ctx, p, name, seen.address, seen.flags, select)
            try {
                if (bean) a.openOffline() else a.prepareLink(confirmErase = confirmErase)
                val device = ctx.getSystemService(android.bluetooth.BluetoothManager::class.java).adapter.getRemoteDevice(a.address)
                if (bean) {
                    BeanLink(ctx, p, dir, { 5 }, {}, {}, { _, _ -> }, name).trial(device, a)
                } else {
                    if (!select) check(device.bondState == android.bluetooth.BluetoothDevice.BOND_BONDED)
                    BleLink(ctx, p, dir, dir, { 5 }, {}, {}, { _, _ -> }).trial(device, a)
                }
                if (select || bean && a.active()) {
                    if (p.getString("bleName", null) != name) {
                        p.edit().remove("bleBoot").remove("bleBootAddress")
                            .remove("bleOtaTransport").remove("bleOtaTransportAddress")
                            .remove("bleModel").remove("bleFw").apply()
                    }
                    a.select()
                }
                if (a.active()) {
                    selection = Selection(p, name, a.address, RecordingAccount.epoch(ctx), SystemClock.elapsedRealtime() + 30000)
                }
            } finally { a.close() }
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
    private val bean = Bean.isBean(name)
    private var pin = ""
    @Volatile private var deadline = 0L
    @Volatile private var ended = false
    @Volatile var committed = false
        private set
    private var discoveryOnly = false
    private var confirmErase: (Long) -> Boolean = { false }
    @Volatile var v2 = false
        private set

    val managed get() = v2
    // Only an explicit bind can confirm an erase. Keep discovery and the trial on the same budget.
    val trialTimeoutMs get() = if (explicit) 240_000L else 100_000L
    val generation get() = pin
    fun left() = deadline - now()

    private fun current() = login === session && !ended && sameAccount() &&
        prefs.getString("server", null) == account.server && prefs.getString("token", null) == account.token

    fun valid() = current() && left() > 0

    fun active() = committed && valid() && prefs.getString("bleName", null) == name &&
        (bean || prefs.getString("bleAddress", null) == address)

    /** Pure offline direct path for third-party D3200 beans (no server lease). */
    fun openOffline() {
        check(current() && bean && deadline == 0L)
        v2 = false
        discoveryOnly = false
        deadline = now() + trialTimeoutMs
    }

    /** Discovery grants no business access until GATT characteristics distinguish v2 from legacy LR. */
    fun prepareLink(confirmErase: (Long) -> Boolean = { false }) {
        check(current() && !bean && Ble.fullName(name) && deadline == 0L)
        if (flags >= 0 && flags and Ble.AUTHS != 0) store.edit().putBoolean("v2:$name", true).apply()
        discoveryOnly = true
        if (explicit) this.confirmErase = confirmErase
        deadline = now() + trialTimeoutMs
    }

    fun discover(auth: Boolean, secure: Boolean) {
        check(valid() && !bean && discoveryOnly)
        if (auth || secure) store.edit().putBoolean("v2:$name", true).apply()
        check(auth == secure)
        if (auth) {
            check(store.edit().putBoolean("v2:$name", true).commit())
            v2 = true
        } else {
            // Fail closed: a recorder previously seen with LR_AUTHS or AUTH can never downgrade.
            check(!store.contains("v2:$name") && !store.contains("managed:$name"))
            v2 = false
        }
        discoveryOnly = false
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

    /** Complete a plain offline direct link (old firmware LR or D3200 bean). */
    fun commit() {
        check(valid() && !v2 && !discoveryOnly)
        deadline = Long.MAX_VALUE
        committed = true
    }

    fun select() {
        check(valid() && committed)
        prefs.edit().putString("bleName", name).putString("bleAddress", address)
            .remove("bleKicked").apply()
    }

    fun prepareDfu(): Boolean = synchronized(Companion) {
        if (bean || !active() || dfu != null) return false
        dfu = this
        waiting = true
        val handler = android.os.Handler(android.os.Looper.getMainLooper())
        handler.postDelayed({ if (dfu === this && waiting) finishDfu() }, 15000)
        handler.postDelayed({ if (dfu === this) finishDfu() }, 300000L)
        true
    }

    fun close() {
        if (dfu === this) return
        ended = true
        committed = false
    }
}
