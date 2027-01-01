// The D3200 recorder bean's Wi-Fi fast transfer (#431): its hotspot joined (NEHotspotConfiguration: iOS asks the
// person each time, the name being new each time), then a WebSocket over TLS to the bean, the one certificate the bean
// has pinned (expired and not for its address: only for this endpoint, nothing else trusts it). Requests go as hex text,
// answers come as binary 09 FF frames (ws/soundcore wifi.py, 0BSD; Eliqi797/open-feishu-recording-bean
// PinnedRecorderLink.swift, MIT, for the endpoint, the pin and the request headers; see
// THIRD_PARTY_NOTICES.md). BeanSync (Bean.swift) does the rest, as over BLE; BeanLink carries its bytes here meanwhile.
import BackgroundTasks
import CryptoKit
import Foundation
import Network
import NetworkExtension
import UIKit

final class BeanWifi {
  static let host = "192.168.43.1", port: UInt16 = 443  // the bean's, whatever else it answers
  static let keepPort: UInt16 = 32003  // the keep-alive's (udp_keepalive_ms), as Android's keep()
  /// SHA-256 of the bean's certificate (DER), as Eliqi797 found it
  static let pin = "3f2667135cafff135614944392d6b3bc0e991b2ca55dbe9e469caca44d5a0125"

  private let device: String, ssid: String, password: String
  private let hotspotConfig: BeanHotspotConfig
  private let q = DispatchQueue(label: "bean.wifi")
  @Shared private var ws: NWConnection?  // set once it is up: what goes after that ends receive()
  private let inbox = Inbox<[UInt8]?>()  // nil: the socket went
  @Shared private var seen: String?  // the certificate's pin, as it came
  @Shared private(set) var bytes: Int64 = 0
  @Shared private var readAt: Int64 = 0  // when the last read was asked for (BeanDebug.hold())
  @Shared private var pongByHand = false  // the socket's pings answered here, not by Network.framework (pong: manual)
  @Shared private var ownFrames = false  // the socket's WebSocket done here (ws_impl nw: Ws), not by Network.framework
  @Shared private var udp: UdpKeep?  // udp_keepalive_ms's, from the join to close()
  @Shared private var trail = ""  // a try's states, for its log
  @Shared private var lastVia = "?"  // a try's interfaces
  @Shared private var waitingWhy = ""  // why the socket's path is not there (localNetworkDenied: the permission refused)
  private var monitor: NWPathMonitor?
  /// The step open() is at, for the device page (BeanSync.wifiStep): join or socket, and its try
  var onStep: (String, Int) -> Void = { _, _ in }

  init(device: String, ssid: String, password: String, hotspotConfig: BeanHotspotConfig = BeanHotspotConfig()) {
    self.device = device; self.ssid = ssid; self.password = password; self.hotspotConfig = hotspotConfig
  }

  private func log(_ kind: String, _ text: String, _ level: String? = nil, _ fields: [String: Any] = [:]) {
    Ble.log("bean \(kind): \(text)")
    DeviceLog.app(device, kind, text, level: level, fields: fields)
  }

  private static func mono() -> Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }

  /// The hotspot (checked: iOS can say joined and not be), then the socket on it: up to 90 s while its address comes up and the person answers iOS's local
  /// network question (the first time). `endpoint`: the 1A/05 answer, only ever the bean's fixed one.
  func open(_ endpoint: [UInt8]) throws {
    let at = Bean.endpoint(endpoint) ?? "?"
    guard at == "\(BeanWifi.host):\(BeanWifi.port)" else {
      log("bean_wifi_fail", "热点地址 \(at) 不是豆子固定的那个，不连", "warn", ["step": "endpoint", "endpoint": at])
      throw Bean.Fail("hotspot at \(at), not the bean's", note: "beanWifiNoHotspot")
    }
    watch()
    BeanWifi.forget(but: ssid)
    let t0 = BeanWifi.mono()
    // iOS joins once the person taps 加入 on its question; joined before about 4.5 s after the bean's answer it often
    // says joined and is not (its own 「无法加入网络」 then, the phone still on the Wi-Fi before; 11-08 to 11-10: 4 of
    // 6 such, none of 4 later), the hotspot not up yet; a second try, asking nothing, joined each time: wait for it
    if BeanWifi.inFront() { Thread.sleep(forTimeInterval: 5) }  // in the background: on to the try that says so
    var joinedOnce = false
    var away: Int64 = 0  // this fast transfer's waits for the app to come to the front, all of them
    for (n, wait) in [0.0, 2, 4, 8].enumerated() {
      if wait > 0 { Thread.sleep(forTimeInterval: wait) }
      onStep("join", n + 1)
      // iOS joins nothing for an app in the background (14 applicationIsNotInForeground: 11-11 14:00, gone 8 s before and
      // back 32 s later): 10 s in all for it to come back, then the try, whose answer ends it (beanWifiBackground). Not
      // longer: iOS suspends the app soon after, its background task (BeanLink.wentBack()) lasting 30 s at most, and the
      // bean's hotspot stays on meanwhile (12-09: 6 h). Inactive (iOS's own join question, Control Center) is in front
      // still: the question of the try before must not hold up this one
      if !BeanWifi.inFront() && away < 10_000 {
        let w0 = BeanWifi.mono()
        while !BeanWifi.inFront() && away + BeanWifi.mono() - w0 < 10_000 { Thread.sleep(forTimeInterval: 0.5) }
        let waited = BeanWifi.mono() - w0
        away += waited
        let back = BeanWifi.inFront()
        log("bean_wifi_front", back ? "App 在后台，等它回到前台 \(waited) ms 再加入热点（第 \(n + 1) 次）" : "App 一直在后台（共等 \(away / 1000) s），照样试加入（第 \(n + 1) 次）",
            back ? nil : "warn", ["ms": waited, "total_ms": away, "front": back, "try": n + 1])
      }
      let t1 = BeanWifi.mono()
      let c = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
      // not joinOnce: iOS leaves such a hotspot 15 s into the background (12-14 BG2: its deauth at 15.9 s) and sends it
      // to the paired Apple Watch, whose joining or leaving mid-transfer stops the bean (12-14: 0 of 7 with the watch on;
      // not joinOnce 5 of 5, the watch never on it). close() removes it, forget() what a killed app left
      c.joinOnce = false
      let done = DispatchSemaphore(value: 0)
      var failure: NSError?
      NEHotspotConfigurationManager.shared.apply(c) { failure = $0 as NSError?; done.signal() }
      let timeoutS = hotspotConfig.joinTimeoutS
      guard done.wait(timeout: .now() + .seconds(timeoutS)) == .success else {
        let elapsed = BeanWifi.mono() - t0
        let isLate = elapsed >= hotspotConfig.joinLateMs
        log("bean_wifi_fail", "加入热点 \(timeoutS) s 没有结果", "warn",
            ["step": "join", "ms": BeanWifi.mono() - t1, "elapsed_ms": elapsed, "try": n + 1, "late": isLate].merging(BeanWifi.context()) { $1 })
        throw Bean.Fail("joining the hotspot: no answer in \(timeoutS) s", note: isLate ? "beanWifiJoinLate" : "beanWifiJoinTimeout")
      }
      let applied = BeanWifi.mono() - t1  // the person's answer and iOS's join: the address is waited for from here
      // alreadyAssociated (13): iOS on it already, as joined; onHotspot() below checks it is the bean's
      let ours = failure == nil || failure!.domain == NEHotspotConfigurationErrorDomain && failure!.code == NEHotspotConfigurationError.alreadyAssociated.rawValue
      if let e = failure, !ours {
        let code = NEHotspotConfigurationError(rawValue: e.code).map(BeanWifi.name) ?? "\(e.code)"
        // again would not help; 16/17 are for accessory networks (the SDK's words), not expected here: beanWifiFailed
        let last = ["userDenied", "applicationIsNotInForeground", "userUnauthorized", "systemDenied"].contains(code)
        log(last ? "bean_wifi_fail" : "bean_wifi_retry", "没加入豆子的热点（第 \(n + 1) 次）：\(code == "userDenied" ? "主人点了取消" : e.localizedDescription)（\(e.domain) \(e.code) \(code)，\(applied) ms）",
            "warn", ["step": "join", "domain": e.domain, "code": e.code, "name": code, "ms": applied, "try": n + 1].merging(BeanWifi.context()) { $1 })
        if last { throw Bean.Fail("join: \(code)", note: ["userDenied": "beanWifiDenied", "applicationIsNotInForeground": "beanWifiBackground"][code]) }
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
        continue
      }
      if let mine = onHotspot() {
        let keepMs = BeanDebug.udpKeepaliveMs
        log("bean_wifi_join", "加入了豆子的热点（第 \(n + 1) 次，iOS 答复 \(applied) ms\(failure != nil ? "，本来就连着" : "")，再 \(BeanWifi.mono() - t1 - applied) ms 手机拿到了热点的地址 \(mine)），" +
            (keepMs > 0 ? "调试接口开了 UDP 保活（每 \(keepMs) ms）" : "不发 UDP 保活") + "，屏幕\(Awake.on ? "常亮" : "没设常亮")", nil,
            ["ms": BeanWifi.mono() - t1, "apply_ms": applied, "try": n + 1, "ip": mine, "keepalive": keepMs > 0, "keepalive_ms": keepMs, "screen_on": Awake.on].merging(BeanWifi.context()) { $1 })
        if keepMs > 0 { keep() }
        joinedOnce = true
        break
      } else {
        // iOS's 「无法加入网络」: its answer came with the app leaving the front, 40–110 ms after (each such try 11-10 to
        // 11-23, no join), the phone's path not changed. Its address comes 4–5 s after a join: 10 s is enough
        let other = BeanWifi.wifiAddress() != nil
        log("bean_wifi_retry", "iOS 说加入了（\(applied) ms），之后 10 s 手机没拿到热点的地址，当前 Wi-Fi \(other ? "是别的网络" : "没有")（第 \(n + 1) 次）", "warn",
            ["step": "join_unverified", "ms": BeanWifi.mono() - t1, "apply_ms": applied, "try": n + 1, "wifi": other].merging(BeanWifi.context()) { $1 })
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
        let answered = t1 + applied - t0
        if let note = Bean.joinMissed(n, applied: applied, answered: answered, lateMs: hotspotConfig.joinLateMs) {  // iOS asked nothing, or 加入 tapped late
          let noAsk = note == "beanWifiNoAsk"
          log("bean_wifi_fail", noAsk ? "iOS \(applied) ms 就说加入了、什么也没问，手机没连上热点：再试也一样，不再试" :
              "热点开了 \(answered / 1000) s 才加入（点「加入」晚了），这个热点不再试", "warn",
              ["step": "join", "why": noAsk ? "no_ask" : "late", "ms": answered, "apply_ms": applied, "tries": n + 1].merging(BeanWifi.context()) { $1 })
          throw Bean.Fail(noAsk ? "join: iOS answered in \(applied) ms, asking nothing" : "join: answered \(answered / 1000) s after the hotspot opened", note: note)
        }
      }
    }
    guard joinedOnce else {
      log("bean_wifi_fail", "试了 4 次都没加入豆子的热点", "warn", ["step": "join", "tries": 4].merging(BeanWifi.context()) { $1 })
      throw Bean.Fail("join: not on the hotspot after 4 tries", note: "beanWifiNoJoin")
    }
    let joined = BeanWifi.mono() - t0
    var tries = 0, why = ""
    // up to 90 s: the hotspot's address coming up, and the first time iOS's local network question (21:25 11-08: three
    // tries of 15 s went while it was unanswered, most likely)
    while BeanWifi.mono() - t0 < 90_000 + joined {
      if tries > 0 && !Bean.canRetrySocket(onHotspot: { BeanWifi.wifiInterface() != nil },
                                           wait: { Thread.sleep(forTimeInterval: 0.5) }) {
        log("bean_wifi_fail", "连接失败后手机已离开录音豆热点，回蓝牙", "warn", ["step": "socket", "tries": tries])
        throw Bean.Fail("socket: hotspot lost", note: "beanWifiNoAnswer")
      }
      tries += 1
      guard BeanWifi.inFront() || FastTask.kept == .running else {  // iOS suspends the app in the background soon (FastTask: not)
        log("bean_wifi_fail", "App 进了后台，不再连豆子的 WebSocket，回蓝牙", "warn", ["step": "socket", "tries": tries - 1].merging(BeanWifi.context()) { $1 })
        throw Bean.Fail("socket: the app in the background", note: "beanWifiLeft")
      }
      onStep("socket", tries)
      do { try connect(); break } catch {
        why = "\(error)"
        log("bean_wifi_socket", "连豆子的 WebSocket 第 \(tries) 次没成：\(why)；状态 \(trail)；走 \(lastVia)", "warn",
            ["tries": tries, "error": why, "path": waitingWhy, "states": trail, "via": lastVia].merging(BeanWifi.context()) { $1 })
        if let s = seen, s != BeanWifi.pin {
          log("bean_wifi_fail", "豆子的证书不是认得的那张（\(s)）", "warn", ["step": "pin", "pin": s])
          throw Bean.Fail("certificate \(s)", note: "beanWifiNoSocket")
        }
        Thread.sleep(forTimeInterval: 0.7)
      }
    }
    guard ws != nil else {
      let vpn = BeanWifi.vpn()
      log("bean_wifi_fail", "连不上豆子的 WebSocket（\(tries) 次，\(why)）" + (vpn ? "；检测到 VPN，快传可能失败，可临时关闭" : ""), "warn",
          ["step": "socket", "tries": tries].merging(BeanWifi.context()) { $1 })
      throw Bean.Fail("socket: \(why)", note: "beanWifiNoSocket")
    }
    let ms = BeanWifi.mono() - t0 - joined
    let via = ws?.currentPath?.availableInterfaces.map { "\($0.name)(\($0.type))" }.joined(separator: ",") ?? "?"
    log("bean_wifi_socket", "连上豆子的 WebSocket（第 \(tries) 次，\(ms) ms，走 \(via)），证书指纹对上 \(seen ?? "")" + BeanDebug.socketSaid, nil,
        ["ms": ms, "tries": tries, "pin": seen ?? "", "via": via].merging(socketFields) { $1 }.merging(BeanWifi.context()) { $1 }
          .merging(Bean.Timeline.atJoin) { $1 })
  }

  /// The knobs the socket was opened with (SU-722), and the TLS it agreed on.
  @Shared private var tlsGot: [String: Any] = [:]
  private var socketFields: [String: Any] {
    BeanDebug.socketFlags.merging(["tls_version": tlsGot["version"] ?? NSNull(), "tls_cipher": tlsGot["cipher"] ?? NSNull()]) { $1 }
  }

  /// udp_keepalive_ms (SU-722): the bean's keep-alive as Android sends it (UdpKeep), over the hotspot's interface,
  /// from the join until the knob is 0 or close(). Not started: said so.
  private func keep() {
    guard let u = UdpKeep(host: BeanWifi.host, port: BeanWifi.keepPort, ifname: BeanWifi.wifiInterface(), q: q) else {
      return log("bean_wifi_keepalive", "调试接口要的 UDP 保活没开起来（errno \(errno)）", "warn", ["errno": errno])
    }
    udp = u
    u.start { BeanDebug.udpKeepaliveMs }
  }

  /// ping_ms (SU-722): a WebSocket ping every so many ms (as it is at each) while the socket is the one; its pong in
  /// the wire log as it comes (Network.framework takes it: no payload seen).
  private func pinging(_ c: NWConnection) {
    let ms = BeanDebug.pingMs
    guard ws === c, ms > 0 else { return }
    if ownFrames { c.send(content: framed(9, []), completion: .idempotent) } else {  // its pong in pumpOwn()
      let m = NWProtocolWebSocket.Metadata(opcode: .ping)
      m.setPongHandler(q) { e in if e == nil { BeanDebug.wireFrame(BeanWifi.mono(), "in", "pong", fin: nil, masked: nil, nil) } }
      c.send(content: Data(), contentContext: NWConnection.ContentContext(identifier: "ping", metadata: [m]), isComplete: true, completion: .idempotent)
      BeanDebug.wireFrame(BeanWifi.mono(), "out", "ping", fin: nil, masked: nil, [])
    }
    q.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in self?.pinging(c) }
  }

  /// wire_log (SU-722), every 100 ms while the socket is the one and the log on: what Network.framework says of the TCP
  /// over that time (its data transfer report) and the receive buffer left. No window or SO_RCVBUF: not given.
  private func sampling(_ c: NWConnection, _ had: Int64? = nil) {
    guard ws === c, BeanDebug.wireLog else { return }
    let had = had ?? bytes
    let r = c.startDataTransferReport()
    q.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
      guard let self, self.ws === c else { return }
      let got = self.bytes
      r.collect(queue: self.q) { [weak self] r in
        let a = r.aggregatePathReport
        let tcp = c.metadata(definition: NWProtocolTCP.definition) as? NWProtocolTCP.Metadata
        let u = self?.udp
        // rx_app: what the app read, as on Android; rx_stack: what Network.framework handed up meanwhile
        BeanDebug.wireTcp(BeanWifi.mono(), ["win_ms": Int64(r.duration * 1000), "rx_app": got - had, "rx_stack": Int64(a.receivedApplicationByteCount),
          "rx_tcp": Int64(a.receivedTransportByteCount), "rx_dup": Int64(a.receivedTransportDuplicateByteCount),
          "rx_ooo": Int64(a.receivedTransportOutOfOrderByteCount), "retx": Int64(a.retransmittedTransportByteCount),
          "srtt_ms": a.transportSmoothedRTT * 1000, "rcv_avail": tcp.map { Int64($0.availableReceiveBuffer) } ?? NSNull(),
          "udp_ok": u?.sent ?? NSNull(), "udp_fail": u?.failed ?? NSNull()])
      }
      self.sampling(c, got)
    }
  }

  /// The TLS asked for (the knobs) and agreed on (the connection's metadata); the ClientHello itself is not given.
  private static func tls(_ c: NWConnection) -> [String: Any] {
    var t: [String: Any] = ["min": BeanDebug.tlsMin, "max": BeanDebug.tlsMax, "ciphers": BeanDebug.tlsSuites().map { String(format: "%04x", $0.rawValue) },
                            "alpn": BeanDebug.alpn]
    if let m = c.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata {
      let s = m.securityProtocolMetadata
      t["version"] = BeanDebug.tlsName(sec_protocol_metadata_get_negotiated_tls_protocol_version(s))
      t["cipher"] = String(format: "%04x", sec_protocol_metadata_get_negotiated_tls_ciphersuite(s).rawValue)
      t["alpn_got"] = sec_protocol_metadata_get_negotiated_protocol(s).map { String(cString: $0) } ?? NSNull()
    }
    return t
  }

  /// reconnect_s (SU-722): the socket closed and a new one on the same hotspot, no join, up to 5 s; it throws if none.
  func reconnect() throws {
    let old = ws
    // its cancel puts no end in the inbox, its pump stops (pump()); what it put and was not read goes too, on q so no
    // callback of it is half way (SU-758: an answer to the new socket's ask is the new socket's)
    q.sync { ws = nil; inbox.clear() }
    old?.cancel()
    try connect(5)
    log("bean_wifi_socket", "同一个热点上新开了 WebSocket" + BeanDebug.socketSaid, nil,
        ["reconnect": true].merging(socketFields) { $1 }.merging(BeanWifi.context()) { $1 }.merging(Bean.Timeline.atJoin) { $1 })
  }

  private func connect(_ wait: Double = 15) throws {
    let tls = NWProtocolTLS.Options()
    sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { [weak self] _, trust, finish in
      let t = sec_trust_copy_ref(trust).takeRetainedValue()
      let leaf = (SecTrustCopyCertificateChain(t) as? [SecCertificate])?.first
      let pin = leaf.map { SHA256.hash(data: SecCertificateCopyData($0) as Data).map { String(format: "%02x", $0) }.joined() }
      self?.seen = pin
      finish(pin == BeanWifi.pin)
    }, q)
    let own = BeanDebug.wsImpl == "nw"  // TLS and TCP only (wifiParameters()), the WebSocket here (Ws): read once
    let p = Bean.wifiParameters(tls, webSocket: !own)
    pongByHand = BeanDebug.pong == "manual"  // each ping and its pong then in frame_log and wire_log (pump())
    let c = own ? NWConnection(host: Network.NWEndpoint.Host(BeanWifi.host), port: Network.NWEndpoint.Port(rawValue: BeanWifi.port)!, using: p)
      : NWConnection(to: .url(URL(string: "wss://\(BeanWifi.host):\(BeanWifi.port)/")!), using: p)
    let ready = DispatchSemaphore(value: 0)
    var failure: Error?
    trail = ""
    let t0 = BeanWifi.mono()
    c.stateUpdateHandler = { [weak self, weak c] s in
      if self?.ws == nil {  // each try's way, and the interfaces it was on
        self?.trail += (self?.trail.isEmpty ?? true ? "" : " → ") + "\(s) @\(BeanWifi.mono() - t0) ms"
        self?.lastVia = c?.currentPath?.availableInterfaces.map { "\($0.name)(\($0.type))" }.joined(separator: ",") ?? "?"
      }
      switch s {
      case .ready: ready.signal()
      case .failed(let e): failure = e; ready.signal(); if let c, self?.ws === c { self?.inbox.put(nil) }  // not one reconnect() let go
      case .waiting(let e):  // no route yet, or the local network question unanswered or refused: wait on
        failure = e
        self?.waitingWhy = BeanWifi.why(c?.currentPath)
        // once up, the socket's path gone (iOS off the hotspot?): units stop, the loop's idle check ends it
        if self?.ws === c { self?.log("bean_wifi_socket", "豆子的 WebSocket 没了路：\(e)（\(BeanWifi.why(c?.currentPath))）", "warn", ["state": "waiting", "error": "\(e)"]) }
      case .cancelled: if let c, self?.ws === c { self?.inbox.put(nil) }
      default: break
      }
    }
    c.start(queue: q)
    guard ready.wait(timeout: .now() + wait) == .success, failure == nil || c.state == .ready else {
      c.stateUpdateHandler = nil
      c.cancel()
      throw failure ?? Bean.Fail("no answer in \(Int(wait)) s")
    }
    var rest: [UInt8] = []
    if own {
      do { rest = try handshake(c, wait) } catch { c.stateUpdateHandler = nil; c.cancel(); throw error }
    }
    ownFrames = own
    ws = c
    tlsGot = BeanWifi.tls(c)
    BeanDebug.wireTls(BeanWifi.mono(), tlsGot)
    if own { q.async { self.pumpOwn(c, Ws.Reader(), rest) } } else { pump(c) }
    sampling(c)
    pinging(c)
  }

  /// ws_impl nw: the opening handshake on `c` (Ws.request), its answer within `wait` s; what came after it (frames).
  private func handshake(_ c: NWConnection, _ wait: Double) throws -> [UInt8] {
    let key = Ws.key(), until = Date().addingTimeInterval(wait)
    try write(c, Data(Ws.request(key, BeanWifi.host, BeanWifi.port)))
    var got: [UInt8] = []
    while true {
      let came = DispatchSemaphore(value: 0)
      var data: Data?, failure: NWError?, closed = false
      c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data = $0; closed = $2; failure = $3; came.signal() }
      guard came.wait(timeout: .now() + max(0, until.timeIntervalSinceNow)) == .success else {
        throw Bean.Fail("WebSocket handshake: no answer in \(Int(wait)) s")
      }
      if let failure { throw failure }
      got += data.map { [UInt8]($0) } ?? []
      if let rest = try Ws.answer(got, key: key) { return rest }
      if closed { throw Bean.Fail("WebSocket handshake: closed after \(got.count) B") }
    }
  }

  /// The phone's address on the hotspot (its DHCP gives 192.168.43.x), within 10 s of iOS's answer; nil: iOS said joined
  /// and is not. No entitlement needed, unlike NEHotspotNetwork.fetchCurrent. Waiting longer does not help: 11-10 the
  /// phone stayed on the Wi-Fi before for all of 20 s, as for 8 s twice on 11-08/09; the second try asks nothing
  private func onHotspot() -> String? {
    for _ in 0..<20 {
      if let a = BeanWifi.wifiAddress(), a.hasPrefix("192.168.43.") { return a }
      Thread.sleep(forTimeInterval: 0.5)
    }
    return nil
  }

  /// The interface with the hotspot's address (192.168.43.x), if any: what the keep-alive is bound to.
  static func wifiInterface() -> String? { ipv4s().first { $0.1.hasPrefix("192.168.43.") }?.0 }

  /// The IPv4 address of a Wi-Fi interface (en*), if any.
  static func wifiAddress() -> String? {
    let found = ipv4s().map(\.1)
    return found.first { $0.hasPrefix("192.168.43.") } ?? found.first
  }

  /// Each Wi-Fi interface (en*) and its IPv4 address.
  private static func ipv4s() -> [(String, String)] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return [] }
    defer { freeifaddrs(list) }
    var found: [(String, String)] = []
    for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
      let name = String(cString: p.pointee.ifa_name)
      guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), name.hasPrefix("en") else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 { found.append((name, String(cString: host))) }
    }
    return found
  }

  /// A VPN up (its tunnel among the system's scoped proxies: utun/ipsec/ppp/tap/tun), and the app in front or not.
  static func vpn() -> Bool {
    let scoped = (CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any])?["__SCOPED__"] as? [String: Any] ?? [:]
    return scoped.keys.contains { k in ["utun", "ipsec", "ppp", "tap", "tun"].contains { k.hasPrefix($0) } }
  }

  /// VPN, the app in front, the phone locked (protected data gone: a passcode set, some seconds after the lock).
  static func context() -> [String: Any] {
    let main = { ["front": Recorder.foregroundApp, "locked": !UIApplication.shared.isProtectedDataAvailable] }
    return ["vpn": vpn()].merging(Thread.isMainThread ? main() : DispatchQueue.main.sync(execute: main)) { $1 }
  }

  /// Not in the background (active or inactive): what iOS asks of a hotspot join.
  static func inFront() -> Bool {
    let state = { UIApplication.shared.applicationState != .background }
    return Thread.isMainThread ? state() : DispatchQueue.main.sync(execute: state)
  }

  static func name(_ e: NEHotspotConfigurationError) -> String {
    switch e {
    case .invalid: "invalid"
    case .invalidSSID: "invalidSSID"
    case .invalidWPAPassphrase: "invalidWPAPassphrase"
    case .invalidWEPPassphrase: "invalidWEPPassphrase"
    case .invalidEAPSettings: "invalidEAPSettings"
    case .invalidHS20Settings: "invalidHS20Settings"
    case .invalidHS20DomainName: "invalidHS20DomainName"
    case .userDenied: "userDenied"
    case .internal: "internal"
    case .pending: "pending"
    case .systemConfiguration: "systemConfiguration"
    case .unknown: "unknown"
    case .joinOnceNotSupported: "joinOnceNotSupported"
    case .alreadyAssociated: "alreadyAssociated"
    case .applicationIsNotInForeground: "applicationIsNotInForeground"
    case .invalidSSIDPrefix: "invalidSSIDPrefix"
    case .userUnauthorized: "userUnauthorized"
    case .systemDenied: "systemDenied"
    @unknown default: "\(e.rawValue)"
    }
  }

  static func why(_ p: Network.NWPath?) -> String {
    guard let p else { return "none" }
    let reason: String
    switch p.unsatisfiedReason {
    case .notAvailable: reason = ""
    case .cellularDenied: reason = "cellularDenied"
    case .wifiDenied: reason = "wifiDenied"
    case .localNetworkDenied: reason = "localNetworkDenied"
    default: reason = "other"
    }
    return "\(p.status)" + (reason.isEmpty ? "" : " \(reason)")
  }

  /// The phone's default route while on the hotspot (which has no internet); uploads wait meanwhile (UploadPath)
  private func watch() {
    let m = NWPathMonitor()
    m.pathUpdateHandler = { [weak self] p in
      let kinds = [NWInterface.InterfaceType.wifi, .cellular, .wiredEthernet, .other].filter(p.usesInterfaceType).map { "\($0)" }
      let all = p.availableInterfaces.map { "\($0.type)" }
      self?.log("bean_wifi_path", "手机网络：\(p.status)，默认走 \(kinds.joined(separator: "+"))，可用 \(all.joined(separator: ","))" +
                (p.isExpensive ? "（计流量）" : ""), nil, ["status": "\(p.status)", "uses": kinds, "available": all, "expensive": p.isExpensive])
    }
    m.start(queue: q)
    monitor = m
    UploadPath.device = device
  }

  /// The socket's state and path, the phone's Wi-Fi address (still the hotspot's 192.168.43.x?), what came, and
  /// keepalive false (no UDP keep-alive since 12-10, an A/B test of iOS stops; before, its state) and the screen kept on or
  /// not, and context() (in front, locked): for the log of a read that stopped (BeanSync.wifiLoop()).
  func state() -> [String: Any] {
    let s = { (c: NWConnection?) in c.map { "\($0.state)" } ?? "none" }
    let u = udp
    return ["socket": s(ws), "socket_path": BeanWifi.why(ws?.currentPath), "keepalive": u?.on == true && BeanDebug.udpKeepaliveMs > 0,
            "keepalive_sent": u?.sent ?? 0, "keepalive_failed": u?.failed ?? 0, "screen_on": Awake.on,
            "ip": BeanWifi.wifiAddress() ?? "", "bytes": bytes].merging(BeanWifi.context()) { $1 }
  }

  /// Each message as it comes: binary frames, or frames as hex text (OK, ACK and the like are not).
  private func pump(_ c: NWConnection) {
    c.receiveMessage { [weak self] data, context, _, error in
      guard let self, self.ws === c else { return }  // a socket close() closed: nothing of it any more
      if error != nil { self.inbox.put(nil); return }
      let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
      if let op = meta?.opcode, BeanDebug.frameLog || BeanDebug.wireLog || self.pongByHand {  // no copy of each message otherwise
        let b = data.map { [UInt8]($0) } ?? []
        BeanDebug.frame(BeanWifi.mono(), "in", BeanWifi.opName(op), b)
        BeanDebug.wireFrame(BeanWifi.mono(), "in", BeanWifi.opName(op), fin: nil, masked: nil, b)  // a message: its frames not given
        if op == .ping && self.pongByHand {
          let ctx = NWConnection.ContentContext(identifier: "pong", metadata: [NWProtocolWebSocket.Metadata(opcode: .pong)])
          c.send(content: data ?? Data(), contentContext: ctx, isComplete: true, completion: .idempotent)
          BeanDebug.frame(BeanWifi.mono(), "out", "pong", b)
          BeanDebug.wireFrame(BeanWifi.mono(), "out", "pong", fin: nil, masked: nil, b)
        }
      }
      if let data {
        self.bytes += Int64(data.count)
        switch meta?.opcode {
        case .binary: self.inbox.put([UInt8](data))
        case .text: if let b = BeanWifi.unhex(String(decoding: data, as: UTF8.self)) { self.inbox.put(b) }
        case .close: self.inbox.put(nil); return
        default: break
        }
      }
      // max_kbps, read_gap_ms (SU-722): the next message asked for later, so the socket fills and TCP slows the bean
      // down; after a data message only, as on Android
      if meta?.opcode == .binary || meta?.opcode == .text { self.paced(c, Int64(data?.count ?? 0)) { self.pump(c) } } else { self.pump(c) }
    }
  }

  /// ws_impl nw: the bytes as they come, read_chunk at most a read (`first`: those come with the handshake's answer),
  /// into frames (Ws.Reader), each in the wire log with its FIN and mask; pings answered at once, as Android does
  /// (pong: either); each message into the inbox as pump() puts it and paced after it as there (Ws.each), the next read
  /// after the last's pace; the bean's close or a bad frame ends the socket (end()).
  private func pumpOwn(_ c: NWConnection, _ r: Ws.Reader, _ first: [UInt8]? = nil) {
    let got = { [weak self] (b: [UInt8], eof: Bool) in
      guard let self, self.ws === c else { return }
      let t = self.took(c, r, b)
      Ws.each(t.messages, put: { self.put(c, $0) }, pace: { self.paced(c, Int64($0.data.count), $1) }) {
        guard self.ws === c else { return }
        if let code = t.end { self.end(c, code) } else if eof { self.inbox.put(nil) } else { self.pumpOwn(c, r) }
      }
    }
    if let first { return got(first, false) }
    c.receive(minimumIncompleteLength: 1, maximumLength: BeanDebug.readChunk) { [weak self] data, _, eof, error in
      if error != nil { if let self, self.ws === c { self.inbox.put(nil) }; return }
      got(data.map { [UInt8]($0) } ?? [], eof)
    }
  }

  /// The frames whole in `b` with what came before, each in the logs (those before a bad one too); pings answered.
  /// The data messages among them, and the close code to end with: the bean's close, its code back; a bad frame, 1002.
  private func took(_ c: NWConnection, _ r: Ws.Reader, _ b: [UInt8]) -> (messages: [(op: UInt8, data: [UInt8])], end: [UInt8]?) {
    let t = r.take(b), ms = BeanWifi.mono()
    for f in t.frames {
      BeanDebug.wireFrame(ms, "in", Ws.opName(f.op), fin: f.fin, masked: f.masked, f.data)
      if f.op >= 8 { BeanDebug.frame(ms, "in", Ws.opName(f.op), f.data) }  // a message's in put(), once whole
    }
    if let bad = t.bad {
      log("bean_wifi_socket", "豆子发来的 WebSocket 帧不对：\(bad)，断开", "warn", ["error": bad])
      return (t.messages, [0x03, 0xEA])
    }
    for p in t.pings {
      c.send(content: framed(10, p), completion: .idempotent)
      BeanDebug.frame(ms, "out", "pong", p)
    }
    return (t.messages, t.close.map { Array($0.prefix(2)) })
  }

  /// A message of the socket's into the inbox, as pump() puts it (binary, or 09 FF frames as hex text).
  private func put(_ c: NWConnection, _ m: (op: UInt8, data: [UInt8])) {
    guard ws === c else { return }
    BeanDebug.frame(BeanWifi.mono(), "in", Ws.opName(m.op), m.data)
    bytes += Int64(m.data.count)
    if m.op == 2 { inbox.put(m.data) } else if let u = BeanWifi.unhex(String(decoding: m.data, as: UTF8.self)) { inbox.put(u) }
  }

  /// ws_impl nw: the socket ended here, as Android closes it: a close frame back with `code`, then cancelled; let go
  /// first, so nothing else goes on it (no ping, no FINISH) and the session sees it gone.
  private func end(_ c: NWConnection, _ code: [UInt8]) {
    guard ws === c else { return }
    ws = nil
    inbox.put(nil)
    c.send(content: framed(8, code), completion: .contentProcessed { _ in c.cancel() })
  }

  /// ws_impl nw: the phone's message as its frames' bytes (Ws.frames: frame_max; each masked as `mask` says), each frame
  /// in the wire log.
  private func framed(_ op: UInt8, _ data: [UInt8]) -> Data {
    Ws.frames(op, data, max: BeanDebug.frameMax).reduce(into: Data()) { out, f in
      BeanDebug.wireFrame(BeanWifi.mono(), "out", Ws.opName(f.op), fin: f.fin, masked: true, f.data)
      out.append(contentsOf: Ws.encode(f, BeanDebug.maskKey()))
    }
  }

  /// The next read after a message of `size` bytes, once max_kbps's pace allows it: a piece at a time, each asking
  /// BeanDebug.hold() anew (the knob changed or the interface closed: at once).
  private func paced(_ c: NWConnection, _ size: Int64, _ next: @escaping () -> Void) {
    let elapsed = BeanWifi.mono() - readAt
    let hold = max(BeanDebug.hold(size, elapsed), Int64(hotspotConfig.packetGapMs) - elapsed)
    guard hold > 0, ws === c else { readAt = BeanWifi.mono(); return next() }
    q.asyncAfter(deadline: .now() + .milliseconds(Int(min(hold, BeanDebug.holdPiece)))) { self.paced(c, size, next) }
  }

  static func opName(_ op: NWProtocolWebSocket.Opcode) -> String {
    switch op {
    case .binary: return "binary"
    case .text: return "text"
    case .ping: return "ping"
    case .pong: return "pong"
    case .close: return "close"
    case .cont: return "cont"
    @unknown default: return "other"
    }
  }

  static func unhex(_ s: String) -> [UInt8]? {
    let c = Array(s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().utf8)
    guard c.count >= 20, c.count % 2 == 0, c.starts(with: Array("09ff".utf8)) else { return nil }
    var out: [UInt8] = []
    out.reserveCapacity(c.count / 2)
    for i in stride(from: 0, to: c.count, by: 2) {
      guard let b = UInt8(String(decoding: c[i..<(i + 2)], as: UTF8.self), radix: 16) else { return nil }
      out.append(b)
    }
    return out
  }

  /// A frame BeanSync made, as hex text (the bean ignores binary requests).
  func send(_ frame: [UInt8]) throws { try text(Bean.hex(frame)) }

  private func text(_ s: String) throws {
    guard let c = ws else { throw BeanSync.Gone("Wi-Fi socket closed") }
    let b = Array(s.utf8)
    BeanDebug.frame(BeanWifi.mono(), "out", "text", b)
    if ownFrames { return try write(c, framed(1, b)) }
    BeanDebug.wireFrame(BeanWifi.mono(), "out", "text", fin: nil, masked: nil, b)
    try write(c, Data(b), NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]))
  }

  /// `d` sent on `c` (`ctx`: a WebSocket message's; none: bytes on the TLS stream), once Network.framework took it.
  private func write(_ c: NWConnection, _ d: Data, _ ctx: NWConnection.ContentContext = .defaultMessage) throws {
    let sent = DispatchSemaphore(value: 0)
    var failure: Error?
    c.send(content: d, contentContext: ctx, isComplete: true, completion: .contentProcessed { failure = $0; sent.signal() })
    guard sent.wait(timeout: .now() + 10) == .success else { throw Bean.Fail("Wi-Fi send: no answer in 10 s") }
    if let failure { throw BeanSync.Gone("Wi-Fi send: \(failure)") }
  }

  func receive(_ ms: Int64) throws -> [UInt8]? {
    guard let m = inbox.poll(Double(ms) / 1000) else { return nil }
    guard let b = m else { inbox.put(nil); throw BeanSync.Gone("Wi-Fi socket closed") }
    return b
  }

  private let closeLock = NSLock()
  private var closed = false

  /// FINISH (the SDK's goodbye), the socket closed and the hotspot forgotten: iOS goes back to the Wi-Fi it had.
  /// Idempotent and safe to invoke off the main thread without duplicating hotspot removal or logs.
  func close() {
    closeLock.lock()
    if closed { closeLock.unlock(); return }
    closed = true
    closeLock.unlock()
    try? text("FINISH")
    ws?.cancel(); ws = nil
    udp?.stop(); udp = nil
    NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
    monitor?.cancel(); monitor = nil
    if UploadPath.device == device { UploadPath.device = nil }
    let listed = DispatchSemaphore(value: 0)
    var still: Bool?
    NEHotspotConfigurationManager.shared.getConfiguredSSIDs { still = $0.contains(self.ssid); listed.signal() }
    _ = listed.wait(timeout: .now() + 5)
    log("bean_wifi_leave", "离开豆子的热点（收到 \(bytes / 1024) KB）：配置" + (still == nil ? "查不到" : still! ? "还在" : "已移除"),
        still == true ? "warn" : nil, ["bytes": bytes, "configured": still ?? NSNull()])
  }
}

extension BeanWifi {
  /// Hotspots of the bean this app added and did not remove (killed on one: not joinOnce, iOS keeps it), all but `ssid`
  static func forget(but ssid: String) {
    let listed = DispatchSemaphore(value: 0)
    var ssids: [String] = []
    NEHotspotConfigurationManager.shared.getConfiguredSSIDs { ssids = $0; listed.signal() }
    _ = listed.wait(timeout: .now() + 5)
    for s in ssids where s.hasPrefix("LR-") && s != ssid { NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: s) }
  }
}

/// SU-722: the fast transfer from the tap to its end (BeanSync.wifiStep, its hotspots anew included) as one iOS 26
/// continued-processing task, so iOS keeps the app running in the background for all of it (12-14 P2: 140 s, L2: 4.6
/// min locked), its progress on the Lock Screen, where the person can stop it. Begun at the tap (the app in front: iOS
/// starts it then or not at all, strategy fail); ended 20 s after the transfer (P1: at once, iOS suspended the app
/// before BLE was asked for, the bean's hotspot on and nothing recorded for 4.7 min), at once after a skip. A new task
/// each tap, id.<launch ms>-<tap> (Info.plist's id.*), the last one's completed (SU-859, FastLedger). Below iOS 26 nothing:
/// BeanSync.awayMs.
enum FastTask {
  private static let lock = NSLock()
  private static let ledger = FastLedger<AnyObject>()  // its BGContinuedProcessingTask
  private static var device = "", onStop: () -> Void = {}
  private static var id: String { (Bundle.main.bundleIdentifier ?? "alldayrec") + ".wifi" }  // Info.plist BGTaskSchedulerPermittedIdentifiers: id.*, a suffix a tap
  private static let title = "Wi-Fi 快传"
  // the process's, in each id: taps count from 1 again after a relaunch, a request iOS may keep of the last one aside (SU-866)
  private static let launchMs = Int64(Date().timeIntervalSince1970 * 1000)

  static var kept: BeanSync.Kept { lock.lock(); defer { lock.unlock() }; return ledger.kept }

  private static func mono() -> Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }

  private static func log(_ text: String, _ level: String? = nil, _ fields: [String: Any] = [:]) {
    lock.lock(); let d = device; lock.unlock()  // never called holding it
    Ble.log("bean bean_wifi_task: \(text)"); DeviceLog.app(d, "bean_wifi_task", text, level: level, fields: fields)
  }

  /// `stopped`: iOS ended it (the person, or resources) mid-transfer
  static func begin(_ device: String, stopped: @escaping () -> Void) {
    lock.lock(); self.device = device; onStop = stopped; lock.unlock()
    guard #available(iOS 26.0, *) else { return log("iOS 26 以下没有持续后台任务：App 进了后台快传最多再走 \(BeanSync.awayMs / 1000) s") }
    lock.lock(); let (n, old) = ledger.begin(); lock.unlock()
    if let old = old as? BGContinuedProcessingTask {  // the ledger holds the task of the tap before only (begin())
      old.setTaskCompleted(success: true); log("上一次快传（第 \(n - 1) 次）的持续后台任务先结束，这次（第 \(n) 次）另提交一个", nil, ["old_tap": n - 1, "tap": n])
    }
    let tid = "\(id).\(launchMs)-\(n)"  // one segment after id. (Info.plist's id.*)
    let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: tid, using: nil) { t in
      guard let t = t as? BGContinuedProcessingTask else { return }
      t.progress.totalUnitCount = 1000
      t.expirationHandler = { expired(t) }
      lock.lock(); let on = ledger.launched(t, n, mono()); lock.unlock()
      if on { log("持续后台任务开始运行", nil, ["tap": n]) } else { t.setTaskCompleted(success: true); log("快传在持续后台任务开始前就结束了", nil, ["tap": n]) }
    }
    guard ok else { return log("持续后台任务注册失败（Info.plist 没有这个标识？）", "warn", ["id": tid]) }
    let r = BGContinuedProcessingTaskRequest(identifier: tid, title: title, subtitle: "正在从录音豆取音频")
    r.strategy = .fail  // now or not at all: the app is in front only now
    do {
      try BGTaskScheduler.shared.submit(r)
      log("提交了持续后台任务", nil, ["id": tid])
    } catch {
      log("持续后台任务提交失败：\(error)；App 进了后台快传最多再走 \(BeanSync.awayMs / 1000) s", "warn", ["id": tid, "error": "\(error)"])
    }
  }

  @available(iOS 26.0, *)
  private static func expired(_ t: BGContinuedProcessingTask) {
    lock.lock(); let f = ledger.expired(t, mono()); let s = onStop; lock.unlock()
    // the background time (BeanLink.wentBack()) before completing: iOS may suspend the app at once, the hotspot kept
    if f != nil { s() }
    t.setTaskCompleted(success: false)
    guard let f else { return }
    log("系统停了持续后台任务（锁屏上取消，或资源紧张）：快传按 App 进了后台结束，回蓝牙", "warn", f.merging(BeanWifi.context()) { $1 })
  }

  static func progress(_ doneKb: Int64, _ totalKb: Int64) {
    guard #available(iOS 26.0, *) else { return }
    lock.lock(); let t = ledger.task as? BGContinuedProcessingTask, c = ledger.progress(doneKb, totalKb, mono()); lock.unlock()
    guard let t, let c else { return }
    t.progress.completedUnitCount = c
    t.updateTitle(title, subtitle: String(format: "已取 %.1f / %.1f MB", Double(doneKb) / 1024, Double(totalKb) / 1024))
  }

  static func end(early: Bool) {
    guard #available(iOS 26.0, *) else { return }
    lock.lock(); let (n, t) = ledger.end(early: early); lock.unlock()
    guard let t = t as? BGContinuedProcessingTask else { return }
    if early { t.setTaskCompleted(success: true); return log("快传没开始（跳过）：持续后台任务马上结束", nil, ["tap": n]) }
    t.progress.completedUnitCount = t.progress.totalUnitCount
    t.updateTitle(title, subtitle: "快传结束")
    DispatchQueue.global().asyncAfter(deadline: .now() + 20) {  // a tap meanwhile completes it (begin())
      lock.lock(); let t = ledger.graceOver(n) as? BGContinuedProcessingTask; lock.unlock()
      if let t { t.setTaskCompleted(success: true); log("持续后台任务结束", nil, ["tap": n]) }
    }
  }
}

/// While a fast transfer is on (`device` set) uploads wait (Uploader): the hotspot has no internet, and 11-09 with a VPN
/// on the phone's route went back and forth between Wi-Fi and cellular and uploads failed (-1005); the queue goes after.
enum UploadPath {
  @Shared static var device: String?
}
