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

    internal fun serverPath(server: String): String {
        val raw = server.trim().trimEnd('/')
        val schemeEnd = raw.indexOf("://")
        if (schemeEnd < 0) return ""
        val pathStart = raw.indexOf('/', schemeEnd + 3)
        return if (pathStart < 0) "" else raw.substring(pathStart)
    }

    internal fun serverOrigin(server: String): String {
        val raw = server.trim().trimEnd('/')
        val schemeEnd = raw.indexOf("://")
        if (schemeEnd < 0) return raw
        val pathStart = raw.indexOf('/', schemeEnd + 3)
        return if (pathStart < 0) raw else raw.substring(0, pathStart)
    }

    /** Stable self-hosted queue owner key derived from (instanceId/serverId/origin, path, queueOwner).
     *  Strictly independent of managed accountId so self-hosted upload credentials and lock-screen
     *  summary policies are never altered. */
    fun selfOwnerKey(server: String, queueOwner: String?, instanceId: String?, serverId: String?): String? {
        val qo = queueOwner?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val hostId = instanceId?.trim()?.takeIf { it.isNotEmpty() }?.let { "inst:$it" }
            ?: serverId?.trim()?.takeIf { it.isNotEmpty() }?.let { "srv:$it" }
            ?: ("origin:" + serverOrigin(server))
        val raw = "$hostId\u0000${serverPath(server)}\u0000queueOwner:$qo"
        return MessageDigest.getInstance("SHA-256").digest(raw.toByteArray()).joinToString("") { "%02x".format(it) }
    }

    private val stateLock = Any()

    private fun claimedByOtherOwner(state: SharedPreferences, scope: String, qoKey: String): Boolean {
        if (scope.isBlank() || scope == OFF) return false
        for ((k, v) in state.all) {
            val s = v as? String ?: continue
            if (k.startsWith("qo:") && k != "qo:$qoKey" && s == scope) return true
            if (k.startsWith("qoDrain:") && k != "qoDrain:$qoKey" &&
                s.split(',').any { it.trim() == scope }) return true
        }
        return false
    }

    fun drainScopes(state: SharedPreferences, ownerKey: String?, activeScope: String): List<String> = synchronized(stateLock) {
        if (ownerKey.isNullOrBlank()) return emptyList()
        val raw = state.getString("qoDrain:$ownerKey", null) ?: return emptyList()
        return raw.split(',').map { it.trim() }.filter { it.isNotEmpty() && it != OFF && it != activeScope }.distinct()
    }

    private fun addDrainScope(state: SharedPreferences, ownerKey: String, activeScope: String, candidate: String): String? {
        if (candidate.isBlank() || candidate == OFF || candidate == activeScope) return state.getString("qoDrain:$ownerKey", null)
        val existing = drainScopes(state, ownerKey, activeScope).toMutableList()
        if (candidate !in existing) existing += candidate
        return existing.joinToString(",").takeIf { it.isNotEmpty() }
    }

    fun removeDrainScope(state: SharedPreferences, ownerKey: String?, finishedScope: String): Unit = synchronized(stateLock) {
        if (ownerKey.isNullOrBlank()) return
        if (state.getString("qoActiveKey", null) != ownerKey) return
        val remaining = (state.getString("qoDrain:$ownerKey", null) ?: return)
            .split(',').map { it.trim() }.filter { it.isNotEmpty() && it != finishedScope }.distinct()
        val edit = state.edit()
        if (remaining.isEmpty()) edit.remove("qoDrain:$ownerKey") else edit.putString("qoDrain:$ownerKey", remaining.joinToString(","))
        edit.commit()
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
    fun rememberMove(state: SharedPreferences, scope: String, current: UploadTarget?, from: String?, to: String?,
                     currentAccountId: String? = null): Boolean = synchronized(stateLock) {
        if (current == null || from != current.server || scope == OFF || !currentAccountId.isNullOrBlank()) return false
        val next = UploadTarget.from(to, current.token) ?: return false
        val owner = if (scope == LEGACY) state.getString("original", null) else scope
        val k = key(current, null)
        val knownQoOwner = state.getString("qoActiveScope", null) == scope
        if (!knownQoOwner && owner != state.getString("move:$k", k)) return false
        return state.edit().putString("move:${key(next, null)}", owner ?: k).commit()
    }

    private fun sameTarget(a: UploadTarget?, b: UploadTarget?): Boolean =
        a?.server == b?.server && a?.token == b?.token

    fun bind(state: SharedPreferences, previous: String, prefs: (String) -> SharedPreferences,
             target: UploadTarget?, accountId: String?, hasDirectory: (String) -> Boolean = { false },
             allowGlancePoll: Boolean? = null, hasUploadToken: Boolean = false,
             queueOwner: String? = null, instanceId: String? = null, serverId: String? = null,
             clearHalt: Boolean = true,
             detach: () -> Unit): String = synchronized(stateLock) {
        val old = prefs(previous)
        val oldTarget = old.uploadTarget()
        val selection = QueueIdentity.select(state.getString("original", null),
            if (previous == QueueIdentity.LEGACY) oldTarget else null, target, accountId) { key ->
            hasDirectory(key) || prefs(key).all.isNotEmpty()
        }
        val alias = if (target != null && accountId.isNullOrBlank())
            state.getString("move:${key(target, null)}", null) else null
        val baseBinding = if (alias == null) selection else
            Binding(if (alias == selection.original) LEGACY else alias, selection.original)

        val qoKey = if (target != null && accountId.isNullOrBlank())
            selfOwnerKey(target.server, queueOwner, instanceId, serverId) else null
        var qoPrimaryWrite: String? = null
        var qoDrainWrite: String? = null
        val binding = if (qoKey != null) {
            val existingPrimary = state.getString("qo:$qoKey", null)
            // Only treat the active scope as the same credential when BOTH server and token match
            // AND the scope has not already been claimed by another queueOwner.
            val sameValidCredential = previous != OFF && oldTarget != null &&
                oldTarget.server.trimEnd('/') == target!!.server.trimEnd('/') &&
                oldTarget.token == target.token
            val prevAdoptable = sameValidCredential && !claimedByOtherOwner(state, previous, qoKey)
            val baseClaimedByOther = claimedByOtherOwner(state, baseBinding.scope, qoKey)
            val baseExists = baseBinding.scope != OFF &&
                (baseBinding.scope == LEGACY || hasDirectory(baseBinding.scope) || prefs(baseBinding.scope).all.isNotEmpty())
            if (existingPrimary != null) {
                // Keep primary queue in place; only register another historical queue for the same server+token
                // or verified move alias when that directory is NOT already owned by another queueOwner.
                if (prevAdoptable && previous != existingPrimary) {
                    qoDrainWrite = addDrainScope(state, qoKey, existingPrimary, previous)
                }
                if ((sameValidCredential || alias != null) && !baseClaimedByOther &&
                    baseBinding.scope != existingPrimary && baseExists) {
                    val baseWithDrain = if (qoDrainWrite != null) {
                        val parts = qoDrainWrite.split(',').filter { it.isNotBlank() }.toMutableList()
                        if (baseBinding.scope !in parts) parts += baseBinding.scope
                        parts.joinToString(",")
                    } else {
                        addDrainScope(state, qoKey, existingPrimary, baseBinding.scope)
                    }
                    qoDrainWrite = baseWithDrain
                }
                Binding(existingPrimary, baseBinding.original)
            } else {
                // First time learning queueOwner: adopt an existing queue in place ONLY when proven by
                // the same server+token or verified move alias and not already owned by another queueOwner.
                val adopted = when {
                    prevAdoptable -> previous
                    alias != null && baseBinding.scope != OFF && !baseClaimedByOther -> baseBinding.scope
                    baseExists && !baseClaimedByOther -> baseBinding.scope
                    else -> qoKey
                }
                qoPrimaryWrite = adopted
                Binding(adopted, baseBinding.original)
            }
        } else {
            baseBinding
        }

        val changed = previous != binding.scope
        val targetChanged = !sameTarget(oldTarget, target)
        if (changed) detach()
        // Persist the only proof of ownership of a flat queue before forgetting its original credential.
        val needsStateCommit = changed || targetChanged || !state.contains("scope") ||
            state.getString("original", null) != binding.original ||
            qoPrimaryWrite != null || qoDrainWrite != null ||
            state.getString("qoActiveKey", null) != qoKey
        if (needsStateCommit) {
            val edit = state.edit().putString("original", binding.original).putString("scope", binding.scope)
            if (changed) edit.putLong(EPOCH, state.getLong(EPOCH, 0) + 1L)
            if (qoKey != null) {
                if (qoPrimaryWrite != null) edit.putString("qo:$qoKey", qoPrimaryWrite)
                if (qoDrainWrite != null) edit.putString("qoDrain:$qoKey", qoDrainWrite)
                edit.putString("qoActiveKey", qoKey)
                edit.putString("qoActiveScope", binding.scope)
            } else {
                edit.remove("qoActiveKey").remove("qoActiveScope")
            }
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
        val selEdit = selected.edit()
            .putString("server", target?.server)
            .putString("token", target?.token)
            .putString("accountId", cleanedAccountId)
            .putBoolean("managedAuth", managedAuth)
            .putBoolean("glancePollTalk", pollTalk)
        if (changed || targetChanged || clearHalt) {
            selEdit.remove("haltedAt").remove("haltedReason")
        }
        if (qoKey != null) {
            selEdit.putString("queueOwner", queueOwner?.trim())
            selEdit.putString("queueOwnerKey", qoKey)
        } else if (cleanedAccountId != null || target == null) {
            selEdit.remove("queueOwner").remove("queueOwnerKey")
        }
        selEdit.apply()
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

    /** Secondary historical queues belonging to the active self-hosted queueOwner, to be drained sequentially
     *  without moving or overwriting audio files. */
    fun drainQueues(ctx: Context): List<Triple<String, File, SharedPreferences>> {
        val idx = index(ctx)
        val active = scope(ctx)
        val qoKey = idx.getString("qoActiveKey", null) ?: return emptyList()
        return QueueIdentity.drainScopes(idx, qoKey, active).map { sc ->
            val dir = File(QueueIdentity.root(ctx.filesDir, sc), "chunks")
            Triple(sc, dir, prefs(ctx, sc))
        }
    }

    fun markDrainScopeFinished(ctx: Context, finishedScope: String) {
        val idx = index(ctx)
        val qoKey = idx.getString("qoActiveKey", null) ?: return
        QueueIdentity.removeDrainScope(idx, qoKey, finishedScope)
    }

    // A -> B -> A must reject a delayed start, stop or notification action from A's first session too.
    fun epoch(ctx: Context) = index(ctx).getLong(QueueIdentity.EPOCH, 0)
    fun intent(ctx: Context) = Intent(ctx, RecorderService::class.java).putExtra(QueueIdentity.EPOCH, epoch(ctx))
    fun current(ctx: Context, intent: Intent) = intent.getLongExtra(QueueIdentity.EPOCH, -1L) == epoch(ctx)

    fun rememberMove(ctx: Context, from: String?, to: String?) =
        QueueIdentity.rememberMove(index(ctx), scope(ctx), prefs(ctx).uploadTarget(), from, to, accountId(ctx))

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
             allowGlancePoll: Boolean? = null, hasUploadToken: Boolean = false,
             queueOwner: String? = null, instanceId: String? = null, serverId: String? = null,
             clearHalt: Boolean = true): String {
        val previous = scope(ctx)
        val oldTarget = prefs(ctx, previous).uploadTarget()
        val next = QueueIdentity.bind(index(ctx), previous, { prefs(ctx, it) }, target, accountId,
            { key -> QueueIdentity.root(ctx.filesDir, key).exists() },
            allowGlancePoll = allowGlancePoll, hasUploadToken = hasUploadToken,
            queueOwner = queueOwner, instanceId = instanceId, serverId = serverId,
            clearHalt = clearHalt) { RecorderService.detach() }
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
            val targetChanged = oldTarget?.server != target?.server || oldTarget?.token != target?.token
            RecorderService.uploader?.refresh(target, clearHalt = targetChanged || clearHalt)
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
