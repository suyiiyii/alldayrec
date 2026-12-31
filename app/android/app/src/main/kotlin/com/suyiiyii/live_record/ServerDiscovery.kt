package com.suyiiyii.live_record

import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Handler
import android.os.Looper

/** A bounded DNS-SD snapshot. Older NSD implementations allow one resolve at a time. */
@Suppress("DEPRECATION")
internal class ServerDiscovery(private val nsd: NsdManager, private val done: (List<Map<String, Any>>) -> Unit) :
    NsdManager.DiscoveryListener, NsdManager.ResolveListener {
    private val main = Handler(Looper.getMainLooper())
    private val pending = ArrayDeque<NsdServiceInfo>()
    private val records = mutableMapOf<String, List<Map<String, Any>>>()
    private var resolving = false
    private var closed = false

    fun start() {
        main.postDelayed({ finish() }, 4000)
        try {
            nsd.discoverServices("_alldayrec._tcp", NsdManager.PROTOCOL_DNS_SD, this)
        } catch (_: RuntimeException) { finish() }
    }

    fun finish() {
        if (closed) return
        closed = true
        main.removeCallbacksAndMessages(null)
        runCatching { nsd.stopServiceDiscovery(this) }
        done(records.values.flatten())
    }

    override fun onServiceFound(info: NsdServiceInfo) {
        main.post {
            if (!closed) {
                pending.add(info)
                resolveNext()
            }
        }
    }

    private fun resolveNext() {
        if (closed || resolving || pending.isEmpty()) return
        resolving = true
        try {
            nsd.resolveService(pending.removeFirst(), this)
        } catch (_: RuntimeException) {
            resolving = false
            main.post { resolveNext() }
        }
    }

    override fun onServiceResolved(info: NsdServiceInfo) {
        main.post {
            if (closed) return@post
            val hosts = if (Build.VERSION.SDK_INT >= 34) info.hostAddresses else listOfNotNull(info.host)
            val txt = info.attributes
            records[info.serviceName] = hosts.mapNotNull { host ->
                val address = host.hostAddress ?: return@mapNotNull null
                mapOf("host" to address, "port" to info.port,
                    "v" to txt["v"]?.decodeToString().orEmpty(),
                    "server_id" to txt["server_id"]?.decodeToString().orEmpty(),
                    "name" to txt["name"]?.decodeToString().orEmpty())
            }
            resolving = false
            resolveNext()
        }
    }

    override fun onResolveFailed(info: NsdServiceInfo, error: Int) {
        main.post { resolving = false; resolveNext() }
    }
    override fun onServiceLost(info: NsdServiceInfo) { main.post { records.remove(info.serviceName) } }
    override fun onStartDiscoveryFailed(type: String, error: Int) { main.post { finish() } }
    override fun onStopDiscoveryFailed(type: String, error: Int) {}
    override fun onDiscoveryStarted(type: String) {}
    override fun onDiscoveryStopped(type: String) {}
}
