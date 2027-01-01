package com.suyiiyii.live_record

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.security.KeyStore
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLServerSocket
import kotlin.concurrent.thread

/** BeanWifi against a fake Net (no Android): the join's outcomes, and its WebSocket against one served here (plain TCP on
 *  127.0.0.1 in place of the bean's pinned TLS, which AndroidNet does). */
class BeanWifiTest {
    @get:Rule val tmp = TemporaryFolder()  // deleted after each test, failed or not
    private val endpoint = byteArrayOf(1, 0x2B, 0xA8.toByte(), 0xC0.toByte(), 0xBB.toByte(), 1)  // 192.168.43.1:443

    private class Net(val joined: Boolean?, val port: Int = 0, val pin: String? = null, var udpFails: Int = 0,
                      val sendBuffer: Int? = null) : BeanWifi.Net {
        var joins = 0; var connects = 0; var leaves = 0
        val calls = mutableListOf<String>()  // join, udp, connect, in order
        var timeoutMs = 0L
        override fun join(ssid: String, password: String, ms: Long): Boolean? { timeoutMs = ms; joins++; calls += "join"; return joined }
        override fun address() = "192.168.43.7"
        override fun connect(host: String, port: Int, ms: Int): Socket {
            connects++; calls += "connect"
            pin?.let { throw BeanWifi.Pin(it) }
            return Socket().apply { sendBuffer?.let { sendBufferSize = it }; connect(InetSocketAddress(InetAddress.getLoopbackAddress(), this@Net.port)) }
        }
        override fun udp(): DatagramSocket {
            calls += "udp"
            if (udpFails > 0) { udpFails--; throw IOException("bindSocket refused") }  // a VPN's
            return DatagramSocket().apply { close() }  // no keep-alive goes anywhere from a test
        }
        override fun leave() { leaves++ }
    }

    private val logs = mutableListOf<Pair<String, String>>()
    private val logFields = mutableListOf<Map<String, Any?>>()  // each log's fields, as `logs`
    private fun wifi(net: Net, readMs: Int = BeanWifi.READ_MS) =
        BeanWifi("LR-00000000", "0123456789abcdef", net, readMs) { k, t, _, f -> synchronized(logs) { logs += k to t; logFields += f } }

    @Test fun joinConfigBoundsAndSingleAndroidRequest() {
        val low = BeanHotspotConfig(-1, -1, -1, -1)
        assertEquals(15_000L, low.joinTimeoutMs)
        assertEquals(5_000L, low.restartAfterMs)
        assertEquals(0, low.maxJoinRestarts)
        assertEquals(0, low.maxRestarts)
        val high = BeanHotspotConfig(Long.MAX_VALUE, Long.MAX_VALUE, Int.MAX_VALUE, Int.MAX_VALUE)
        assertEquals(240_000L, high.joinTimeoutMs)
        assertEquals(120_000L, high.restartAfterMs)
        assertEquals(16, high.maxRestarts)
        assertEquals(8, high.maxJoinRestarts)
        assertEquals(15_000L, BeanHotspotConfig(15_000).restartAfterMs)
        val net = Net(null)
        assertEquals("beanWifiJoinTimeout", assertThrows(Bean.Fail::class.java) { wifi(net).open(endpoint, 45_000) }.note)
        assertEquals(45_000L, net.timeoutMs)
        assertEquals(1, net.joins)
    }

    @Test fun onlyTheBeansEndpoint() {
        val net = Net(true)
        assertThrows(IOException::class.java) { wifi(net).open(byteArrayOf(1, 0, 168.toByte(), 192.toByte(), 0xBB.toByte(), 1)) }
        assertEquals("not joined for another address", 0, net.joins)
    }

    @Test fun joinRefusedIsNotAskedAgain() {  // the person cancelled Android's dialog (or it found nothing): one ask only
        val net = Net(false)
        assertEquals("beanWifiUnavailable", assertThrows(Bean.Fail::class.java) { wifi(net).open(endpoint) }.note)
        assertEquals(1, net.joins)
        assertTrue(logs.any { it.first == "bean_wifi_fail" && "取消" in it.second })
    }

    /** The keep-alive from the join on, before any socket (ws/soundcore, Eliqi797), once: not again for the socket. */
    @Test fun keepAliveFromTheJoin() {
        val net = Net(true, pin = "00")
        assertThrows(Bean.Fail::class.java) { wifi(net).open(endpoint) }
        assertEquals(listOf("join", "udp", "connect"), net.calls)
        assertTrue(logs.any { it.first == "bean_wifi_join" && "UDP" in it.second })
    }

    @Test fun anotherCertificateEndsAtOnce() {
        val net = Net(true, pin = "00")
        assertEquals("beanWifiNoSocket", assertThrows(Bean.Fail::class.java) { wifi(net).open(endpoint) }.note)
        assertEquals("no retry for a certificate not the bean's", 1, net.connects)
        assertTrue(logs.any { it.first == "bean_wifi_fail" && "证书" in it.second })
    }

    @Test fun webSocket() {
        val server = ServerSocket(0, 1, InetAddress.getLoopbackAddress())
        val request = Bean.wifiTransfer(7, 0)
        val answer = byteArrayOf(0x09, 0xFF.toByte()) + ByteArray(12) { it.toByte() }
        var got: String? = null; var pong: ByteArray? = null; var ua: String? = null
        val bean = thread {
            server.accept().use { s ->
                val i = s.getInputStream(); val o = s.getOutputStream()
                val head = StringBuilder()
                while (!head.endsWith("\r\n\r\n")) head.append(i.read().toChar())
                val key = head.lines().first { it.startsWith("Sec-WebSocket-Key:") }.substringAfter(':').trim()
                ua = head.lines().firstOrNull { it.startsWith("User-Agent:") }
                o.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${BeanWifi.accept(key)}\r\n\r\n".toByteArray())
                val f = BeanWifi.readFrame(i)  // the phone's request: masked hex text
                got = if (f.op == 1) String(f.data) else "op ${f.op}"
                o.write(BeanWifi.frame(0x9, "hi".toByteArray(), null))  // a ping
                o.write(BeanWifi.frame(0x2, answer, null))  // binary
                o.write(BeanWifi.frame(0x1, "OK".toByteArray(), null))  // text that is no frame: dropped
                o.write(BeanWifi.frame(0x1, Bean.hex(answer).toByteArray(), null))  // a frame as hex text
                // a binary message in two fragments: FIN off, then a continuation
                o.write(byteArrayOf(0x02, 4) + answer.copyOfRange(0, 4)); o.write(byteArrayOf(0x80.toByte(), 10) + answer.copyOfRange(4, 14))
                val p = BeanWifi.readFrame(i)
                if (p.op == 0xA) pong = p.data
                o.write(BeanWifi.frame(0x8, ByteArray(0), null))  // close
                o.flush()
                Thread.sleep(200)
            }
        }
        val net = Net(true, server.localPort)
        val w = wifi(net)
        Bean.Timeline.atJoin = mapOf("hotspot_opens" to 3, "hotspot_gap_ms" to 120_000L, "last_read" to "part", "thermal" to null)  // BeanSync's, at the join
        try { w.open(endpoint) } finally { Bean.Timeline.atJoin = emptyMap() }
        val said = synchronized(logs) { logFields[logs.indexOfFirst { it.first == "bean_wifi_socket" && "连上" in it.second }] }
        assertEquals("the timeline in bean_wifi_socket (SU-722)", listOf(3, 120_000L, "part", true, null),
            listOf(said["hotspot_opens"], said["hotspot_gap_ms"], said["last_read"], "thermal" in said, said["thermal"]))
        w.send(request)
        repeat(3) { assertArrayEquals(answer, w.receive(5000)) }
        assertThrows(IOException::class.java) { while (true) w.receive(5000) ?: break }
        bean.join(5000)
        assertEquals(Bean.hex(request), got)
        assertArrayEquals("the ping answered", "hi".toByteArray(), pong)
        assertEquals("User-Agent: okhttp/3.12.13.18", ua)
        assertTrue(logs.any { it.first == "bean_wifi_join" } && logs.any { it.first == "bean_wifi_socket" && "连上" in it.second })
        w.close()
        assertEquals(1, net.leaves)
        assertTrue(logs.any { it.first == "bean_wifi_leave" })
        server.close()
    }

    @Test fun frames() {
        for (n in listOf(0, 125, 126, 65_535, 65_536)) {
            val d = ByteArray(n) { it.toByte() }
            val f = BeanWifi.readFrame(BeanWifi.frame(0x2, d, byteArrayOf(1, 2, 3, 4)).inputStream())
            assertEquals(0x2, f.op); assertTrue(f.fin); assertArrayEquals("$n B", d, f.data)
        }
        assertNull(BeanWifi.unhex("OK"))
        assertNull(BeanWifi.unhex("09ffzz00000000000000"))
        assertArrayEquals(byteArrayOf(0x09, 0xFF.toByte(), 0, 0, 0, 0, 0, 0, 0, 0), BeanWifi.unhex(" 09FF0000000000000000\n"))
        // RFC 6455's example key and answer
        assertEquals("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", BeanWifi.accept("dGhlIHNhbXBsZSBub25jZQ=="))
    }

    /** The bean's side of one WebSocket connection: the phone's handshake answered (`accept` of another key when
     *  `badAccept`), then `then`. */
    private fun serve(server: ServerSocket, badAccept: Boolean = false, then: (InputStream, OutputStream) -> Unit = { _, _ -> }) =
        server.accept().use { s ->
            val i = s.getInputStream(); val o = s.getOutputStream()
            val head = StringBuilder()
            while (!head.endsWith("\r\n\r\n")) head.append(i.read().toChar())
            val key = head.lines().first { it.startsWith("Sec-WebSocket-Key:") }.substringAfter(':').trim()
            o.write(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
                "Sec-WebSocket-Accept: ${BeanWifi.accept(if (badAccept) "x$key" else key)}\r\n\r\n").toByteArray())
            o.flush()
            then(i, o); o.flush()
        }

    private val server = ServerSocket(0, 4, InetAddress.getLoopbackAddress())
    @org.junit.After fun closeServer() = server.close()

    /** reconnect() (SU-722): the socket let go puts no end in the inbox, what it put and was not read is gone (SU-758),
     *  the new one's messages come; its own end is the Wi-Fi's, as ever. */
    @Test fun reconnectKeepsTheInbox() {
        val answer = byteArrayOf(0x09, 0xFF.toByte()) + ByteArray(12) { it.toByte() }
        val stale = byteArrayOf(0x09, 0xFF.toByte()) + ByteArray(12) { 7 }
        val done = java.util.concurrent.CountDownLatch(1)
        val bean = thread {
            // a message the phone took in and nobody read (SU-758: not the new socket's), then on till the phone lets it go
            serve(server) { i, o -> o.write(BeanWifi.frame(0x2, stale, null)); o.flush(); try { while (i.read() >= 0) {} } catch (_: IOException) {} }
            serve(server) { _, o -> o.write(BeanWifi.frame(0x2, answer, null)); o.flush(); done.await(5, java.util.concurrent.TimeUnit.SECONDS) }
        }
        val w = wifi(Net(true, server.localPort))
        w.open(endpoint)
        Thread.sleep(500)  // the old socket's message in the inbox
        w.reconnect()
        org.junit.Assert.assertArrayEquals("the new socket's message, not the old one's", answer, w.receive(5000))
        org.junit.Assert.assertNull("no end from the one let go", w.receive(500))
        done.countDown()
        assertThrows(IOException::class.java) { w.receive(5000) }
        w.close(); bean.join(5000)
    }

    /** wire_log (SU-722): each frame as it was on the wire, the bean's (FIN off then a continuation, unmasked) and the
     *  phone's (one, masked); the TLS (none here: a plain socket); the TCP every 100 ms. Off: nothing. */
    @Test fun wireLog() {
        val answer = byteArrayOf(0x09, 0xFF.toByte()) + ByteArray(40) { it.toByte() }
        val done = CountDownLatch(1)
        val bean = thread {
            serve(server) { i, o ->
                BeanWifi.readFrame(i)
                o.write(byteArrayOf(0x02, 4) + answer.copyOfRange(0, 4)); o.write(byteArrayOf(0x80.toByte(), 38) + answer.copyOfRange(4, 42)); o.flush()
                done.await(5, TimeUnit.SECONDS)
            }
        }
        @Suppress("UNCHECKED_CAST") fun events() = BeanDebug.wireKept()["events"] as List<Map<String, Any?>>
        try {
            BeanDebug.set(mapOf("wire_log" to true))
            val w = wifi(Net(true, server.localPort))
            w.open(endpoint)
            w.send(Bean.wifiDone())
            assertArrayEquals(answer, w.receive(5000))
            Thread.sleep(350)
            done.countDown()
            val e = events()
            val frames = e.filter { it["t"] == "frame" }.map { listOf(it["dir"], it["op"], it["fin"], it["masked"], it["len"]) }
            assertEquals(listOf(listOf("out", "text", true, true, Bean.hex(Bean.wifiDone()).length), listOf("in", "binary", false, false, 4), listOf("in", "cont", true, false, 38)), frames)
            assertEquals("the first 32 bytes, unmasked", Bean.hex(answer.copyOfRange(4, 36)), e.last { it["t"] == "frame" }["head"])
            val tls = e.single { it["t"] == "tls" }
            assertEquals(listOf("default", null), listOf(tls["min"], tls["version"]))
            val tcp = e.filter { it["t"] == "tcp" }
            assertTrue("about every 100 ms: ${tcp.size}", tcp.size >= 2)
            assertEquals("the message's bytes in one window", 42L, tcp.sumOf { it["rx_app"] as Long })
            assertTrue(tcp.all { (it["rcvbuf"] as Int) > 0 && it["srtt_ms"] == null && it["rx_stack"] == null && it.keys.containsAll(BeanDebug.TCP_KEYS) })
            assertEquals("the keep-alive's sends counted (the test's socket is closed: none)", listOf(0, 0), listOf(tcp.last()["udp_ok"], tcp.last()["udp_fail"]))
            w.close(); bean.join(5000)
        } finally { BeanDebug.reset() }
        val off = thread { serve(server) { i, _ -> try { BeanWifi.readFrame(i) } catch (_: IOException) {} } }
        val w = wifi(Net(true, server.localPort))
        w.open(endpoint); w.send(Bean.wifiDone()); w.close(); off.join(5000)
        assertEquals("off: nothing", 0, events().size)
    }

    /** An answer whose Sec-WebSocket-Accept is not of the phone's key: not that socket, the next one taken. */
    @Test fun anotherAcceptIsRefused() {
        val bean = thread { serve(server, badAccept = true); serve(server) { _, _ -> Thread.sleep(300) } }
        val net = Net(true, server.localPort)
        val w = wifi(net)
        w.open(endpoint)
        assertEquals("the first socket refused for its accept", 2, net.connects)
        assertTrue(logs.any { it.first == "bean_wifi_socket" && "accept" in it.second })
        w.close(); bean.join(5000)
    }

    /** udp() failing (bindSocket refused) at the join, then for each socket's try: the socket of that try closed, nothing
     *  kept, said once in 10 s; then the next. */
    @Test fun udpFailureClosesTheSocket() {
        val first = mutableListOf<Int>()
        val bean = thread {
            repeat(3) { serve(server) { i, _ -> first += i.read() } }  // -1: closed by the phone
            serve(server) { _, _ -> Thread.sleep(300) }
        }
        val net = Net(true, server.localPort, udpFails = 4)
        val w = wifi(net)
        w.open(endpoint)
        bean.join(5000)
        assertEquals("the join's said", 1, logs.count { it.first == "bean_wifi_keepalive" && "bindSocket" in it.second })
        assertEquals("each failed try's socket closed", listOf(-1, -1, -1), first)
        assertEquals(4, net.connects)
        assertEquals("the same failure said once", 1, logs.count { it.first == "bean_wifi_socket" && "bindSocket" in it.second })
        assertTrue(logs.last { it.first == "bean_wifi_socket" }.second.startsWith("连上"))
        w.close()
    }

    /** A frame's 64-bit length with its top bit set (negative) or over 4 MB: the socket ends, nothing allocated for it,
     *  the reader's end said to receive() (no Error left to end the app). */
    @Test fun badLengthsEndTheSocket() {
        val negative = byteArrayOf(0x82.toByte(), 0x7F, 0x80.toByte(), 0, 0, 0, 0x40, 0, 0, 0)
        val over = byteArrayOf(0x82.toByte(), 0x7F) + ByteArray(8) { ((4L shl 20) + 1 shr (56 - 8 * it)).toByte() }
        for (f in listOf(negative, over)) {
            assertThrows(IOException::class.java) { BeanWifi.readFrame(f.inputStream()) }
            val bean = thread { serve(server) { i, o -> o.write(f); o.flush(); i.read() } }
            val w = wifi(Net(true, server.localPort))
            w.open(endpoint)
            assertThrows(IOException::class.java) { w.receive(5000) }
            w.close(); bean.join(5000)
        }
    }

    /** A continuation after a message ended (the bean breaking RFC 6455): not that message again, longer; the socket ends. */
    @Test fun aContinuationOfNoMessage() {
        val answer = byteArrayOf(0x09, 0xFF.toByte()) + ByteArray(12) { it.toByte() }
        val bean = thread { serve(server) { i, o -> o.write(BeanWifi.frame(0x2, answer, null)); o.write(BeanWifi.frame(0x0, answer, null)); o.flush(); i.read() } }
        val w = wifi(Net(true, server.localPort))
        w.open(endpoint)
        assertArrayEquals(answer, w.receive(5000))
        assertThrows(IOException::class.java) { w.receive(5000) }
        w.close(); bean.join(5000)
    }

    /** A certificate of its own, made here (keytool): refused as not the bean's (Pin, what it is), taken when it is the pin. */
    @Test fun tlsPinsTheCertificate() {
        val dir = tmp.newFolder(); val ks = File(dir, "k.p12")
        val keytool = File(System.getProperty("java.home"), "bin/keytool").path
        val p = ProcessBuilder(keytool, "-genkeypair", "-keyalg", "RSA", "-keysize", "2048", "-alias", "bean", "-dname", "CN=bean",
            "-validity", "2", "-storetype", "PKCS12", "-keystore", ks.path, "-storepass", "testpass", "-keypass", "testpass")
            .redirectErrorStream(true).start()
        assertEquals(p.inputStream.bufferedReader().readText(), 0, p.waitFor())
        val store = KeyStore.getInstance("PKCS12").apply { ks.inputStream().use { load(it, "testpass".toCharArray()) } }
        val mine = BeanWifi.sha256(store.getCertificate("bean").encoded)
        val ctx = SSLContext.getInstance("TLS").apply {
            init(KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply { init(store, "testpass".toCharArray()) }.keyManagers, null, null)
        }
        val tls = ctx.serverSocketFactory.createServerSocket(0, 4, InetAddress.getLoopbackAddress()) as SSLServerSocket
        val bean = thread { repeat(2) { try { tls.accept().use { it.getOutputStream().write(7); it.getInputStream().read() } } catch (_: IOException) {} } }
        fun dial(pin: String) = BeanWifi.tls(Socket(InetAddress.getLoopbackAddress(), tls.localPort), BeanWifi.HOST, BeanWifi.PORT, 5000, pin)
        assertEquals("seen: its certificate", mine, assertThrows(BeanWifi.Pin::class.java) { dial(BeanWifi.PIN) }.seen)
        dial(mine).use { assertEquals(7, it.getInputStream().read()) }
        bean.join(5000); tls.close()
    }

    /** A peer that takes the TCP connection and says nothing (the hotspot gone mid-way): the handshake ends in `ms`. */
    @Test fun tlsHandshakeTimesOut() {
        val bean = thread { server.accept().use { Thread.sleep(3000) } }
        val t0 = System.nanoTime()
        assertThrows(SocketTimeoutException::class.java) {
            BeanWifi.tls(Socket(InetAddress.getLoopbackAddress(), server.localPort), BeanWifi.HOST, BeanWifi.PORT, 500)
        }
        assertTrue("ended in about 500 ms", (System.nanoTime() - t0) / 1_000_000 < 2500)
        bean.join(5000)
    }

    /** The bean silent readMs once the socket is up (it or its hotspot gone, the socket still open): the reader ends,
     *  receive() says so. */
    @Test fun silenceEndsTheReader() {
        val done = CountDownLatch(1)
        val bean = thread { serve(server) { _, _ -> done.await(10, TimeUnit.SECONDS) } }
        val w = wifi(Net(true, server.localPort), readMs = 500)
        w.open(endpoint)
        assertThrows("ended within the 2 s asked, not a null", IOException::class.java) { w.receive(2000) }
        done.countDown(); w.close(); bean.join(5000)
    }

    /** SU-748: close() interrupts the reader while it is blocked on the socket (a socket read ignores interrupts, so the
     *  flag stays set). The messages after that and the end still reach the inbox, and nothing goes uncaught on the
     *  reader's thread. With inbox.put the reader threw InterruptedException, which ended the app. */
    @Test fun interruptedReaderStillEnds() {
        val answer = byteArrayOf(0x09, 0xFF.toByte()) + ByteArray(12) { it.toByte() }
        val go = CountDownLatch(1)
        val bean = thread {
            serve(server) { _, o ->
                go.await(5, TimeUnit.SECONDS)
                o.write(BeanWifi.frame(0x2, answer, null))  // binary
                o.write(BeanWifi.frame(0x1, Bean.hex(answer).toByteArray(), null))  // a frame as hex text
            }  // then closed: the reader sees the end
        }
        val before = Thread.getAllStackTraces().keys
        val w = wifi(Net(true, server.localPort))
        w.open(endpoint)
        val reader = (Thread.getAllStackTraces().keys - before).single { it.name == "bean-wifi-ws" }
        var uncaught: Throwable? = null
        reader.setUncaughtExceptionHandler { _, e -> uncaught = e }
        reader.interrupt()
        go.countDown()
        assertArrayEquals("binary after the interrupt", answer, w.receive(5000))
        assertArrayEquals("hex text after the interrupt", answer, w.receive(5000))
        assertThrows("the end reached the inbox", IOException::class.java) { w.receive(5000) }
        assertThrows("and stays there", IOException::class.java) { w.receive(100) }
        reader.join(5000)
        assertNull("nothing uncaught on the reader", uncaught)
        w.close(); bean.join(5000)
    }

    /** A write stuck on a bean that reads nothing (small buffers: stuck at once), pinged once it is or not: the reader
     *  still ends readMs on (the pong not on its thread), closing the socket, and the stuck write ends with it. */
    @Test fun stuckWriteEndsWithTheReader() {
        server.receiveBufferSize = 4096
        for (ping in listOf(false, true)) {
            val stuck = CountDownLatch(1); val done = CountDownLatch(1)
            val bean = thread {
                serve(server) { _, o ->
                    if (ping) { stuck.await(5, TimeUnit.SECONDS); o.write(BeanWifi.frame(0x9, "hi".toByteArray(), null)); o.flush() }
                    done.await(15, TimeUnit.SECONDS)
                }
            }
            val w = wifi(Net(true, server.localPort, sendBuffer = 4096), readMs = 2000)
            w.open(endpoint)
            var ended: Exception? = null; val sent = AtomicInteger()
            val writer = thread { try { while (true) { w.send(ByteArray(1 shl 16)); sent.incrementAndGet() } } catch (e: Exception) { ended = e } }
            var was = -1
            while (sent.get() != was) { was = sent.get(); Thread.sleep(300) }  // no send done in 300 ms: stuck
            stuck.countDown()
            writer.join(8000)
            assertFalse("ping $ping: the stuck write ended", writer.isAlive)
            assertTrue("$ended", ended is IOException)
            assertThrows(IOException::class.java) { w.receive(1000) }
            done.countDown(); w.close(); bean.join(5000)
        }
    }
}
