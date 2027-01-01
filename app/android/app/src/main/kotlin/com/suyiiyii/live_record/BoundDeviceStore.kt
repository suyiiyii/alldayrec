package com.suyiiyii.live_record

import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject

/** Persistent registry of bound hardware recorders (`devices[]`) + independent phone-mic enablement.
 *  Replaces the single-value `source = 'mic' | 'ble'` / `bleName` model while mirroring the primary
 *  device to legacy keys (`bleName`, `bleAddress`, `bleModel`, `bleFw`, `bleBoot`, `bleOtaTransport`,
 *  `bleKicked`) so older widgets, shortcuts, and tests keep working seamlessly. */
object BoundDeviceStore {
    const val MAX_DEVICES = 3
    const val KEY_DEVICES = "boundDevicesJson"
    const val KEY_MIC_ENABLED = "micEnabled"
    const val KIND_LR = "lr"
    const val KIND_BEAN = "bean"

    class DeviceLimitException(val max: Int = MAX_DEVICES) : IllegalStateException("deviceLimitReached")

    data class BoundDevice(
        val name: String,
        val address: String,
        val kind: String = if (Bean.isBean(name)) KIND_BEAN else KIND_LR,
        val enabled: Boolean = true,
        val model: String? = null,
        val fw: String? = null,
        val bootloader: String? = null,
        val bootAddress: String? = null,
        val otaTransport: String? = null,
        val otaTransportAddress: String? = null,
        val kicked: Boolean = false,
        val addedAt: Long = 0L,
    ) {
        val isBean: Boolean get() = kind == KIND_BEAN || Bean.isBean(name)

        fun validBootloader(): String? =
            bootloader?.takeIf { !it.isNullOrBlank() && address == bootAddress }

        fun validOtaTransport(): String =
            otaTransport
                ?.takeIf { address == otaTransportAddress && (it == SmpDfu.TRANSPORT_MCUMGR || it == SmpDfu.TRANSPORT_LEGACY) }
                ?: SmpDfu.TRANSPORT_LEGACY

        fun toJson(): JSONObject = JSONObject().apply {
            put("name", name)
            put("address", address)
            put("kind", kind)
            put("enabled", enabled)
            if (model != null) put("model", model)
            if (fw != null) put("fw", fw)
            if (bootloader != null) put("bootloader", bootloader)
            if (bootAddress != null) put("bootAddress", bootAddress)
            if (otaTransport != null) put("otaTransport", otaTransport)
            if (otaTransportAddress != null) put("otaTransportAddress", otaTransportAddress)
            if (kicked) put("kicked", true)
            if (addedAt > 0L) put("addedAt", addedAt)
        }

        fun toMap(): Map<String, Any?> = mapOf(
            "name" to name,
            "address" to address,
            "kind" to kind,
            "enabled" to enabled,
            "model" to model,
            "fw" to fw,
            "bootloader" to validBootloader(),
            "otaTransport" to validOtaTransport(),
            "kicked" to kicked,
            "addedAt" to addedAt,
        )

        companion object {
            fun fromJson(o: JSONObject): BoundDevice? {
                val name = o.optString("name", "").trim()
                if (name.isEmpty()) return null
                val kind = o.optString("kind", "").ifBlank { if (Bean.isBean(name)) KIND_BEAN else KIND_LR }
                fun optStr(k: String): String? = if (o.isNull(k)) null else o.optString(k, "").takeIf { it.isNotEmpty() }
                return BoundDevice(
                    name = name,
                    address = o.optString("address", ""),
                    kind = kind,
                    enabled = o.optBoolean("enabled", true),
                    model = optStr("model"),
                    fw = optStr("fw"),
                    bootloader = optStr("bootloader"),
                    bootAddress = optStr("bootAddress"),
                    otaTransport = optStr("otaTransport"),
                    otaTransportAddress = optStr("otaTransportAddress"),
                    kicked = o.optBoolean("kicked", false),
                    addedAt = o.optLong("addedAt", 0L),
                )
            }
        }
    }

    private fun readLegacyDevice(prefs: SharedPreferences): BoundDevice? {
        val name = prefs.getString("bleName", null)?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val address = prefs.getString("bleAddress", null) ?: ""
        val source = prefs.getString("source", null)
        // Smooth legacy migration: only auto-enable the hardware device if source was "ble" (or unset while active).
        // If the user was on phone mic ("mic"), keep the binding intact with enabled=false so hardware does not
        // unexpectedly reconnect or steal state.
        val enabled = source == "ble" || (source == null && prefs.getBoolean("active", false))
        return BoundDevice(
            name = name,
            address = address,
            kind = if (Bean.isBean(name)) KIND_BEAN else KIND_LR,
            enabled = enabled,
            model = prefs.getString("bleModel", null),
            fw = prefs.getString("bleFw", null),
            bootloader = prefs.getString("bleBoot", null),
            bootAddress = prefs.getString("bleBootAddress", null),
            otaTransport = prefs.getString("bleOtaTransport", null),
            otaTransportAddress = prefs.getString("bleOtaTransportAddress", null),
            kicked = prefs.getBoolean("bleKicked", false),
        )
    }

    private fun parseList(raw: String?): List<BoundDevice> {
        if (raw.isNullOrBlank()) return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            val seen = HashSet<String>()
            val out = ArrayList<BoundDevice>(arr.length())
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val dev = BoundDevice.fromJson(obj) ?: continue
                if (seen.add(dev.name)) out += dev
            }
            out
        }.getOrDefault(emptyList())
    }

    private fun serializeList(devices: List<BoundDevice>): String {
        val arr = JSONArray()
        for (d in devices) arr.put(d.toJson())
        return arr.toString()
    }

    private fun mirrorPrimary(editor: SharedPreferences.Editor, devices: List<BoundDevice>) {
        val primary = devices.firstOrNull { it.enabled } ?: devices.firstOrNull()
        if (primary == null) {
            editor.remove("bleName").remove("bleAddress")
                .remove("bleModel").remove("bleFw")
                .remove("bleBoot").remove("bleBootAddress")
                .remove("bleOtaTransport").remove("bleOtaTransportAddress")
                .remove("bleKicked")
        } else {
            editor.putString("bleName", primary.name)
                .putString("bleAddress", primary.address)
                .putBoolean("bleKicked", primary.kicked)
            if (primary.model != null) editor.putString("bleModel", primary.model) else editor.remove("bleModel")
            if (primary.fw != null) editor.putString("bleFw", primary.fw) else editor.remove("bleFw")
            if (primary.bootloader != null) editor.putString("bleBoot", primary.bootloader) else editor.remove("bleBoot")
            if (primary.bootAddress != null) editor.putString("bleBootAddress", primary.bootAddress) else editor.remove("bleBootAddress")
            if (primary.otaTransport != null) editor.putString("bleOtaTransport", primary.otaTransport) else editor.remove("bleOtaTransport")
            if (primary.otaTransportAddress != null) editor.putString("bleOtaTransportAddress", primary.otaTransportAddress) else editor.remove("bleOtaTransportAddress")
        }
    }

    private fun writeLocked(prefs: SharedPreferences, devices: List<BoundDevice>) {
        val editor = prefs.edit().putString(KEY_DEVICES, serializeList(devices))
        mirrorPrimary(editor, devices)
        editor.apply()
    }

    /** Idempotently migrates legacy single-source config (`source` + `active` + `bleName`) into
     *  `boundDevicesJson` + `micEnabled` without ever auto-starting phone mic or losing a bound device. */
    @Synchronized
    fun ensureMigrated(prefs: SharedPreferences) {
        val hasDevices = prefs.contains(KEY_DEVICES)
        val hasMic = prefs.contains(KEY_MIC_ENABLED)
        if (hasDevices && hasMic) return
        val editor = prefs.edit()
        if (!hasDevices) {
            val legacy = readLegacyDevice(prefs)
            val migrated = if (legacy != null) listOf(legacy) else emptyList()
            editor.putString(KEY_DEVICES, serializeList(migrated))
            if (migrated.isNotEmpty()) mirrorPrimary(editor, migrated)
        }
        if (!hasMic) {
            val source = prefs.getString("source", null)
            val active = prefs.getBoolean("active", false)
            // Preserve exact prior phone-mic running state: never auto-enable if user had stopped or was on BLE.
            val micOn = active && source != "ble"
            editor.putBoolean(KEY_MIC_ENABLED, micOn)
        }
        editor.apply()
    }

    @Synchronized
    fun list(prefs: SharedPreferences): List<BoundDevice> {
        if (prefs.contains(KEY_DEVICES)) {
            val stored = parseList(prefs.getString(KEY_DEVICES, null))
            // Compatibility with tests that write bleName directly after a prior empty list was not touched
            if (stored.isNotEmpty()) return stored
            val legacyName = prefs.getString("bleName", null)?.trim()
            if (!legacyName.isNullOrEmpty()) {
                return listOfNotNull(readLegacyDevice(prefs))
            }
            return stored
        }
        return listOfNotNull(readLegacyDevice(prefs))
    }

    @Synchronized
    fun find(prefs: SharedPreferences, name: String): BoundDevice? =
        list(prefs).firstOrNull { it.name == name }

    @Synchronized
    fun contains(prefs: SharedPreferences, name: String, address: String? = null): Boolean {
        val dev = find(prefs, name) ?: return false
        return address == null || dev.address == address
    }

    @Synchronized
    fun canAdd(prefs: SharedPreferences, name: String): Boolean {
        val current = list(prefs)
        return current.any { it.name == name } || current.size < MAX_DEVICES
    }

    @Synchronized
    fun upsert(
        prefs: SharedPreferences,
        name: String,
        address: String,
        enabled: Boolean = true,
        nowMs: Long = System.currentTimeMillis(),
    ): BoundDevice {
        val current = list(prefs).toMutableList()
        val idx = current.indexOfFirst { it.name == name }
        val kind = if (Bean.isBean(name)) KIND_BEAN else KIND_LR
        val entry = if (idx >= 0) {
            val old = current[idx]
            val addrChanged = old.address != address
            old.copy(
                address = address,
                kind = kind,
                enabled = enabled,
                kicked = false,
                bootloader = if (addrChanged) null else old.bootloader,
                bootAddress = if (addrChanged) null else old.bootAddress,
                otaTransport = if (addrChanged) null else old.otaTransport,
                otaTransportAddress = if (addrChanged) null else old.otaTransportAddress,
            )
        } else {
            if (current.size >= MAX_DEVICES) throw DeviceLimitException(MAX_DEVICES)
            BoundDevice(name = name, address = address, kind = kind, enabled = enabled, addedAt = nowMs)
        }
        if (idx >= 0) current[idx] = entry else current.add(entry)
        writeLocked(prefs, current)
        return entry
    }

    @Synchronized
    fun update(prefs: SharedPreferences, name: String, transform: (BoundDevice) -> BoundDevice): BoundDevice? {
        val current = list(prefs).toMutableList()
        val idx = current.indexOfFirst { it.name == name }
        if (idx < 0) return null
        val updated = transform(current[idx])
        current[idx] = updated
        writeLocked(prefs, current)
        return updated
    }

    @Synchronized
    fun setEnabled(prefs: SharedPreferences, name: String, enabled: Boolean): BoundDevice? =
        update(prefs, name) { it.copy(enabled = enabled) }

    @Synchronized
    fun remove(prefs: SharedPreferences, name: String): Boolean {
        val current = list(prefs).toMutableList()
        val removed = current.removeAll { it.name == name }
        if (!removed) return false
        writeLocked(prefs, current)
        return true
    }

    @Synchronized
    fun isMicEnabled(prefs: SharedPreferences): Boolean {
        if (prefs.contains(KEY_MIC_ENABLED)) return prefs.getBoolean(KEY_MIC_ENABLED, false)
        return prefs.getBoolean("active", false) && prefs.getString("source", "mic") != "ble"
    }

    @Synchronized
    fun setMicEnabled(prefs: SharedPreferences, enabled: Boolean) {
        prefs.edit().putBoolean(KEY_MIC_ENABLED, enabled).apply()
    }
}
