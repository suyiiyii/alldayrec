package com.suyiiyii.live_record

import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import java.io.File
import java.security.MessageDigest

/** Stable within one server and one account. An old installation has no account id:
 * associate its directory only with the credential that was present before upgrading. */
internal object QueueIdentity {
    const val OFF = "signed-out"
    const val LEGACY = "legacy"

    private fun hash(server: String, principal: String): String {
        val raw = server.trimEnd('/') + "\u0000" + principal
        return MessageDigest.getInstance("SHA-256").digest(raw.toByteArray()).joinToString("") { "%02x".format(it) }
    }

    fun key(target: UploadTarget?, accountId: String?): String {
        if (target == null) return OFF
        return hash(target.server, if (accountId.isNullOrBlank()) "token:" + target.token else "user:" + accountId)
    }

    /** No incoming upload token on an offline managed restore. Never adopt a legacy queue by server alone. */
    fun matches(scope: String, original: String?, existing: UploadTarget?, server: String?, id: String?): Boolean {
        if (existing == null || server.isNullOrBlank() || id.isNullOrBlank()) return false
        val owner = if (scope == LEGACY) original else scope
        return server.trimEnd('/') == existing.server.trimEnd('/') && owner == hash(server, "user:" + id)
    }

    fun root(base: File, scope: String) = if (scope == LEGACY) base else File(base, "accounts/$scope")

    data class Binding(val scope: String, val original: String?)

    fun select(original: String?, old: UploadTarget?, target: UploadTarget?, id: String?, hasQueue: (String) -> Boolean = { false }): Binding {
        val next = key(target, id)
        val owner = when {
            original == null && old != null -> key(old, null)
            else -> original
        }
        // The first managed sign-in can upgrade an old token-only identity in place.
        // Once a managed queue exists, later presenting an old matching token must not hide that queue.
        val bound = if (next != OFF && owner == key(target, null) && !hasQueue(next)) next else owner
        return Binding(if (next == bound) LEGACY else next, bound)
    }
    const val EPOCH = "recordingEpoch"

    // Only after Dart verifies the new address. Persist a digest alias before
    // switching, so a kill or a subsequent start reopens the same offline queue.
    fun rememberMove(state: SharedPreferences, scope: String, current: UploadTarget?, from: String?, to: String?): Boolean {
        if (current == null || from != current.server || scope == OFF) return false
        val next = UploadTarget.from(to, current.token) ?: return false
        val owner = if (scope == LEGACY) state.getString("original", null) else scope
        val key = key(current, null)
        if (owner != state.getString("move:$key", key)) return false
        return state.edit().putString("move:${key(next, null)}", owner).commit()
    }

    fun bind(state: SharedPreferences, previous: String, prefs: (String) -> SharedPreferences,
             target: UploadTarget?, accountId: String?, hasDirectory: (String) -> Boolean = { false },
             allowGlancePoll: Boolean? = null, hasUploadToken: Boolean = false,
             detach: () -> Unit): String {
        val old = prefs(previous)
        val selection = QueueIdentity.select(state.getString("original", null),
            if (previous == QueueIdentity.LEGACY) old.uploadTarget() else null, target, accountId) { key ->
            hasDirectory(key) || prefs(key).all.isNotEmpty()
        }
        val alias = if (target != null && accountId.isNullOrBlank())
            state.getString("move:${key(target, null)}", null) else null
        val binding = if (alias == null) selection else
            Binding(if (alias == selection.original) LEGACY else alias, selection.original)
        val changed = previous != binding.scope
        if (changed) detach()
        // Persist the only proof of ownership of a flat queue before forgetting its original credential.
        if (changed || !state.contains("scope") || state.getString("original", null) != binding.original) {
            val edit = state.edit().putString("original", binding.original).putString("scope", binding.scope)
            if (changed) edit.putLong(EPOCH, state.getLong(EPOCH, 0) + 1L)
            check(edit.commit()) { "Could not persist recording account" }
        }
        if (changed) old.edit().remove("token").remove("server").putBoolean("active", false).apply()
        val selected = prefs(binding.scope)
        val cleanedAccountId = accountId?.trim()?.takeIf { it.isNotEmpty() }
        val priorHasManagedFlag = !changed && selected.contains("managedAuth")
        val priorManaged = priorHasManagedFlag && selected.getBoolean("managedAuth", true)
        // Explicit auth mode separation (P1-2): never guess self-hosted from an empty accountId.
        // Separate uploadToken, non-blank accountId, explicit pollTalk=false, or a prior managed binding
        // all keep glancePollTalk=false so upload-only credentials never send &glance=1 (HTTP 403).
        val managedAuth = target != null && (
            cleanedAccountId != null ||
            hasUploadToken ||
            allowGlancePoll == false ||
            (allowGlancePoll == null && priorManaged)
        )
        val pollTalk = when {
            target == null || managedAuth -> false
            allowGlancePoll != null -> allowGlancePoll
            else -> priorHasManagedFlag && selected.getBoolean("glancePollTalk", false)
        }
        selected.edit()
            .putString("server", target?.server)
            .putString("token", target?.token)
            .putString("accountId", cleanedAccountId)
            .putBoolean("managedAuth", managedAuth)
            .putBoolean("glancePollTalk", pollTalk)
            .remove("haltedAt")
            .apply()
        return binding.scope
    }
}

/** All callers use one selected namespace for the uploader, the microphone,
 * Bluetooth cursors, pending end events and diagnostic batches. Never move a file
 * between accounts. Retiring a target leaves its queue available for re-login. */
internal object RecordingAccount {
    private fun index(ctx: Context) = ctx.getSharedPreferences("recorder-accounts", Context.MODE_PRIVATE)

    fun scope(ctx: Context): String {
        val saved = index(ctx).getString("scope", null)
        if (saved != null) return saved
        return if (prefs(ctx, QueueIdentity.LEGACY).uploadTarget() != null) QueueIdentity.LEGACY else QueueIdentity.OFF
    }

    fun prefs(ctx: Context, key: String = scope(ctx)): SharedPreferences =
        ctx.getSharedPreferences(if (key == QueueIdentity.LEGACY) "recorder" else "recorder-$key", Context.MODE_PRIVATE)

    fun root(ctx: Context) = QueueIdentity.root(ctx.filesDir, scope(ctx)).apply { mkdirs() }
    fun external(ctx: Context) = QueueIdentity.root(ctx.getExternalFilesDir(null) ?: ctx.filesDir, scope(ctx))
    fun chunks(ctx: Context): File {
        val dir = File(root(ctx), "chunks")
        val authorized = scope(ctx) != QueueIdentity.OFF && prefs(ctx).uploadTarget() != null
        QueueRecovery.prepare(dir, authorized, RecorderService.slicer != null || RecorderService.bean != null || RecorderService.link != null)
        return dir
    }

    // A -> B -> A must reject a delayed start, stop or notification action from A's first session too.
    fun epoch(ctx: Context) = index(ctx).getLong(QueueIdentity.EPOCH, 0)
    fun intent(ctx: Context) = Intent(ctx, RecorderService::class.java).putExtra(QueueIdentity.EPOCH, epoch(ctx))
    fun current(ctx: Context, intent: Intent) = intent.getLongExtra(QueueIdentity.EPOCH, -1L) == epoch(ctx)

    fun rememberMove(ctx: Context, from: String?, to: String?) =
        QueueIdentity.rememberMove(index(ctx), scope(ctx), prefs(ctx).uploadTarget(), from, to)

    fun verify(ctx: Context, server: String?, accountId: String?) {
        val selected = scope(ctx)
        if (!QueueIdentity.matches(selected, index(ctx).getString("original", null), prefs(ctx).uploadTarget(), server, accountId)) {
            bind(ctx, null, null)
        }
    }

    fun server(ctx: Context): String? = prefs(ctx).getString("server", null)
    fun accountId(ctx: Context): String? = prefs(ctx).getString("accountId", null)

    /** Called only on the main thread. Keep the old namespace on disk even on logout. */
    fun bind(ctx: Context, target: UploadTarget?, accountId: String?,
             allowGlancePoll: Boolean? = null, hasUploadToken: Boolean = false): String {
        val previous = scope(ctx)
        val next = QueueIdentity.bind(index(ctx), previous, { prefs(ctx, it) }, target, accountId,
            { key -> QueueIdentity.root(ctx.filesDir, key).exists() },
            allowGlancePoll = allowGlancePoll, hasUploadToken = hasUploadToken) { RecorderService.detach() }
        val gen = epoch(ctx)
        if (previous != next) {
            // Immediately clear the previous account's conversation content on switch/logout and
            // advance the session binding/floor so delayed pushes from the prior account cannot resurrect.
            val signedIn = target != null
            LiveSummaryPushReceiver.onSessionChanged(ctx, scope = next, server = target?.server, accountId = accountId, generation = gen)
            RecorderService.glance = signedIn
            RecorderService.glanceKnown = true
            prefs(ctx, next).edit().putBoolean("glance", signedIn).apply()
            CaptureUploadStore.clear(prefs(ctx, previous))
            if (target == null) CaptureUploadStore.clear(prefs(ctx, next))
            else CaptureUploadStore.resetSession()
            RecordingToday.reset()
            AllDayRecWidgetUpdater.clearAndRefresh(ctx, freeze = true)
            DeviceLog.selectAccount(ctx)
        } else {
            LiveSummaryPushReceiver.syncSession(ctx, scope = next, server = target?.server, accountId = accountId, generation = gen)
            if (target != null) {
                RecorderService.glance = true
                RecorderService.glanceKnown = true
            }
            RecorderService.uploader?.refresh(target)
        }
        return next
    }
}

/** Recover interrupted Ogg writes once per directory per process, before either an upload-only
 * start, the first status poll, or a live producer. Later callers must not touch open files. */
internal object QueueRecovery {
    private val prepared = mutableSetOf<String>()

    @Synchronized
    fun prepare(dir: File, authorized: Boolean, producing: Boolean) {
        if (!authorized || producing || dir.absolutePath in prepared) return
        if (!dir.isDirectory && !dir.mkdirs()) return
        val parts = dir.listFiles { f -> f.name.endsWith(".part") } ?: return
        for (part in parts) {
            if (!part.isFile || part.nameWithoutExtension.substringBefore('@').substringBefore('_').toLongOrNull() == null) continue
            val finished = File(dir, part.nameWithoutExtension + ".ogg")
            if (!finished.exists()) part.renameTo(finished)
        }
        prepared += dir.absolutePath
    }
}
