package com.suyiiyii.live_record

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.util.Log
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

/** Canonical silent live-summary JSON contract (`schema_version: 1`) shared with the server and iOS. */
data class LiveSummaryPayload(
    val schemaVersion: Int = SCHEMA_VERSION,
    val event: String,
    val conversationId: String,
    val title: String = "",
    val summary: String = "",
    val speakers: List<String> = emptyList(),
    val speakerCount: Int = speakers.size,
    val updatedAt: Long = 0L,
    val staleAfter: Long = 0L,
    val deepLink: String = defaultDeepLink(conversationId),
    val displayTitle: String = "",
    val displayBody: String = "",
    val going: Boolean = false,
    val pendingSummary: Boolean = false,
    val topic: String = "",
    val speechMinutes: Int = 0,
    val summaryStatus: String = "",
    val ownerAccountId: String = "",
    val ownerServer: String = "",
    val ownerScope: String = "",
) {
    fun isActive(nowSec: Long): Boolean {
        if (event != EVENT_ACTIVE) return false
        if (summaryStatus == "failed") return false
        if (staleAfter > 0L && nowSec >= staleAfter) return false
        if (going || pendingSummary) return true
        if (cleanText(summary).isEmpty()) return false
        return true
    }

    companion object {
        const val SCHEMA_VERSION = 1
        const val EVENT_ACTIVE = "active"
        const val EVENT_DISMISS = "dismiss"
        const val MESSAGE_TYPE = "live_summary"
        const val MAX_DISPLAY_TITLE_CHARS = 60
        const val MAX_DISPLAY_BODY_CHARS = 280

        private val safeConvId = Regex("^[A-Za-z0-9._-]+$")
        private val whitespace = Regex("\\s+")
        private val inlineSpace = Regex("[ \\t\\r]+")
        private val shellTexts = setOf("无", "暂无", "无内容", "无摘要", "none", "n/a", "null", "empty")

        internal fun normalizeServer(raw: String?): String = raw?.trim()?.trimEnd('/').orEmpty()

        internal fun codePointLength(text: String): Int = text.codePointCount(0, text.length)

        internal fun takeCodePoints(text: String, maxCodePoints: Int): String {
            if (maxCodePoints <= 0) return ""
            val total = codePointLength(text)
            if (total <= maxCodePoints) return text
            val endIdx = text.offsetByCodePoints(0, maxCodePoints)
            return text.substring(0, endIdx)
        }

        internal fun truncateCodePoints(text: String, maxCodePoints: Int): String {
            if (maxCodePoints <= 0) return ""
            if (codePointLength(text) <= maxCodePoints) return text
            if (maxCodePoints == 1) return "…"
            return takeCodePoints(text, maxCodePoints - 1).trimEnd() + "…"
        }

        private fun hasLetterOrDigit(text: String): Boolean =
            text.codePoints().anyMatch { Character.isLetterOrDigit(it) }

        /** Strips whitespace and rejects placeholder/punctuation-only shells (aligned with Server & iOS).
         *  Truncates by Unicode code points (matching server Python `len()`) so emoji never split surrogates. */
        fun cleanText(raw: String?, maxChars: Int = Int.MAX_VALUE): String {
            val cleaned = raw?.replace(whitespace, " ")?.trim().orEmpty()
            if (cleaned.isEmpty()) return ""
            if (cleaned.lowercase(Locale.ROOT) in shellTexts) return ""
            if (!hasLetterOrDigit(cleaned)) return ""
            return truncateCodePoints(cleaned, maxChars)
        }

        /** Preserves explicit newlines in server-rendered display bodies while enforcing strict Unicode
         *  code-point caps and preserving the trailing metadata line (people · duration · updated time). */
        fun cleanMultiline(
            raw: String?,
            maxChars: Int = MAX_DISPLAY_BODY_CHARS,
            preserveLastLine: Boolean = true,
        ): String {
            if (raw.isNullOrBlank()) return ""
            val lines = raw.split('\n')
                .map { it.replace(inlineSpace, " ").trim() }
                .filter { it.isNotEmpty() }
            if (lines.isEmpty()) return ""
            val joined = lines.joinToString("\n")
            if (joined.lowercase(Locale.ROOT) in shellTexts) return ""
            if (!hasLetterOrDigit(joined)) return ""
            if (codePointLength(joined) <= maxChars) return joined
            if (preserveLastLine && lines.size >= 2) {
                val tail = lines.last()
                val tailLen = codePointLength(tail)
                if (tailLen >= maxChars) return truncateCodePoints(tail, maxChars)
                val budget = maxChars - tailLen - 1 // 1 code point for '\n'
                if (budget <= 1) return tail
                val head = lines.dropLast(1).joinToString("\n")
                val truncatedHead = if (codePointLength(head) > budget) truncateCodePoints(head, budget) else head
                return if (truncatedHead.isNotEmpty()) "$truncatedHead\n$tail" else tail
            }
            return truncateCodePoints(joined, maxChars)
        }

        fun defaultDeepLink(conversationId: String): String {
            val cid = conversationId.trim()
            return if (cid.isNotEmpty() && cid != "." && cid != ".." && safeConvId.matches(cid)) {
                "alldayrec://conversation/$cid"
            } else {
                "alldayrec://live"
            }
        }

        private fun parseSpeakers(raw: String?): List<String> {
            val text = raw?.trim().orEmpty()
            if (text.isEmpty()) return emptyList()
            val out = LinkedHashSet<String>()
            if (text.startsWith("[")) {
                runCatching {
                    val arr = JSONArray(text)
                    for (i in 0 until arr.length()) {
                        val s = arr.optString(i, "").trim()
                        if (s.isNotEmpty() && s != "S?") out.add(s)
                    }
                }.onSuccess { return out.toList() }
            }
            for (part in text.split(",")) {
                val s = part.trim()
                if (s.isNotEmpty() && s != "S?") out.add(s)
            }
            return out.toList()
        }

        private fun parseSpeakersJson(arr: JSONArray?): List<String> {
            if (arr == null) return emptyList()
            val out = LinkedHashSet<String>()
            for (i in 0 until arr.length()) {
                val s = arr.optString(i, "").trim()
                if (s.isNotEmpty() && s != "S?") out.add(s)
            }
            return out.toList()
        }

        /** Parses a silent FCM data-only message map into a [LiveSummaryPayload], or null if unrelated/invalid. */
        fun fromDataMap(dataMap: Map<String, String?>): LiveSummaryPayload? {
            val type = dataMap["type"]?.trim().orEmpty()
            if (type.isNotEmpty() && type != MESSAGE_TYPE) return null
            val event = dataMap["event"]?.trim()?.lowercase(Locale.ROOT).orEmpty()
            if (event != EVENT_ACTIVE && event != EVENT_DISMISS) return null
            val summaryStatus = dataMap["summary_status"]?.trim()?.lowercase(Locale.ROOT).orEmpty()
            val conversationId = dataMap["conversation_id"]?.trim().orEmpty()
            val title = cleanText(dataMap["title"], MAX_DISPLAY_TITLE_CHARS)
            val summary = cleanMultiline(dataMap["summary"], MAX_DISPLAY_BODY_CHARS)
            val displayTitle = cleanText(dataMap["display_title"], MAX_DISPLAY_TITLE_CHARS)
            val displayBody = cleanMultiline(dataMap["display_body"], MAX_DISPLAY_BODY_CHARS)
            val speakers = parseSpeakers(dataMap["speakers"])
            val parsedCount = dataMap["speaker_count"]?.trim()?.toIntOrNull()
            val speakerCount = maxOf(parsedCount ?: 0, speakers.size)
            val updatedAt = dataMap["updated_at"]?.trim()?.toLongOrNull() ?: 0L
            val staleAfter = dataMap["stale_after"]?.trim()?.toLongOrNull() ?: 0L
            val schemaVersion = dataMap["schema_version"]?.trim()?.toIntOrNull() ?: SCHEMA_VERSION
            val deepLink = dataMap["deep_link"]?.trim()?.takeIf { it.startsWith("alldayrec://") }
                ?: defaultDeepLink(conversationId)
            val goingRaw = dataMap["going"]?.trim()?.lowercase(Locale.ROOT).orEmpty()
            val going = goingRaw == "true" || goingRaw == "1"
            val ownerAccountId = (dataMap["account_id"] ?: dataMap["tenant_id"])?.trim().orEmpty()
            val ownerServer = normalizeServer(dataMap["server"] ?: dataMap["server_url"])
            val ownerScope = dataMap["owner_scope"]?.trim().orEmpty()
            return LiveSummaryPayload(
                schemaVersion = schemaVersion,
                event = event,
                conversationId = conversationId,
                title = title,
                summary = summary,
                speakers = speakers,
                speakerCount = speakerCount,
                updatedAt = updatedAt,
                staleAfter = staleAfter,
                deepLink = deepLink,
                displayTitle = displayTitle,
                displayBody = displayBody,
                going = going,
                summaryStatus = summaryStatus,
                ownerAccountId = ownerAccountId,
                ownerServer = ownerServer,
                ownerScope = ownerScope,
            )
        }

        /** Upload-response parser: converts `/api/chunks?glance=1` `talk` JSON for ongoing conversations
         *  (`state == "going"`), pending closing summaries (`state == "done", summarized == false`), and
         *  finalized summaries (`state == "done", summarized == true`). Compatible with old servers lacking
         *  `display_title` / `display_body` / `stale_after`. */
        fun fromTalkJson(talk: JSONObject?, nowSec: Long, talkAtMs: Long = nowSec * 1000L): LiveSummaryPayload? {
            if (talk == null) return null
            val state = talk.optString("state", "")
            val displayTitle = cleanText(
                talk.optString("display_title", "").takeUnless { talk.isNull("display_title") },
                MAX_DISPLAY_TITLE_CHARS,
            )
            val displayBody = cleanMultiline(
                talk.optString("display_body", "").takeUnless { talk.isNull("display_body") },
                MAX_DISPLAY_BODY_CHARS,
            )
            val conversationId = talk.optString("conversation_id", "").trim()
                .ifEmpty { talk.optString("conversationId", "").trim() }
            val speakers = parseSpeakersJson(talk.optJSONArray("speakers"))
            val count = maxOf(
                talk.optInt("speaker_count", talk.optInt("people", 0)),
                speakers.size,
            )
            val rawUpdatedAt = talk.optLong("updated_at", talk.optLong("updatedAt", 0L))
            val updatedAt = if (rawUpdatedAt > 0L) rawUpdatedAt else (talkAtMs / 1000L)
            val rawStaleAfter = talk.optLong("stale_after", talk.optLong("staleAfter", 0L))
            val deepLink = talk.optString("deep_link", "").trim().takeIf { it.startsWith("alldayrec://") }
                ?: defaultDeepLink(conversationId)

            return when (state) {
                "going" -> {
                    val nowMs = nowSec * 1000L
                    if (talkAtMs > 0L && nowMs - talkAtMs > RecorderService.TALK_MS) return null
                    if (rawStaleAfter > 0L && nowSec >= rawStaleAfter) return null
                    val effectiveStale = if (rawStaleAfter > 0L) rawStaleAfter else (talkAtMs / 1000L) + (RecorderService.TALK_MS / 1000L)
                    val topic = cleanText(talk.optString("topic", "").takeUnless { talk.isNull("topic") }, MAX_DISPLAY_TITLE_CHARS)
                    val title = cleanText(talk.optString("title", "").takeUnless { talk.isNull("title") }, MAX_DISPLAY_TITLE_CHARS).ifBlank { topic }
                    val summary = cleanMultiline(talk.optString("summary", "").takeUnless { talk.isNull("summary") }, MAX_DISPLAY_BODY_CHARS)
                    val minutes = maxOf(1, talk.optInt("speech_s", 0) / 60)
                    LiveSummaryPayload(
                        schemaVersion = SCHEMA_VERSION,
                        event = EVENT_ACTIVE,
                        conversationId = conversationId.ifEmpty { "going:${talk.optString("start", "")}" },
                        title = title,
                        summary = summary,
                        speakers = speakers,
                        speakerCount = count,
                        updatedAt = updatedAt,
                        staleAfter = effectiveStale,
                        deepLink = deepLink,
                        displayTitle = displayTitle,
                        displayBody = displayBody,
                        going = true,
                        topic = topic,
                        speechMinutes = minutes,
                    ).takeIf { it.isActive(nowSec) }
                }
                "done" -> {
                    val summaryStatus = talk.optString("summary_status", "")
                        .takeUnless { talk.isNull("summary_status") }
                        .orEmpty()
                        .ifBlank {
                            talk.optString("summaryStatus", "")
                                .takeUnless { talk.isNull("summaryStatus") }
                                .orEmpty()
                        }
                        .trim()
                        .lowercase(Locale.ROOT)
                    if (summaryStatus == "failed") return null
                    val nowMs = nowSec * 1000L
                    if (rawStaleAfter > 0L) {
                        if (nowSec >= rawStaleAfter) return null
                    } else if (talkAtMs > 0L && nowMs - talkAtMs > RecorderService.TALK_MS) {
                        return null
                    }
                    val title = cleanText(talk.optString("title", "").takeUnless { talk.isNull("title") }, MAX_DISPLAY_TITLE_CHARS)
                    val summary = cleanMultiline(talk.optString("summary", "").takeUnless { talk.isNull("summary") }, MAX_DISPLAY_BODY_CHARS)
                    // P1-5: Legacy payloads with non-empty summary text (even when `summarized` was omitted)
                    // are treated as ready finalized summaries instead of "generating".
                    if (summary.isNotEmpty()) {
                        return LiveSummaryPayload(
                            schemaVersion = SCHEMA_VERSION,
                            event = EVENT_ACTIVE,
                            conversationId = conversationId,
                            title = title,
                            summary = summary,
                            speakers = speakers,
                            speakerCount = count,
                            updatedAt = updatedAt,
                            staleAfter = rawStaleAfter,
                            deepLink = deepLink,
                            displayTitle = displayTitle,
                            displayBody = displayBody,
                            summaryStatus = summaryStatus.ifEmpty { "done" },
                        ).takeIf { it.isActive(nowSec) }
                    }
                    // P1-5: Enter pending ONLY with explicit pending evidence (`summary_status == "pending"`, or
                    // explicit `summarized == false` paired with a real conversation anchor like id/end/stale_after).
                    // Bare `{"state":"done"}` or empty `{}` shells stay silent.
                    val hasExplicitSummarizedFalse =
                        talk.has("summarized") && !talk.isNull("summarized") && !talk.optBoolean("summarized", true)
                    val hasEnd = talk.optString("end", "").takeUnless { talk.isNull("end") }.orEmpty().trim().isNotEmpty()
                    val hasConvAnchor = conversationId.isNotEmpty() || hasEnd || rawStaleAfter > 0L || displayTitle.isNotEmpty()
                    val isPending = when (summaryStatus) {
                        "pending" -> true
                        "done" -> false
                        else -> hasExplicitSummarizedFalse && hasConvAnchor
                    }
                    if (!isPending) return null
                    LiveSummaryPayload(
                        schemaVersion = SCHEMA_VERSION,
                        event = EVENT_ACTIVE,
                        conversationId = conversationId,
                        speakers = speakers,
                        speakerCount = count,
                        updatedAt = updatedAt,
                        staleAfter = rawStaleAfter,
                        deepLink = deepLink,
                        displayTitle = displayTitle,
                        displayBody = displayBody,
                        pendingSummary = true,
                        summaryStatus = "pending",
                    ).takeIf { it.isActive(nowSec) }
                }
                else -> null
            }
        }
    }
}

/** Monotonic version store unifying FCM push and Uploader.talk fallback by `(conversationId, updatedAt)`,
 *  a per-session monotonic high-water mark (`dismissHighWaterAt`), and explicit session ownership
 *  `(scope, server, accountId, accountEpoch, floorSec)` so:
 *  - `accountEpoch` is owned solely by `RecordingAccount.epoch(ctx)` (single source of truth; never
 *    double-incremented by in-memory `clearAll` during A→B switch, P1-1a),
 *  - `mutationSeq` tracks in-process clear/rebind races independently,
 *  - both `Source.PUSH` and `Source.TALK` obey same-session cross-conversation dismiss high-water marks (P2-1), and
 *  - an expired self-hosted `talk` response clears talk-sourced cache cleanly (P2-1). */
object LiveSummaryStore {
    enum class Source { NONE, TALK, PUSH }

    data class SessionBinding(
        val scope: String = "",
        val server: String = "",
        val accountId: String = "",
        val accountEpoch: Long = 0L,
        val floorSec: Long = 0L,
        val mutationSeq: Long = 0L,
    )

    private const val MAX_DISMISSED_KEYS = 64
    private var activePayload: LiveSummaryPayload? = null
    private var activeSource: Source = Source.NONE
    /** Same-session monotonic high-water mark from active/dismissed summaries (applies to BOTH PUSH & TALK). */
    private var dismissHighWaterAt: Long = 0L
    private val dismissedVersions = LinkedHashMap<String, Long>()
    private var session = SessionBinding()

    @Synchronized
    fun currentSession(): SessionBinding = session

    /** Binds a new account/server session, clearing any prior account's display, adopting the single
     *  authoritative persisted `accountEpoch`, advancing `floorSec` monotonically, and resetting the
     *  per-session `dismissHighWaterAt` for the new account. */
    @Synchronized
    fun bindSession(
        scope: String,
        server: String?,
        accountId: String?,
        accountEpoch: Long,
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ) {
        val nextFloor = maxOf(session.floorSec, nowSec)
        session = SessionBinding(
            scope = scope,
            server = LiveSummaryPayload.normalizeServer(server),
            accountId = accountId?.trim().orEmpty(),
            accountEpoch = accountEpoch,
            floorSec = nextFloor,
            mutationSeq = session.mutationSeq + 1L,
        )
        activePayload = null
        activeSource = Source.NONE
        dismissHighWaterAt = 0L
        dismissedVersions.clear()
        RecorderService.liveSummary = null
        RecorderService.talk = null
        RecorderService.talkAt = 0L
    }

    /** Ensures session ownership metadata matches the persisted `RecordingAccount` state without clearing
     *  an already-valid summary for the same session. If the scope/server/account/epoch actually changed,
     *  delegates to [bindSession]. */
    @Synchronized
    fun ensureSession(
        scope: String,
        server: String?,
        accountId: String?,
        accountEpoch: Long,
        persistedFloorSec: Long = 0L,
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ) {
        val normServer = LiveSummaryPayload.normalizeServer(server)
        val normAccount = accountId?.trim().orEmpty()
        if (session.scope.isEmpty() && session.accountEpoch == 0L) {
            val floor = maxOf(session.floorSec, persistedFloorSec)
            session = SessionBinding(
                scope = scope,
                server = normServer,
                accountId = normAccount,
                accountEpoch = accountEpoch,
                floorSec = floor,
                mutationSeq = session.mutationSeq,
            )
            return
        }
        val sameOwner = session.scope == scope &&
            (normServer.isEmpty() || session.server.isEmpty() || session.server == normServer) &&
            (normAccount.isEmpty() || session.accountId.isEmpty() || session.accountId == normAccount)
        if (!sameOwner || (accountEpoch > 0L && accountEpoch != session.accountEpoch)) {
            bindSession(scope, server, accountId, accountEpoch, nowSec = maxOf(nowSec, persistedFloorSec))
            return
        }
        val mergedFloor = maxOf(session.floorSec, persistedFloorSec)
        session = session.copy(
            server = if (normServer.isNotEmpty()) normServer else session.server,
            accountId = if (normAccount.isNotEmpty()) normAccount else session.accountId,
            floorSec = mergedFloor,
        )
    }

    @Synchronized
    fun matchesSession(
        payload: LiveSummaryPayload,
        source: Source = Source.PUSH,
        expectedMutationSeq: Long? = null,
    ): Boolean {
        if (expectedMutationSeq != null && expectedMutationSeq != session.mutationSeq) return false
        if (session.scope == QueueIdentity.OFF) return false
        if (payload.ownerScope.isNotEmpty() && session.scope.isNotEmpty() && payload.ownerScope != session.scope) {
            return false
        }
        if (payload.ownerServer.isNotEmpty() && session.server.isNotEmpty() && payload.ownerServer != session.server) {
            return false
        }
        if (payload.ownerAccountId.isNotEmpty()) {
            if (session.accountId.isEmpty() && session.scope.isNotEmpty()) return false
            if (session.accountId.isNotEmpty() && payload.ownerAccountId != session.accountId) return false
        }
        if (source == Source.PUSH && session.floorSec > 0L) {
            if (payload.updatedAt <= 0L || payload.updatedAt <= session.floorSec) return false
        }
        return true
    }

    @Synchronized
    fun current(nowSec: Long): LiveSummaryPayload? {
        val cur = activePayload ?: return null
        if (!cur.isActive(nowSec)) {
            activePayload = null
            activeSource = Source.NONE
            RecorderService.liveSummary = null
            return null
        }
        return cur
    }

    /** Checks whether a `Source.TALK` payload (including `going` and `pendingSummary`) is permitted under
     *  the current session's ownership and monotonic dismiss high-water mark (P2-1). */
    @Synchronized
    fun allowsTalkPayload(payload: LiveSummaryPayload, nowSec: Long): Boolean {
        if (!payload.isActive(nowSec)) return false
        if (!matchesSession(payload, source = Source.TALK)) return false
        if (payload.updatedAt < dismissHighWaterAt) return false
        val cid = payload.conversationId.trim()
        val dismissedAt = if (cid.isNotEmpty()) dismissedVersions[cid] else null
        if (dismissedAt != null && payload.updatedAt <= dismissedAt) return false
        return true
    }

    /** Resolves `RecorderService.talk` vs cached store for foreground display while enforcing the current
     *  session's `dismissHighWaterAt` on `going` and `pendingSummary` talk snapshots too (P2-1). */
    @Synchronized
    fun resolveTalkForDisplay(talk: JSONObject?, nowSec: Long, talkAtMs: Long): LiveSummaryPayload? {
        val fromTalk = LiveSummaryPayload.fromTalkJson(talk, nowSec, talkAtMs)
        if (fromTalk != null) {
            if (fromTalk.going || fromTalk.pendingSummary) {
                return if (allowsTalkPayload(fromTalk, nowSec)) fromTalk else current(nowSec)
            }
            applyActive(fromTalk, nowSec, source = Source.TALK)
        }
        return current(nowSec)
    }

    @Synchronized
    fun applyActive(
        payload: LiveSummaryPayload,
        nowSec: Long,
        source: Source = Source.PUSH,
        expectedMutationSeq: Long? = null,
    ): Boolean {
        if (!payload.isActive(nowSec)) return false
        if (!matchesSession(payload, source = source, expectedMutationSeq = expectedMutationSeq)) return false
        // P2-1: Enforce same-session monotonic high-water mark for BOTH PUSH and TALK so a stale
        // Uploader.talk snapshot from conversation A cannot resurrect after conversation B was dismissed.
        if (payload.updatedAt < dismissHighWaterAt) return false
        val cid = payload.conversationId.trim()
        val dismissedAt = if (cid.isNotEmpty()) dismissedVersions[cid] else null
        if (dismissedAt != null && payload.updatedAt <= dismissedAt) return false
        val cur = current(nowSec)
        if (cur != null && payload.updatedAt < cur.updatedAt) return false
        activePayload = payload
        activeSource = source
        if (payload.updatedAt > dismissHighWaterAt) {
            dismissHighWaterAt = payload.updatedAt
        }
        RecorderService.liveSummary = payload
        return true
    }

    /** Applies a `dismiss` event monotonically. Returns true if the active display was cleared (or none was active). */
    @Synchronized
    fun applyDismiss(
        conversationId: String,
        updatedAt: Long,
        nowSec: Long,
        payload: LiveSummaryPayload? = null,
        expectedMutationSeq: Long? = null,
    ): Boolean {
        if (payload != null && !matchesSession(payload, source = Source.PUSH, expectedMutationSeq = expectedMutationSeq)) {
            return false
        } else if (expectedMutationSeq != null && expectedMutationSeq != session.mutationSeq) {
            return false
        }
        val cid = conversationId.trim()
        val cur = current(nowSec)
        if (cid.isEmpty()) {
            if (updatedAt > 0L && cur != null && cur.updatedAt > updatedAt) return false
            val floor = maxOf(updatedAt, cur?.updatedAt ?: 0L, nowSec)
            if (cur != null && cur.conversationId.isNotBlank()) {
                recordDismiss(cur.conversationId, floor)
            }
            if (floor > dismissHighWaterAt) dismissHighWaterAt = floor
            activePayload = null
            activeSource = Source.NONE
            RecorderService.liveSummary = null
            RecorderService.talk = null
            RecorderService.talkAt = 0L
            return true
        }
        val dismissVersion = if (updatedAt > 0L) {
            updatedAt
        } else {
            maxOf(cur?.takeIf { it.conversationId == cid }?.updatedAt ?: 0L, nowSec)
        }
        recordDismiss(cid, dismissVersion)
        clearTalkIfStaleOrMatches(cid, dismissVersion)
        if (cur == null) {
            if (dismissVersion > dismissHighWaterAt) dismissHighWaterAt = dismissVersion
            return true
        }
        if (cur.conversationId != cid) return false
        if (cur.updatedAt > dismissVersion) return false
        if (dismissVersion > dismissHighWaterAt) dismissHighWaterAt = dismissVersion
        activePayload = null
        activeSource = Source.NONE
        RecorderService.liveSummary = null
        return true
    }

    /** Clears talk-sourced cached summary when `/api/chunks?glance=1` returns no `talk` (e.g. past 30 min)
     *  or an empty/failed shell, preventing `RecorderService.activeLiveSummary` from falling back to stale cache (P2-1). */
    @Synchronized
    fun clearTalkSynced() {
        if (activeSource == Source.TALK) {
            activePayload = null
            activeSource = Source.NONE
            RecorderService.liveSummary = null
        }
    }

    /** Unconditional clear (glance turned off, logout, or account detach). Advances `floorSec` and in-process
     *  `mutationSeq` without mutating `accountEpoch` (owned solely by persisted `RecordingAccount.epoch`, P1-1a). */
    @Synchronized
    fun clearAll(nowSec: Long = System.currentTimeMillis() / 1000L) {
        val nextFloor = maxOf(session.floorSec, nowSec)
        session = session.copy(
            floorSec = nextFloor,
            mutationSeq = session.mutationSeq + 1L,
        )
        activePayload = null
        activeSource = Source.NONE
        dismissHighWaterAt = 0L
        dismissedVersions.clear()
        RecorderService.liveSummary = null
        RecorderService.talk = null
        RecorderService.talkAt = 0L
    }

    /** Hard reset strictly for JVM unit-test isolation between tests. */
    @Synchronized
    internal fun resetForTest() {
        activePayload = null
        activeSource = Source.NONE
        dismissHighWaterAt = 0L
        dismissedVersions.clear()
        session = SessionBinding()
        RecorderService.liveSummary = null
        RecorderService.talk = null
        RecorderService.talkAt = 0L
    }

    private fun recordDismiss(cid: String, version: Long) {
        val existing = dismissedVersions[cid]
        if (existing == null || version > existing) {
            dismissedVersions.remove(cid)
            dismissedVersions[cid] = version
            while (dismissedVersions.size > MAX_DISMISSED_KEYS) {
                val oldest = dismissedVersions.keys.firstOrNull() ?: break
                dismissedVersions.remove(oldest)
            }
        }
    }

    private fun clearTalkIfStaleOrMatches(cid: String, dismissVersion: Long) {
        val t = RecorderService.talk ?: return
        val talkCid = t.optString("conversation_id", "").trim()
            .ifEmpty { t.optString("conversationId", "").trim() }
        val talkUpdatedAt = t.optLong("updated_at", t.optLong("updatedAt", 0L))
        if (talkCid.isEmpty() || talkCid == cid || (talkUpdatedAt > 0L && talkUpdatedAt <= dismissVersion)) {
            RecorderService.talk = null
            RecorderService.talkAt = 0L
        }
    }
}

/** Pure rendering specification for Android's silent foreground / live-summary notification. */
data class LiveSummaryNotificationSpec(
    val active: Boolean,
    val title: String,
    val body: String,
    val shortCriticalText: String?,
    val promoteLiveUpdate: Boolean,
    val deepLink: String?,
    val silent: Boolean = true,
    val visibility: Int = Notification.VISIBILITY_PUBLIC,
    val publicTitle: String = title,
    val publicBody: String = "",
)

/** Channel policy constants + pure planner testable under JVM unit tests without an Android emulator. */
object LiveSummaryNotificationPlanner {
    const val MIN_LIVE_UPDATES_SDK = 36
    const val MAX_CHIP_CHARS = 12
    const val MAX_DISPLAY_SPEAKERS = 4
    const val DEFAULT_STANDALONE_TTL_MS = 1_800_000L
    const val EXTRA_REQUEST_PROMOTED_ONGOING = "android.requestPromotedOngoing"

    /** Channel contract: IMPORTANCE_LOW, zero sound, zero vibration, zero launcher badge. */
    data class SilentChannelPolicy(
        val channelId: String = RecorderService.CHANNEL,
        val importance: Int = NotificationManager.IMPORTANCE_LOW,
        val soundEnabled: Boolean = false,
        val vibrationEnabled: Boolean = false,
        val showBadge: Boolean = false,
    )

    val channelPolicy = SilentChannelPolicy()

    fun createSilentChannel(name: CharSequence): NotificationChannel =
        NotificationChannel(channelPolicy.channelId, name, channelPolicy.importance).apply {
            setSound(null, null)
            enableVibration(channelPolicy.vibrationEnabled)
            setShowBadge(channelPolicy.showBadge)
        }

    fun truncateChip(text: String, maxChars: Int = MAX_CHIP_CHARS): String {
        val cleaned = text.trim().replace(Regex("\\s+"), " ")
        return LiveSummaryPayload.truncateCodePoints(cleaned, maxChars)
    }

    fun build(
        payload: LiveSummaryPayload?,
        glanceEnabled: Boolean,
        nowSec: Long,
        sdkInt: Int,
        keepAliveTitle: String,
        keepAliveBody: String,
        fallbackSummaryTitle: String,
        speakerCountText: (Int) -> String,
        issueLine: String? = null,
        uploadStalled: Boolean = false,
        publicTitle: String = keepAliveTitle,
        publicBody: String = "",
        goingFallbackTitle: (Int, Int) -> String = { people, minutes ->
            if (people > 0) "对话中 · $people 人 · 已说 ${maxOf(1, minutes)} 分钟"
            else "对话中 · 已说 ${maxOf(1, minutes)} 分钟"
        },
        generatingFallbackTitle: String = "纪要生成中",
        updatedAtText: (Long) -> String? = { null },
    ): LiveSummaryNotificationSpec {
        if (!glanceEnabled || payload == null || !payload.isActive(nowSec)) {
            return LiveSummaryNotificationSpec(
                active = false,
                title = keepAliveTitle,
                body = keepAliveBody,
                shortCriticalText = null,
                promoteLiveUpdate = false,
                deepLink = null,
                silent = true,
                visibility = Notification.VISIBILITY_PUBLIC,
                publicTitle = keepAliveTitle,
                publicBody = keepAliveBody,
            )
        }
        val title = when {
            payload.displayTitle.isNotBlank() -> payload.displayTitle
            payload.going -> payload.title.ifBlank { payload.topic }
                .ifBlank { goingFallbackTitle(payload.speakerCount, payload.speechMinutes) }
            payload.pendingSummary -> generatingFallbackTitle
            else -> LiveSummaryPayload.cleanText(payload.title, LiveSummaryPayload.MAX_DISPLAY_TITLE_CHARS)
                .ifBlank { fallbackSummaryTitle }
        }
        val baseBody = when {
            payload.displayBody.isNotBlank() -> payload.displayBody
            payload.going -> {
                val hasTopicTitle = payload.title.isNotBlank() || payload.topic.isNotBlank()
                when {
                    payload.summary.isNotBlank() -> payload.summary
                    hasTopicTitle -> goingFallbackTitle(payload.speakerCount, payload.speechMinutes)
                    else -> ""
                }
            }
            payload.pendingSummary -> ""
            else -> {
                val speakerLine = when {
                    payload.speakers.isNotEmpty() -> {
                        val head = payload.speakers.take(MAX_DISPLAY_SPEAKERS).joinToString(" · ")
                        val extra = maxOf(payload.speakerCount, payload.speakers.size) - minOf(MAX_DISPLAY_SPEAKERS, payload.speakers.size)
                        if (extra > 0) "$head +$extra" else head
                    }
                    payload.speakerCount > 0 -> speakerCountText(payload.speakerCount)
                    else -> null
                }
                listOfNotNull(
                    speakerLine,
                    LiveSummaryPayload.cleanMultiline(payload.summary).ifBlank { null },
                ).joinToString("\n")
            }
        }
        val hasClock = baseBody.contains("更新 ") || baseBody.contains("Updated ")
        val staleClock = if (payload.going && uploadStalled && payload.updatedAt > 0L && !hasClock) {
            updatedAtText(payload.updatedAt)
        } else {
            null
        }
        // Issues and upload backlogs always sit on a subsequent line and never replace conversation content.
        val body = listOfNotNull(
            baseBody.ifBlank { null },
            staleClock?.takeIf { it.isNotBlank() },
            issueLine?.takeIf { it.isNotBlank() },
        ).joinToString("\n")
        val promote = sdkInt >= MIN_LIVE_UPDATES_SDK
        val chip = if (promote) truncateChip(title) else null
        return LiveSummaryNotificationSpec(
            active = true,
            title = title,
            body = body,
            shortCriticalText = chip,
            promoteLiveUpdate = promote,
            deepLink = payload.deepLink.takeIf { it.startsWith("alldayrec://") },
            silent = true,
            visibility = Notification.VISIBILITY_PRIVATE,
            publicTitle = publicTitle,
            publicBody = publicBody,
        )
    }

    /** Computes remaining milliseconds before a cold-start standalone summary notification must auto-dismiss.
     *  Returns <= 0 when the summary is already expired. */
    fun standaloneTimeoutMs(payload: LiveSummaryPayload, nowSec: Long): Long {
        if (payload.staleAfter > 0L) {
            return (payload.staleAfter - nowSec) * 1000L
        }
        return DEFAULT_STANDALONE_TTL_MS
    }

    /** Android 16+ promoted Live Updates require an ongoing notification (paired with `setTimeoutAfter` for auto-exit). */
    fun standaloneOngoing(spec: LiveSummaryNotificationSpec): Boolean = spec.promoteLiveUpdate

    /** Safely applies Android 16 (API 36+) Live Updates flags without crashing on older SDKs or JVM test doubles.
     *  Decouples promoted-ongoing (API 36.1+ `setRequestPromotedOngoing(boolean)` with API 36.0 official extra
     *  `"android.requestPromotedOngoing"` fallback) from `setShortCriticalText(String)` (verified Android 36/37 signature). */
    fun applyApi36LiveUpdate(
        builder: Any,
        promote: Boolean,
        shortCriticalText: String?,
        sdkInt: Int = Build.VERSION.SDK_INT,
        extraApplier: ((Any, String, Boolean) -> Boolean)? = null,
    ): Boolean {
        if (sdkInt < MIN_LIVE_UPDATES_SDK || !promote) return false
        var appliedAny = false

        val promotedByMethod = runCatching {
            val promoteMethod = builder.javaClass.getMethod("setRequestPromotedOngoing", Boolean::class.javaPrimitiveType)
            promoteMethod.invoke(builder, true)
            true
        }.getOrDefault(false)
        if (promotedByMethod) {
            appliedAny = true
        } else {
            val promotedByExtra = if (extraApplier != null) {
                runCatching { extraApplier(builder, EXTRA_REQUEST_PROMOTED_ONGOING, true) }.getOrDefault(false)
            } else {
                runCatching {
                    val extras = Bundle().apply { putBoolean(EXTRA_REQUEST_PROMOTED_ONGOING, true) }
                    val addExtras = builder.javaClass.getMethod("addExtras", Bundle::class.java)
                    addExtras.invoke(builder, extras)
                    true
                }.getOrElse {
                    Log.w("live-record", "API 36 promoted-ongoing extra unavailable: ${it.message}")
                    false
                }
            }
            if (promotedByExtra) appliedAny = true
        }

        if (!shortCriticalText.isNullOrBlank()) {
            val chipApplied = runCatching {
                val chipMethod = builder.javaClass.getMethod("setShortCriticalText", String::class.java)
                chipMethod.invoke(builder, shortCriticalText)
                true
            }.getOrElse {
                Log.w("live-record", "API 36 setShortCriticalText(String) unavailable: ${it.message}")
                false
            }
            if (chipApplied) appliedAny = true
        }

        return appliedAny
    }
}

/** Public static entry points for pluggable FCM overlays (zero Firebase dependencies in the open-source repo). */
object LiveSummaryPushReceiver {
    const val LIVE_SUMMARY_NOTIFICATION_ID = 2
    const val EXTRA_DEEP_LINK = "alldayrec_deep_link"
    private const val PREF_PUSH = "live_summary_push"
    private const val KEY_FCM_REG = "fcm_reg"
    private const val KEY_SESSION_FLOOR = "session_floor_sec"

    /** Serializes remote notification publication against session switches and clears (P1-1b). */
    private val publishLock = Any()
    @Volatile private var cachedFcmEvent: Map<String, Any?>? = null
    @Volatile private var flutterEmitter: ((Map<String, Any?>) -> Unit)? = null
    /** Optional test hook invoked under [publishLock] right when standalone posting occurs. */
    @Volatile internal var standalonePosterOverride: ((Context, LiveSummaryPayload, Long) -> Unit)? = null

    private fun readPersistedFloor(context: Context): Long =
        runCatching {
            context.getSharedPreferences(PREF_PUSH, Context.MODE_PRIVATE).getLong(KEY_SESSION_FLOOR, 0L)
        }.getOrDefault(0L)

    private fun persistFloor(context: Context, floorSec: Long) {
        runCatching {
            val prefs = context.getSharedPreferences(PREF_PUSH, Context.MODE_PRIVATE)
            val prev = prefs.getLong(KEY_SESSION_FLOOR, 0L)
            if (floorSec > prev) prefs.edit().putLong(KEY_SESSION_FLOOR, floorSec).apply()
        }
    }

    /** Called by [RecordingAccount.bind] on account/server switch or logout. */
    @JvmStatic
    fun onSessionChanged(
        context: Context,
        scope: String,
        server: String?,
        accountId: String?,
        generation: Long,
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ) = synchronized(publishLock) {
        val appCtx = context.applicationContext ?: context
        val floor = maxOf(readPersistedFloor(appCtx), nowSec)
        persistFloor(appCtx, floor)
        LiveSummaryStore.bindSession(
            scope = scope,
            server = server,
            accountId = accountId,
            accountEpoch = generation,
            nowSec = floor,
        )
        cancelStandalone(appCtx)
        RecorderService.refreshLiveSummary()
    }

    /** Ensures session binding reflects the current account without clearing active same-session state. */
    @JvmStatic
    fun syncSession(
        context: Context,
        scope: String,
        server: String?,
        accountId: String?,
        generation: Long,
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ) = synchronized(publishLock) {
        val appCtx = context.applicationContext ?: context
        LiveSummaryStore.ensureSession(
            scope = scope,
            server = server,
            accountId = accountId,
            accountEpoch = generation,
            persistedFloorSec = readPersistedFloor(appCtx),
            nowSec = nowSec,
        )
    }

    /** Attaches MainActivity's MethodChannel callback so live FCM token updates reach Flutter immediately. */
    @JvmStatic
    fun attachFlutterEmitter(emitter: ((Map<String, Any?>) -> Unit)?) {
        flutterEmitter = emitter
        val existing = cachedFcmEvent
        if (emitter != null && existing != null) {
            runCatching { emitter(existing) }
        }
    }

    /** Called by an optional FirebaseMessagingService overlay in `onNewToken(token)`. */
    @JvmStatic
    fun onFcmToken(context: Context, token: String?) {
        val cleaned = token?.trim().orEmpty()
        if (cleaned.isEmpty()) return
        val appCtx = context.applicationContext ?: context
        runCatching {
            appCtx.getSharedPreferences(PREF_PUSH, Context.MODE_PRIVATE)
                .edit().putString(KEY_FCM_REG, cleaned).apply()
        }
        val event = buildTokenEvent(appCtx, cleaned)
        cachedFcmEvent = event
        flutterEmitter?.let { emit -> runCatching { emit(event) } }
    }

    /** Called by an optional FirebaseMessagingService overlay in `onMessageReceived(remoteMessage)`. */
    @JvmStatic
    fun onRemotePayload(context: Context, dataMap: Map<String, String?>) {
        onRemotePayload(context, dataMap, System.currentTimeMillis() / 1000L)
    }

    internal fun onRemotePayload(context: Context, dataMap: Map<String, String?>, nowSec: Long) {
        val payload = LiveSummaryPayload.fromDataMap(dataMap) ?: return
        val appCtx = context.applicationContext ?: context
        synchronized(publishLock) {
            val scope = runCatching { RecordingAccount.scope(appCtx) }.getOrDefault(QueueIdentity.OFF)
            val signedIn = scope != QueueIdentity.OFF
            val glanceEnabled = signedIn && (!RecorderService.glanceKnown || RecorderService.glance)

            if (!glanceEnabled) {
                clearLocked(appCtx, nowSec)
                return
            }

            val server = runCatching { RecordingAccount.server(appCtx) }.getOrNull()
            val accountId = runCatching { RecordingAccount.accountId(appCtx) }.getOrNull()
            val epochBefore = runCatching { RecordingAccount.epoch(appCtx) }.getOrDefault(0L)
            LiveSummaryStore.ensureSession(
                scope = scope,
                server = server,
                accountId = accountId,
                accountEpoch = epochBefore,
                persistedFloorSec = readPersistedFloor(appCtx),
                nowSec = nowSec,
            )
            val capturedSeq = LiveSummaryStore.currentSession().mutationSeq

            if (payload.event == LiveSummaryPayload.EVENT_DISMISS) {
                val cleared = LiveSummaryStore.applyDismiss(
                    payload.conversationId,
                    payload.updatedAt,
                    nowSec,
                    payload = payload,
                    expectedMutationSeq = capturedSeq,
                )
                if (cleared) {
                    cancelStandalone(appCtx)
                    RecorderService.refreshLiveSummary()
                }
                return
            }

            if (!payload.isActive(nowSec)) {
                if (LiveSummaryStore.current(nowSec) == null) {
                    cancelStandalone(appCtx)
                    RecorderService.refreshLiveSummary()
                }
                return
            }

            if (!LiveSummaryStore.applyActive(payload, nowSec, source = LiveSummaryStore.Source.PUSH, expectedMutationSeq = capturedSeq)) {
                return
            }
            if (LiveSummaryStore.currentSession().mutationSeq != capturedSeq) {
                cancelStandalone(appCtx)
                return
            }
            if (RecorderService.refreshLiveSummary()) {
                cancelStandalone(appCtx)
                return
            }
            val override = standalonePosterOverride
            if (override != null) {
                override(appCtx, payload, nowSec)
            } else {
                postStandaloneSilentSummary(appCtx, payload, nowSec)
            }
        }
    }

    /** Clears active live summary state, cancels any standalone summary notification, and restores minimal FGS copy. */
    @JvmStatic
    fun clear(context: Context) {
        clear(context, System.currentTimeMillis() / 1000L)
    }

    internal fun clear(context: Context, nowSec: Long) = synchronized(publishLock) {
        clearLocked(context.applicationContext ?: context, nowSec)
    }

    private fun clearLocked(appCtx: Context, nowSec: Long) {
        val floor = maxOf(readPersistedFloor(appCtx), nowSec)
        persistFloor(appCtx, floor)
        LiveSummaryStore.clearAll(floor)
        cancelStandalone(appCtx)
        RecorderService.refreshLiveSummary()
    }

    /** Returns any cached FCM token event for Flutter's cold-start `pushTokens` pull. */
    @JvmStatic
    fun cachedTokens(context: Context): List<Map<String, Any?>> {
        val current = cachedFcmEvent
        if (current != null) return listOf(current)
        val appCtx = context.applicationContext ?: context
        val saved = runCatching {
            appCtx.getSharedPreferences(PREF_PUSH, Context.MODE_PRIVATE).getString(KEY_FCM_REG, null)
        }.getOrNull()?.trim().orEmpty()
        if (saved.isEmpty()) return emptyList()
        val rebuilt = buildTokenEvent(appCtx, saved)
        cachedFcmEvent = rebuilt
        return listOf(rebuilt)
    }

    /** Resets in-memory state for JVM unit tests. */
    internal fun resetForTest() = synchronized(publishLock) {
        cachedFcmEvent = null
        flutterEmitter = null
        standalonePosterOverride = null
        RecorderService.glanceKnown = false
        LiveSummaryStore.resetForTest()
    }

    private fun buildTokenEvent(context: Context, token: String): Map<String, Any?> {
        val deviceId = runCatching {
            Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)
        }.getOrNull()?.takeIf { it.isNotBlank() } ?: Build.MODEL ?: "android"
        return mapOf(
            "platform" to "android",
            "kind" to "fcm",
            "token" to token,
            "activity_id" to null,
            "device_id" to deviceId,
            "app_version" to DeviceLog.version,
        )
    }

    internal fun cancelStandalone(context: Context) {
        runCatching {
            context.getSystemService(NotificationManager::class.java)?.cancel(LIVE_SUMMARY_NOTIFICATION_ID)
        }
    }

    private fun postStandaloneSilentSummary(context: Context, payload: LiveSummaryPayload, nowSec: Long) {
        runCatching {
            val nm = context.getSystemService(NotificationManager::class.java) ?: return
            val remainingMs = LiveSummaryNotificationPlanner.standaloneTimeoutMs(payload, nowSec)
            if (remainingMs <= 0L) {
                nm.cancel(LIVE_SUMMARY_NOTIFICATION_ID)
                return
            }
            nm.createNotificationChannel(
                LiveSummaryNotificationPlanner.createSilentChannel(context.getString(R.string.recording_channel)),
            )
            val spec = LiveSummaryNotificationPlanner.build(
                payload = payload,
                glanceEnabled = true,
                nowSec = nowSec,
                sdkInt = Build.VERSION.SDK_INT,
                keepAliveTitle = context.getString(R.string.notice_public_summary),
                keepAliveBody = "",
                fallbackSummaryTitle = context.getString(R.string.live_summary_title),
                speakerCountText = { n -> context.getString(R.string.live_summary_speakers, n) },
                publicTitle = context.getString(R.string.notice_public_summary),
                publicBody = "",
            )
            if (!spec.active) {
                nm.cancel(LIVE_SUMMARY_NOTIFICATION_ID)
                return
            }
            val openIntent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                spec.deepLink?.let { putExtra(EXTRA_DEEP_LINK, it) }
            }
            val open = PendingIntent.getActivity(
                context,
                LIVE_SUMMARY_NOTIFICATION_ID,
                openIntent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val ongoing = LiveSummaryNotificationPlanner.standaloneOngoing(spec)
            val publicVersion = Notification.Builder(context, RecorderService.CHANNEL)
                .setContentTitle(spec.publicTitle)
                .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setOngoing(ongoing)
                .setOnlyAlertOnce(true)
                .build()
            val builder = Notification.Builder(context, RecorderService.CHANNEL)
                .setContentTitle(spec.title)
                .setContentText(spec.body)
                .setStyle(Notification.BigTextStyle().bigText(spec.body))
                .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setContentIntent(open)
                .setOngoing(ongoing)
                .setAutoCancel(!ongoing)
                .setOnlyAlertOnce(true)
                .setVisibility(spec.visibility)
                .setPublicVersion(publicVersion)
                .setTimeoutAfter(remainingMs)
            LiveSummaryNotificationPlanner.applyApi36LiveUpdate(
                builder,
                promote = spec.promoteLiveUpdate,
                shortCriticalText = spec.shortCriticalText,
            )
            nm.notify(LIVE_SUMMARY_NOTIFICATION_ID, builder.build())
        }
    }
}
