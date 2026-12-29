// The Feishu recorder bean (Anker soundcore D3200, firmware 4.92) on iOS: port of the Android app's Bean.kt, its BLE
// protocol as bytes in and bytes out (no CoreBluetooth here: BeanLink.swift carries the bytes, app/ios/BeanCheck runs
// BeanSync against a fake bean). Ported from ws/soundcore (0BSD, Will Smidlein) and Eliqi797/open-feishu-recording-bean
// (MIT, Copyright (c) 2026 Eliqi797); see THIRD_PARTY_NOTICES.md. Not affiliated with Anker or Feishu.
// Foundation, CryptoKit (P-256, HMAC) and CommonCrypto (AES-CTR): system frameworks, no dependency.
import CommonCrypto
import CryptoKit
import Foundation
import Network
import Security

enum Bean {
  static let service = "020cf5da-0000-1000-8000-00805f9b34fb"
  static let write = "00007777-0000-1000-8000-00805f9b34fb"
  static let notify = "00008888-0000-1000-8000-00805f9b34fb"
  static let unit = 166        // a transport unit: seq u32 LE, flags, 160 B of encrypted Opus, a pad byte
  static let frameMs: Int64 = 20  // the Opus packet in a unit: 20 ms of 16 kHz stereo, 160 B (64 kbps CBR)
  static let pieceUnits = 3000  // a backlog piece: 60 s
  static let maxSeq: Int64 = 429_496_729  // seq × 10 still fits the counter's 32 bits

  /// The commands a bean is sent: its info (01/01), its clock (01/A6), the key exchange (2E/01), its files (1A/0E), a
  /// file's audio (1A/07); a delete (1A/10, DELETE) only of a file the server has whole (delete()); and the start of a
  /// recording (18/82 01, START: start()), never its stop (00: only an agent's ask, BeanDebug) or pause (02); its Wi-Fi hotspot on (1A/05) and off (1A/02)
  /// for the fast transfer (BeanSync.wifi()). Nothing that binds or unbinds (0B/xx), resets, updates firmware (FF/xx, and
  /// never the OTA service) or reads device logs.
  static let sends: Set<Int> = [0x0101, 0x01A6, 0x2E01, 0x1A0E, 0x1A07, 0x1A05, 0x1A02]
  static let deleteCmd = 0x1A10
  static let startCmd = 0x1882

  /// `note`: the device page's code for it when it ends a fast transfer (BeanSync.wifiNote)
  struct Fail: Error, CustomStringConvertible {
    let description: String, note: String?
    init(_ s: String, note: String? = nil) { description = s; self.note = note }
  }
  /// wifiLoop()'s ends that, nothing read, the device page says (BeanSync.wifiNote)
  static let wifiEnds = ["豆子没回音": "beanWifiNoAnswer", "豆子开始录音，回蓝牙": "beanWifiRecording",
                         "豆子一直忙（code 4）": "beanWifiBusy", "30 s 没收到单元": "beanWifiNoUnits", "App 进了后台": "beanWifiLeft"]

  static func isBean(_ name: String?) -> Bool { name?.range(of: "^D3200-[0-9A-F]{4}$", options: .regularExpression) != nil }

  /// A bean's name from its advertisement's manufacturer data (iOS gives company id and payload as one buffer, as the
  /// SDK reads them; the bean's MAC first): the address it advertises from changes, its MAC does not.
  static func name(_ mfr: [UInt8]) -> String? { mfr.count < 6 ? nil : String(format: "D3200-%02X%02X", mfr[4], mfr[5]) }

  /// The advertisement's flags byte (bit 7: bound to a Feishu account), -1 without one.
  static func flags(_ mfr: [UInt8]) -> Int { mfr.count > 6 ? Int(mfr[6]) : -1 }

  //
  // Frames: phone to bean 08 EE 00 00 00 type id len16 payload sum8, bean to phone 09 FF 00 00 status type id len16
  // payload sum8; len counts the whole frame, sum8 every byte before it
  //

  struct Frame {
    let type: Int, id: Int, status: Int, payload: [UInt8]
    var cmd: Int { type << 8 | id }
    /// Answered as done: status 1 (device commands), else its low nibble 1.
    var ok: Bool { type == 0x01 ? status == 1 : status & 0x0F == 1 }
  }

  static func frame(_ type: Int, _ id: Int, _ payload: [UInt8] = []) throws -> [UInt8] {
    guard sends.contains(type << 8 | id) else { throw Fail(String(format: "%02X/%02X is never sent to a bean", type, id)) }
    return build(type, id, payload)
  }

  private static func build(_ type: Int, _ id: Int, _ payload: [UInt8]) -> [UInt8] {
    let n = payload.count + 10
    let head: [UInt8] = [0x08, 0xEE, 0, 0, 0, UInt8(truncatingIfNeeded: type), UInt8(truncatingIfNeeded: id),
                         UInt8(truncatingIfNeeded: n), UInt8(truncatingIfNeeded: n >> 8)]
    let b = head + payload
    return b + [sum(b, 0, b.count)]
  }

  /// A frame on its way to the radio is one of `sends`, the delete of a file in `confirmed`, or the start: checked again
  /// right before the write (BeanSync.send, BeanLink.write).
  /// `wifi`: over the hotspot's WebSocket, where Feishu's SDK also sends a file's 1A/0A answered (01) and ends a 1A/07
  /// with 0x1B, no sum (wifiTransfer, wifiDone): those two there only, never over BLE.
  /// `stop`: the debug interface's stop of a recording (BeanSync.debug(), SU-710) may go now, 18/82 00 then too.
  static func allowed(_ f: [UInt8], _ confirmed: Set<Int64> = [], wifi: Bool = false, stop: Bool = false, pause: Bool = false) -> Bool {
    guard f.count >= 10, f[0] == 0x08, f[1] == 0xEE else { return false }
    let c = Int(f[5]) << 8 | Int(f[6])
    let ok = sends.contains(c) || c == deleteCmd && f.count == 14 && confirmed.contains(u32(f, 9)) || c == startCmd && f.count == 11 && f[9] == 1
      || wifi && c == 0x1A0A && f.count == 11 && f[9] == 1 || stop && c == startCmd && f.count == 11 && f[9] == 0
      || pause && c == startCmd && f.count == 11 && f[9] == 2  // the person's 暂停 (BeanSync.pause(), SU-776)
    let tail = f[f.count - 1] == sum(f, 0, f.count - 1) || wifi && c == 0x1A07 && f.count == 18 && f[17] == 0x1B
    return ok && u16(f, 7) == f.count && tail
  }

  private static func sum(_ b: [UInt8], _ from: Int, _ to: Int) -> UInt8 { b[from..<to].reduce(0, &+) }

  static func info() -> [UInt8] { build(0x01, 0x01, []) }
  /// The bean's clock: unix seconds and the time zone's hours; its file ids are its clock as each file began.
  static func clock(_ unixS: Int64, _ tzHours: Int) -> [UInt8] { build(0x01, 0xA6, le32(unixS) + [UInt8(truncatingIfNeeded: tzHours)]) }
  static func hello(_ publicKey: [UInt8]) -> [UInt8] { build(0x2E, 0x01, publicKey) }
  static func list(_ page: Int) -> [UInt8] { build(0x1A, 0x0E, u16le(page)) }
  /// A file's audio from `offset` bytes on (whole units); realtime: the file being recorded, as it is.
  static func transfer(_ file: Int64, _ offset: Int64, _ realtime: Bool) -> [UInt8] {
    build(0x1A, 0x07, le32(offset) + le32(file) + [realtime ? 1 : 0])
  }
  /// Over the hotspot's WebSocket (ws/soundcore wifi.rs): a file's audio from `offset` bytes on, no realtime flag, its
  /// last byte 0x1B where the sum would be (Feishu's SDK, ws/soundcore's wifi_file_header, Eliqi797).
  static func wifiTransfer(_ file: Int64, _ offset: Int64) -> [UInt8] {
    var b = build(0x1A, 0x07, le32(offset) + le32(file))
    b[b.count - 1] = 0x1B
    return b
  }
  /// The parameters of the WebSocket to the bean (BeanWifi.connect()), `tls` carrying the pin's check: as ever while
  /// every knob of the debug interface is as by default (SU-722: the TCP's options, the TLS offered, the pongs).
  /// `webSocket`: Network.framework's WebSocket on top (false: ws_impl nw, the app's), as the caller read the knob once.
  static func wifiParameters(_ tls: NWProtocolTLS.Options, webSocket: Bool = BeanDebug.wsImpl != "nw") -> NWParameters {
    let o = tls.securityProtocolOptions
    if let v = BeanDebug.tlsVersion(BeanDebug.tlsMin) { sec_protocol_options_set_min_tls_protocol_version(o, v) }
    if let v = BeanDebug.tlsVersion(BeanDebug.tlsMax) { sec_protocol_options_set_max_tls_protocol_version(o, v) }
    for s in BeanDebug.tlsSuites() { sec_protocol_options_append_tls_ciphersuite(o, s) }
    if BeanDebug.alpn != "default" { sec_protocol_options_add_tls_application_protocol(o, BeanDebug.alpn) }
    let p: NWParameters
    if BeanDebug.ecn && BeanDebug.ackStretch && !BeanDebug.nodelay { p = NWParameters(tls: tls) } else {
      let tcp = NWProtocolTCP.Options()
      tcp.disableECN = !BeanDebug.ecn
      tcp.disableAckStretching = !BeanDebug.ackStretch
      tcp.noDelay = BeanDebug.nodelay
      p = NWParameters(tls: tls, tcp: tcp)
    }
    p.requiredInterfaceType = .wifi  // the hotspot, never the cellular route
    p.prohibitedInterfaceTypes = [.other]  // nor a VPN's tunnel (Shadowrocket on the owner's iPhone)
    if webSocket { p.defaultProtocolStack.applicationProtocols.insert(wifiWebSocket(), at: 0) }  // nw: Ws, by the app
    return p
  }
  /// wifiParameters()'s WebSocket (apart: NWParameters gives back a copy of it that reads as new).
  static func wifiWebSocket() -> NWProtocolWebSocket.Options {
    let w = NWProtocolWebSocket.Options()
    w.autoReplyPing = BeanDebug.pong != "manual"
    w.maximumMessageSize = 4 << 20
    w.setAdditionalHeaders([("User-Agent", "okhttp/3.12.13.18")])  // the SDK's, as the bean knows it
    return w
  }
  /// Once joined, retry a failed socket only while the hotspot route is still available.
  /// Give the interface three seconds to recover from a transient address change.
  static func canRetrySocket(onHotspot: () -> Bool, wait: () -> Void) -> Bool {
    if onHotspot() { return true }
    for _ in 0..<6 {
      wait()
      if onHotspot() { return true }
    }
    return false
  }

  /// A file's 1A/0A answered, over the hotspot's WebSocket only (Feishu's SDK: on a file read whole, 600 ms before the next).
  static func wifiDone() -> [UInt8] { build(0x1A, 0x0A, [1]) }
  /// The hotspot on, by a name it has not had (a repeated one gets an empty answer and no hotspot): its answer is its
  /// address, IPv4 reversed and the port LE; off.
  static func wifiOn(_ ssid: String, _ password: String) -> [UInt8] {
    let s = [UInt8](ssid.utf8), p = [UInt8](password.utf8)
    return build(0x1A, 0x05, [UInt8(s.count)] + s + [UInt8(p.count)] + p)
  }
  static func wifiOff() -> [UInt8] { build(0x1A, 0x02, []) }
  /// A 1A/05 answer's address, a.b.c.d:port; nil: no hotspot.
  static func endpoint(_ p: [UInt8]) -> String? { p.count < 6 ? nil : "\(p[3]).\(p[2]).\(p[1]).\(p[0]):\(u16(p, 4))" }
  /// A try iOS said joined and the phone not on the hotspot (BeanWifi.open()): `n` the try (0: the one iOS asks the
  /// person of), `applied` ms iOS took, `answered` ms from the hotspot up to its answer. 11-10 to 11-23 iPhone: iOS took
  /// 3.1 s or more each try, but 7-15 ms asking nothing at 11-11 16:36, 16:38 (Wi-Fi on, on another network; why not
  /// known): beanWifiNoAsk, no more tries. Every
  /// join begun by 27 s went, none of 13 begun after 40 s (the person's 加入 at 52-114 s: 11-19 23:50, 11-23 22:29,
  /// 22:33): the first answer 30 s on is beanWifiJoinLate, a new hotspot (BeanSync.wifi()). nil: the next try (11-11
  /// 14:10, 加入 at 6 s, tries 3-4 past 30 s only by the waits between: 4 tries, beanWifiNoJoin).
  static func joinMissed(_ n: Int, applied: Int64, answered: Int64) -> String? {
    if applied < 1000 { return "beanWifiNoAsk" }
    return n == 0 && answered >= 30_000 ? "beanWifiJoinLate" : nil
  }
  /// The bean's BLE while a fast transfer is on (BeanLink: from the hotspot asked for to the transfer's end, `step`
  /// BeanSync.wifiStep's; nil: none on): a disconnect, an advertisement seen, a connect. What to log of it (bean_wifi_ble),
  /// at once, as it comes; nil off Wi-Fi, where BLE's own logs say it.
  static func wifiBle(_ event: String, _ error: Error?, step: String?) -> (String, [String: Any])? {
    guard let step else { return nil }
    let e = error as NSError?
    let what = ["disconnect": "快传期间豆子的蓝牙断开", "discover": "快传期间扫到了豆子的广播", "connect": "快传期间豆子的蓝牙又连上"][event] ?? event
    let why = e.map { "：\($0.localizedDescription)（\($0.domain) \($0.code)）" } ?? (event == "disconnect" ? "（没有错误码：手机这边断开）" : "")
    return (what + why + "（快传在 \(step)）", ["event": event, "step": step, "domain": e?.domain ?? NSNull(), "code": e?.code ?? NSNull(),
                                           "error": e?.localizedDescription ?? NSNull()])
  }
  /// Deletes a file on the bean: only one in `confirmed`, the files the server has whole (BeanSync.deletable).
  static func delete(_ file: Int64, _ confirmed: Set<Int64>) throws -> [UInt8] {
    guard confirmed.contains(file) else { throw Fail("file \(file) is not whole on the server: never deleted") }
    return build(0x1A, 0x10, le32(file))
  }
  /// Starts recording, as a press of the button does when the bean is idle, but silently (10-25: no vibration).
  static func startFrame() -> [UInt8] { build(0x18, 0x82, [1]) }
  /// Stops recording (18/82 00): only an agent's ask through the debug interface (BeanSync.debug()), never the sync's own.
  static func stopFrame() -> [UInt8] { build(0x18, 0x82, [0]) }
  /// Pauses recording (18/82 02), as the button does: only the person's 暂停 (BeanSync.pause()); startFrame() goes on.
  static func pauseFrame() -> [UInt8] { build(0x18, 0x82, [2]) }

  /// Frames out of notifications: one may span several, junk before one is skipped, as is a frame whose sum is off.
  final class Reader {
    private var buf: [UInt8] = []
    func push(_ b: [UInt8]) -> [Frame] {
      buf += b
      var out: [Frame] = []
      var i = 0
      while buf.count - i >= 10 {
        let n = u16(buf, i + 7)
        if buf[i] != 0x09 || buf[i + 1] != 0xFF || buf[i + 2] != 0 || buf[i + 3] != 0 || n < 10 { i += 1; continue }
        if buf.count - i < n { break }
        if sum(buf, i, i + n - 1) != buf[i + n - 1] { i += 1; continue }
        out.append(Frame(type: Int(buf[i + 5]), id: Int(buf[i + 6]), status: Int(buf[i + 4]), payload: Array(buf[(i + 9)..<(i + n - 1)])))
        i += n
      }
      buf = Array(buf[i...])
      return out
    }
  }

  //
  // Keys: P-256 ECDH, the session key by HKDF-SHA256 (salt and info 01 02 03), each file's key wrapped in it (AES-CTR)
  //

  static func keys() -> P256.KeyAgreement.PrivateKey { P256.KeyAgreement.PrivateKey() }

  /// An uncompressed P-256 point: 04, X, Y.
  static func pub(_ k: P256.KeyAgreement.PrivateKey) -> [UInt8] { [UInt8](k.publicKey.x963Representation) }

  static func shared(_ mine: P256.KeyAgreement.PrivateKey, _ theirs: [UInt8]) throws -> [UInt8] {
    guard theirs.count >= 65, theirs[0] == 4 else { throw Fail("not a P-256 point") }
    let p = try P256.KeyAgreement.PublicKey(x963Representation: theirs[0..<65])
    return try mine.sharedSecretFromKeyAgreement(with: p).withUnsafeBytes { [UInt8]($0) }
  }

  /// The session key from the bean's answer to hello: its public key (65 B) and the secret it got (32 B), ours too.
  static func session(_ mine: P256.KeyAgreement.PrivateKey, _ reply: [UInt8]) throws -> [UInt8] {
    guard reply.count >= 97 else { throw Fail("key exchange answer of \(reply.count) B") }
    let s = try shared(mine, reply)
    guard s == Array(reply[65..<97]) else { throw Fail("the bean's shared secret is not ours") }
    return hkdf(s)
  }

  static func hkdf(_ shared: [UInt8]) -> [UInt8] { hmac(hmac([1, 2, 3], shared), [1, 2, 3, 1]) }
  private static func hmac(_ key: [UInt8], _ v: [UInt8]) -> [UInt8] {
    [UInt8](HMAC<SHA256>.authenticationCode(for: v, using: SymmetricKey(data: key)))
  }

  /// AES-CTR, the counter the whole 16-byte block, big-endian (Java's AES/CTR/NoPadding).
  static func ctr(_ key: [UInt8], _ iv: [UInt8], _ b: [UInt8]) throws -> [UInt8] {
    var c: CCCryptorRef?
    guard CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                  iv, key, key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &c) == kCCSuccess, let c else {
      throw Fail("AES-CTR with a \(key.count) B key")
    }
    defer { CCCryptorRelease(c) }
    var out = [UInt8](repeating: 0, count: b.count + 16)
    var n = 0, m = 0
    guard CCCryptorUpdate(c, b, b.count, &out, out.count, &n) == kCCSuccess,
          CCCryptorFinal(c, &out[n], out.count - n, &m) == kCCSuccess else { throw Fail("AES-CTR failed") }
    return Array(out[0..<(n + m)])
  }

  private static let magic = [UInt8]("soundcored3200".utf8)

  /// A file's audio key: unwrapped with the session key, behind a fixed text.
  static func fileKey(_ session: [UInt8], _ sessionNonce: [UInt8], _ wrapped: [UInt8]) throws -> [UInt8] {
    let k = try ctr(session, sessionNonce, wrapped)
    guard k.count == magic.count + 32, Array(k[0..<magic.count]) == magic else { throw Fail("the file key does not unwrap") }
    return Array(k[magic.count...])
  }

  /// A unit's counter: the file's nonce (12 B), then seq × 10 (each unit is ten AES blocks).
  static func iv(_ nonce: [UInt8], _ seq: Int64) throws -> [UInt8] {
    guard (0...maxSeq).contains(seq) else { throw Fail("unit \(seq) out of range") }
    let c = UInt32(truncatingIfNeeded: seq * 10)
    let counter: [UInt8] = [UInt8(c >> 24), UInt8(c >> 16 & 255), UInt8(c >> 8 & 255), UInt8(c & 255)]
    return Array((nonce + [UInt8](repeating: 0, count: 12)).prefix(12)) + counter
  }

  //
  // What the bean says
  //

  /// A 1A/07 answer: the file, its bytes (0xFFFFFFFF: still recording), its nonce, its key (none when code is not 0:
  /// 1 no such file, 2 the bean could not read it, 3 nothing left from that offset).
  struct Header { let file: Int64, size: Int64, nonce: [UInt8], code: Int, key: [UInt8]? }

  static func header(_ session: [UInt8], _ p: [UInt8]) throws -> Header {
    guard p.count >= 87 else { throw Fail("file header of \(p.count) B") }
    let code = Int(p[86])
    let key = code == 0 || code == 255 ? try fileKey(session, Array(p[70..<86]), Array(p[24..<70])) : nil
    return Header(file: u32(p, 0), size: u32(p, 4), nonce: Array(p[8..<24]), code: code == 255 ? 0 : code, key: key)
  }

  /// flags: 0x01 a double-tap mark, 0x02 the file's first unit, 0x04 its last.
  struct Slice { let seq: Int64, flags: Int, data: [UInt8] }

  static func slices(_ p: [UInt8]) throws -> [Slice] {
    guard p.count % unit == 0 else { throw Fail("audio of \(p.count) B is not whole units") }
    return stride(from: 0, to: p.count, by: unit).map { Slice(seq: u32(p, $0), flags: Int(p[$0 + 4]), data: Array(p[($0 + 5)..<($0 + 165)])) }
  }

  static func opus(_ key: [UInt8], _ nonce: [UInt8], _ s: Slice) throws -> [UInt8] { try ctr(key, iv(nonce, s.seq), s.data) }

  /// 01/01: battery (a level 0-9, or a percent above), charging, firmware, card, the case, recording now.
  static func info(_ p: [UInt8]) throws -> [String: Any] {
    guard p.count >= 45 else { throw Fail("device info of \(p.count) B") }
    return ["model": "D3200", "battery": pct(p[1]), "charge": p[2] == 1 ? "charging" : "battery", "fw": ascii(p, 3, 8),
            "total_kb": u32(p, 24), "free_kb": u32(p, 28), "case_battery": pct(p[38]), "case_charging": p[32] == 1,
            "recording": p.count > 50 && p[50] == 1]
  }

  static func serial(_ p: [UInt8]) -> String { ascii(p, 8, 24).lowercased() }
  static func pct(_ b: UInt8) -> Int { b <= 9 ? (Int(b) + 1) * 10 : min(Int(b), 100) }
  private static func ascii(_ p: [UInt8], _ from: Int, _ to: Int) -> String {
    String(decoding: p[from..<to], as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\u{0} "))
  }

  /// The bean's hotspots and BLE sessions since recording (the bean link) started (stopping the recording and starting it
  /// again clears them), the round before's end, and the phone's heat and low power mode (BeanIo.heat(): iOS's names,
  /// nominal to critical; Android's differ) (SU-722): for /state (BeanSync.snap()), bean_wifi_hotspot and each socket's
  /// bean_wifi_socket (`atJoin`), to see where a run of stopped reads began. Monotonic ms are BeanIo.bootNow()'s, on while
  /// the phone sleeps (as Android's elapsedRealtime()). The bean's own uptime is in none of 01/01's named fields nor its
  /// pushes; its bytes 56-57 and from 62 on nobody upstream has named: the debug server shows the latest 01/01 (`infoRaw`).
  struct Timeline {
    var bleSessions = 0, bleAt: Int64 = 0  // sessions; the latest's start (ble_ms runs on after the bean drops BLE for its hotspot)
    var opens = 0, on = false, unclosed = false  // unclosed: opened again with no close seen (1A/02 unanswered): no gap
    var openedAt: Int64?, closedAt: Int64?, closedMono: Int64?  // wall clock, and the close's monotonic
    var gapMs: Int64?  // the latest open after the close before it
    var lastEnd: String?, lastWhy: String?  // the round before's: all, part, fail; and why it ended
    var infoRaw: String?, infoAt: Int64?  // the debug server's only (never a log's): the latest 01/01 payload, and when
    /// The fields as they were when the socket's hotspot was joined (BeanWifi's bean_wifi_socket).
    @Shared static var atJoin: [String: Any] = [:]

    mutating func connected(_ mono: Int64) { bleSessions += 1; bleAt = mono }
    mutating func opened(_ mono: Int64, _ wall: Int64) {
      unclosed = on; gapMs = on ? nil : closedMono.map { mono - $0 }; opens += 1; on = true; openedAt = wall
    }
    /// The phone left it or the bean said it off (1A/02): the first of them, once an open.
    mutating func closed(_ mono: Int64, _ wall: Int64) {
      guard on else { return }
      on = false; closedMono = mono; closedAt = wall
    }
    mutating func ended(_ end: String, _ why: String) { lastEnd = end; lastWhy = why }
    /// `phone`: BeanIo.heat(), its thermal and low_power taken (null without them).
    func fields(_ mono: Int64, _ phone: [String: Any]) -> [String: Any] {
      ["ble_sessions": bleSessions, "ble_ms": bleSessions > 0 ? mono - bleAt : NSNull(), "hotspot_opens": opens, "hotspot_on": on,
       "hotspot_opened_at": openedAt ?? NSNull(), "hotspot_closed_at": closedAt ?? NSNull(), "hotspot_gap_ms": gapMs ?? NSNull(),
       "hotspot_unclosed": unclosed,
       "last_read": lastEnd ?? NSNull(), "last_read_why": lastWhy ?? NSNull(),
       "thermal": phone["thermal"] ?? NSNull(), "low_power": phone["low_power"] ?? NSNull()]
    }
  }

  /// 1A/0E, a page of the bean's files: (id, ms) each, and the file being recorded (0: none).
  struct Listing { var files: [(id: Int64, ms: Int64)], open: Int64 }

  static func listing(_ p: [UInt8]) throws -> Listing {
    if p.isEmpty { return Listing(files: [], open: 0) }
    guard p.count >= 2 else { throw Fail("file list of \(p.count) B") }
    let n = u16(p, 0)
    guard p.count >= 2 + n * 8 + 4 else { throw Fail("file list of \(p.count) B for \(n) files") }
    return Listing(files: (0..<n).map { (id: u32(p, 2 + $0 * 8), ms: u32(p, 6 + $0 * 8)) }, open: u32(p, 2 + n * 8))
  }

  static func u32(_ b: [UInt8], _ i: Int) -> Int64 { Int64(b[i]) | Int64(b[i + 1]) << 8 | Int64(b[i + 2]) << 16 | Int64(b[i + 3]) << 24 }
  static func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
  /// Hex text as bytes (a request sent over Wi-Fi); empty where it is not hex.
  static func unhex(_ m: [UInt8]) -> [UInt8] {
    guard m.count % 2 == 0 else { return [] }
    var out: [UInt8] = []
    for i in stride(from: 0, to: m.count, by: 2) {
      guard let b = UInt8(String(decoding: m[i..<(i + 2)], as: UTF8.self), radix: 16) else { return [] }
      out.append(b)
    }
    return out
  }
  /// The bean frames a WebSocket message holds, for the frame log (BeanDebug.frame): the first one's command (1A08), and
  /// the first and last units of those with audio (1A08, 1A12); nil where there are none.
  static func peek(_ m: [UInt8]) -> (cmd: String?, first: Int64?, last: Int64?) {
    var i = 0, cmd: String?, first: Int64?, last: Int64?
    while m.count - i >= 10, m[i] == 0x09 && m[i + 1] == 0xFF || m[i] == 0x08 && m[i + 1] == 0xEE {
      let n = u16(m, i + 7), c = String(format: "%02X%02X", m[i + 5], m[i + 6])
      guard n >= 10, i + n <= m.count else { break }
      if cmd == nil { cmd = c }
      if (c == "1A08" || c == "1A12") && n - 10 >= unit && (n - 10) % unit == 0 {
        if first == nil { first = u32(m, i + 9) }
        last = u32(m, i + n - 1 - unit)
      }
      i += n
    }
    return (cmd, first, last)
  }
  static func le32(_ v: Int64) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
  static func u16le(_ v: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8)] }
  static func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
}

/// ws_impl nw (SU-722): the WebSocket (RFC 6455) done here over NWConnection's TLS and TCP, as Android's BeanWifi.kt
/// does it (handshake, frames, the same headers): each frame's FIN and mask then seen, and what the phone sends set
/// by the knobs (BeanDebug.mask, frameMax).
enum Ws {
  static let maxMessage = 4 << 20  // as Network.framework's maximumMessageSize, and Android's MAX
  static let headMax = 8192  // the handshake's answer's head, at most (as Android's)
  struct Frame: Equatable {
    let fin: Bool, op: UInt8, data: [UInt8], masked: Bool
  }
  struct Bad: Error, CustomStringConvertible { let description: String }

  static func key() -> String { Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString() }
  static func accept(_ key: String) -> String {
    Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
  }
  /// The client's opening handshake, as Android's (okhttp's User-Agent, as the bean knows it).
  static func request(_ key: String, _ host: String, _ port: UInt16) -> [UInt8] {
    Array(("GET / HTTP/1.1\r\nHost: \(host):\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\n" +
      "Sec-WebSocket-Version: 13\r\nUser-Agent: okhttp/3.12.13.18\r\n\r\n").utf8)
  }
  /// The answer to request(`key`) in `b`, the bytes come so far: nil while its head is not all in; else what came after
  /// it (frames already). Throws if not 101 or its accept is not the key's.
  static func answer(_ b: [UInt8], key: String) throws -> [UInt8]? {
    let end: [UInt8] = [13, 10, 13, 10], room = b.prefix(headMax)  // never more searched, however much came
    guard let at = room.indices.dropLast(3).first(where: { room[$0..<($0 + 4)].elementsEqual(end) }) else {
      if b.count >= headMax { throw Bad(description: "WebSocket handshake: no end in 8 KB") }
      return nil
    }
    let lines = String(decoding: b[..<at], as: UTF8.self).components(separatedBy: "\r\n")
    guard lines[0].split(separator: " ").dropFirst().first == "101" else { throw Bad(description: "WebSocket handshake: \(lines[0])") }
    let got = lines.first { $0.lowercased().hasPrefix("sec-websocket-accept:") }.map { $0.dropFirst(21).trimmingCharacters(in: .whitespaces) }
    guard got == accept(key) else { throw Bad(description: "WebSocket handshake: accept \(got ?? "none")") }
    return Array(b[(at + 4)...])
  }

  /// The phone's message `data` as frames of opcode `op`: one, or (a data message over `max` bytes, max > 0) frames of at
  /// most `max`, the first `op`, the rest continuations, FIN on the last; masked, as a client's are (encode()).
  static func frames(_ op: UInt8, _ data: [UInt8], max: Int = 0) -> [Frame] {
    let size = max > 0 && op < 8 ? max : Swift.max(data.count, 1)
    let parts = stride(from: 0, to: Swift.max(data.count, 1), by: size).map { Array(data[$0..<Swift.min($0 + size, data.count)]) }
    return parts.enumerated().map { i, d in Frame(fin: i == parts.count - 1, op: i == 0 ? op : 0, data: d, masked: true) }
  }
  /// A frame's bytes, masked with `key` (nil: unmasked).
  static func encode(_ f: Frame, _ key: [UInt8]?) -> [UInt8] {
    let m: UInt8 = key == nil ? 0 : 0x80, n = f.data.count
    let len: [UInt8] = n < 126 ? [m | UInt8(n)] : n < 65536 ? [m | 126, UInt8(n >> 8), UInt8(n & 255)]
      : [m | 127] + (0..<8).map { UInt8(truncatingIfNeeded: UInt64(n) >> (56 - 8 * $0)) }
    let body = key.map { k in f.data.enumerated().map { $1 ^ k[$0 & 3] } } ?? f.data
    return [(f.fin ? 0x80 : 0) | f.op] + len + (key ?? []) + body
  }

  /// The frames in the bytes as they come, a frame cut at any point kept for the next read; then each data frame into
  /// its message (message()). Throws on what Android's readFrame/pump end the socket on.
  final class Reader {
    private var buf: [UInt8] = [], at = 0
    private var type: UInt8 = 0, message: [UInt8] = []  // the message under way's; 0 between messages

    func feed(_ b: [UInt8]) throws -> [Frame] {
      add(b)
      var out: [Frame] = []
      while let f = try next() { out.append(f) }
      return out
    }
    private func add(_ b: [UInt8]) {
      if at > 0 && at * 2 >= buf.count { buf.removeFirst(at); at = 0 }  // what was read gone, now and then
      buf += b
    }
    private func next() throws -> Frame? {
      let left = buf.count - at
      guard left >= 2 else { return nil }
      let b0 = buf[at], b1 = buf[at + 1]
      var head = 2, n = UInt64(b1 & 0x7F)
      if n == 126 {
        guard left >= 4 else { return nil }
        n = UInt64(buf[at + 2]) << 8 | UInt64(buf[at + 3]); head = 4
      } else if n == 127 {
        guard left >= 10 else { return nil }
        n = buf[(at + 2)..<(at + 10)].reduce(0) { $0 << 8 | UInt64($1) }; head = 10
      }
      guard n <= UInt64(Ws.maxMessage) else { throw Bad(description: "a frame of \(n) B (head \(Bean.hex(Array(buf[at..<(at + head)]))))") }
      let masked = b1 & 0x80 != 0
      let start = at + head + (masked ? 4 : 0)
      guard buf.count - start >= Int(n) else { return nil }
      var d = Array(buf[start..<(start + Int(n))])
      if masked { let k = Array(buf[(at + head)..<(at + head + 4)]); for i in d.indices { d[i] ^= k[i & 3] } }
      at = start + Int(n)
      return Frame(fin: b0 & 0x80 != 0, op: b0 & 0x0F, data: d, masked: masked)
    }
    /// What the bean's bytes `b` come to with those before: each frame whole (for the logs), the data messages whole,
    /// a ping's payload to answer with a pong, its close frame's payload if it closed (nothing read after it), and what
    /// was bad if something was (the frames before it, and a bad one read whole, still in `frames`; nothing after).
    struct Took {
      var frames: [Frame] = [], messages: [(op: UInt8, data: [UInt8])] = [], pings: [[UInt8]] = []
      var close: [UInt8]?, bad: String?
    }
    func take(_ b: [UInt8]) -> Took {
      var t = Took()
      add(b)
      do {
        while let f = try next() {
          t.frames.append(f)
          switch f.op {
          case 8: t.close = f.data; return t
          case 9: t.pings.append(f.data)
          case 0, 1, 2: if let m = try message(f) { t.messages.append(m) }
          default: break  // a pong, or an opcode of none
          }
        }
      } catch { t.bad = "\(error)" }
      return t
    }
    /// A data frame (0, 1, 2) added to its message: the message's opcode and bytes once its last frame came, else nil.
    func message(_ f: Frame) throws -> (op: UInt8, data: [UInt8])? {
      if f.op != 0 { type = f.op; message = [] } else if type == 0 { throw Bad(description: "a continuation of no message") }
      message += f.data
      if message.count > Ws.maxMessage { throw Bad(description: "a message over 4 MB") }
      guard f.fin else { return nil }
      defer { type = 0; message = [] }
      return (type, message)
    }
  }

  /// The messages one read brought, one at a time: each handed on (`put`), then the pace for it (`pace`, which calls
  /// back once it has passed, at once or later), and after the last's `next` (the next read): a hold per message, as
  /// Network.framework's path and Android have, not one per read.
  static func each<T>(_ items: [T], from i: Int = 0, put: @escaping (T) -> Void, pace: @escaping (T, @escaping () -> Void) -> Void,
                      next: @escaping () -> Void) {
    var i = i
    while i < items.count {
      put(items[i])
      var now = true, passed = false
      let at = i
      pace(items[i]) { if now { passed = true } else { each(items, from: at + 1, put: put, pace: pace, next: next) } }
      now = false
      guard passed else { return }  // later: its callback goes on from the next
      i += 1  // at once: on here, no deeper stack for each of many small messages
    }
    next()
  }

  static func opName(_ op: UInt8) -> String {
    [0: "cont", 1: "text", 2: "binary", 8: "close", 9: "ping", 10: "pong"][op] ?? "other"
  }
}

/// udp_keepalive_ms (SU-722): the keep-alive Android sends the bean, from an unconnected UDP socket as Android's
/// DatagramSocket is: the bean answers it with ICMP port unreachable, which ends nothing here (a connected socket,
/// NWConnection's, would fail its next sends). Bound to the interface `ifname` (the hotspot's) when given. Each send
/// counted, sent or failed, for the wire log and BeanWifi.state().
final class UdpKeep {
  static let hello = Array("soundcore-keep-alive-unicast".utf8)  // Android's
  @Shared private(set) var sent = 0
  @Shared private(set) var failed = 0
  @Shared private(set) var lastError: Int32 = 0
  @Shared private var fd: Int32 = -1
  private var to = sockaddr_in()
  private let q: DispatchQueue

  init?(host: String, port: UInt16, ifname: String?, q: DispatchQueue) {
    self.q = q
    to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    to.sin_family = sa_family_t(AF_INET)
    to.sin_port = port.bigEndian
    guard inet_pton(AF_INET, host, &to.sin_addr) == 1 else { return nil }
    let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard s >= 0 else { return nil }
    if let ifname {
      var i = if_nametoindex(ifname)
      if i == 0 || setsockopt(s, IPPROTO_IP, IP_BOUND_IF, &i, socklen_t(MemoryLayout<UInt32>.size)) != 0 { close(s); return nil }
    }
    fd = s
  }

  /// Sending, every `ms()` ms (asked at each), until that is 0 or stop().
  var on: Bool { fd >= 0 }

  func start(_ ms: @escaping () -> Int) {
    let s = fd
    guard s >= 0 else { return }
    let n = withUnsafePointer(to: &to) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(s, UdpKeep.hello, UdpKeep.hello.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    if n == UdpKeep.hello.count { sent += 1 } else { failed += 1; lastError = errno }
    let every = ms()
    guard every > 0 else { return stop() }
    q.asyncAfter(deadline: .now() + .milliseconds(every)) { [weak self] in
      guard let self, self.fd == s else { return }
      self.start(ms)
    }
  }

  func stop() {
    let s = fd
    fd = -1
    if s >= 0 { q.async { close(s) } }  // after a send under way on q
  }
}

/// The app's debug interface (SU-710, app/lib/debug_server.dart): what an agent on a computer asks of the bean's session
/// (a read from a unit of a file, the recording on or off, a delete: BeanSync.debug(); the fast transfer stopped) and
/// the knobs it turns, from the main thread; the session's thread takes them. All of it while the interface is open:
/// reset() when it closes, so nothing of it outlives the debugging.
enum BeanDebug {
  private static let lock = NSLock()
  private static var asks: [[String: Any]] = []
  @Shared static var on = false  // BeanSync.snap() keeps `snapshot` for /state while it is
  @Shared static var snapshot: [String: Any] = [:]
  @Shared static var stopWifi = false  // the fast transfer under way ends (wifiLoop())
  @Shared static var stallMs: Int64 = 10_000  // over Wi-Fi no unit this long after some came: the read stopped (wifiLoop())
  @Shared static var reopens = BeanSync.reopens  // new hotspots after such stops since the tap
  @Shared static var autoStart = true  // the bean started when nobody stopped it (BeanSync.start())
  @Shared static var maxKbps = 0  // over Wi-Fi the socket read no faster than this, KB/s as bean_wifi_progress says; 0: as it comes
  @Shared static var reasks = 0  // a debug read stalled over Wi-Fi: asked again on the same socket from the next unit, this often
  // SU-722, iOS's TCP to the bean (BeanWifi.connect()): ECN asked for in its SYN, ACKs stretched over several segments
  @Shared static var ecn = true
  @Shared static var ackStretch = true
  /// Over Wi-Fi no unit this long (0: never; none yet or none since a new socket: 8 s at least): the socket closed and a
  /// new one on the same hotspot, from the next unit, up to `reconnects` times a hotspot; before reasks and the stall
  /// (wifiLoop()), so only below stall_s. On by default (SU-758): any read, not only the debug interface's
  @Shared static var reconnectMs: Int64 = 3000
  @Shared static var reconnects = 3
  @Shared static var frameLog = false  // each WebSocket frame kept (frame()), the latest frameCap; pings answered by hand
  static let frameCap = 5000
  private static var frames: [[String: Any]] = [], dropped = 0
  /// The bean's files left on it, whatever the server has (prune(): each said once, in `keptSaid`), so a test reads one
  /// again and again; /bean/delete still deletes.
  @Shared static var keepFiles = false
  private static var keptSaid: Set<Int64> = []
  // SU-722, what the phone sends the bean and how it reads (Bean.wifiParameters(), BeanWifi): each as ever unless set
  @Shared static var nodelay = false  // the TCP's Nagle off
  @Shared static var tlsMin = "default"  // 1.2 or 1.3, or iOS's own
  @Shared static var tlsMax = "default"
  @Shared static var tlsCiphers: [String] = []  // IANA codes, 4 hex digits, in the order offered; none: iOS's own
  @Shared static var alpn = "default"  // or http/1.1, offered in the ClientHello
  @Shared static var udpKeepaliveMs = 0  // UDP to the bean's port 32003 every so many ms from the join, as Android does; 0: none, as ever
  @Shared static var pingMs = 0  // a WebSocket ping from the phone every so many ms; 0: none, as ever
  @Shared static var pong = "auto"  // the bean's pings answered by Network.framework, or by the app (manual): only then seen
  @Shared static var readGapMs = 0  // the next socket read at least this long after the one before (hold())
  // ws_impl nw: the WebSocket done by the app (Ws) over NWConnection's TLS and TCP, as Android does; the three below
  // only then (Network.framework's own frames otherwise)
  @Shared static var wsImpl = "default"  // or nw
  @Shared static var readChunk = 65536  // the most bytes one socket read takes
  @Shared static var mask = "random"  // each frame the phone sends masked with a new random key, or this one (8 hex digits)
  @Shared static var frameMax = 0  // a message the phone sends split into frames of at most this many bytes; 0: one frame
  /// The wire log (GET /bean/wire, as Android's): each WebSocket frame's head, the TLS asked for and agreed, the TCP
  /// every 100 ms; the latest wireCap, emptied as a /bean/read begins.
  @Shared static var wireLog = false
  static let wireCap = 20_000, wireHead = 32, wireDrop = 2000
  static let tlsKeys = ["min", "max", "ciphers", "alpn", "version", "cipher", "alpn_got"]
  static let tcpKeys = ["win_ms", "rx_app", "rx_stack", "rx_tcp", "rx_dup", "rx_ooo", "retx", "srtt_ms", "rcv_avail", "rcvbuf", "udp_ok", "udp_fail"]
  private static var wire: [[String: Any]] = [], wireDropped = 0

  static func ask(_ a: [String: Any]) { lock.lock(); asks.append(a); lock.unlock() }
  static func peek() -> [String: Any]? { lock.lock(); defer { lock.unlock() }; return asks.first }
  static func pop() { lock.lock(); if !asks.isEmpty { asks.removeFirst() }; lock.unlock() }
  static var queued: Int { lock.lock(); defer { lock.unlock() }; return asks.count }
  static var flags: [String: Any] {
    ["stall_s": stallMs / 1000, "reopens": reopens, "auto_start": autoStart, "max_kbps": maxKbps, "reasks": reasks,
     "ecn": ecn, "ack_stretch": ackStretch, "reconnect_s": reconnectMs / 1000, "reconnects": reconnects, "frame_log": frameLog,
     "keep_files": keepFiles,
     "nodelay": nodelay, "tls_min": tlsMin, "tls_max": tlsMax, "tls_ciphers": tlsCiphers, "alpn": alpn,
     "udp_keepalive_ms": udpKeepaliveMs, "ping_ms": pingMs, "pong": pong, "read_gap_ms": readGapMs, "wire_log": wireLog,
     "ws_impl": wsImpl, "read_chunk": readChunk, "mask": mask, "frame_max": frameMax]
  }
  /// What a socket was opened with (bean_wifi_socket): each knob it reads, as it was.
  static var socketFlags: [String: Any] {
    ["ecn": ecn, "ack_stretch": ackStretch, "nodelay": nodelay, "tls_min": tlsMin, "tls_max": tlsMax, "tls_ciphers": tlsCiphers,
     "alpn": alpn, "udp_keepalive_ms": udpKeepaliveMs, "ping_ms": pingMs, "pong": pong, "read_gap_ms": readGapMs,
     "max_kbps": maxKbps, "frame_log": frameLog, "wire_log": wireLog, "ws_impl": wsImpl, "read_chunk": readChunk, "mask": mask,
     "frame_max": frameMax]
  }
  /// Those of socketFlags not as by default, for the log's text: empty when none.
  static var socketSaid: String {
    let d: [String: Any] = ["ecn": true, "ack_stretch": true, "nodelay": false, "tls_min": "default", "tls_max": "default", "tls_ciphers": [String](),
                            "alpn": "default", "udp_keepalive_ms": 0, "ping_ms": 0, "pong": "auto", "read_gap_ms": 0, "max_kbps": 0,
                            "frame_log": false, "wire_log": false, "ws_impl": "default", "read_chunk": 65536, "mask": "random",
                            "frame_max": 0]
    let s = socketFlags
    let set = s.keys.sorted().filter { "\(s[$0]!)" != "\(d[$0]!)" }.map { "\($0)=\(s[$0]!)" }
    return set.isEmpty ? "" : "；调试接口：" + set.joined(separator: " ")
  }
  /// What /flags sets (debug_server.dart says which and their ranges): the knobs as they are now.
  static func set(_ f: [String: Any]) -> [String: Any] {
    if let v = f["stall_s"] as? Int { stallMs = Int64(max(1, v)) * 1000 }
    if let v = f["reopens"] as? Int { reopens = max(0, v) }
    if let v = f["auto_start"] as? Bool { autoStart = v }
    if let v = f["max_kbps"] as? Int { maxKbps = max(0, v) }
    if let v = f["reasks"] as? Int { reasks = max(0, v) }
    if let v = f["ecn"] as? Bool { ecn = v }
    if let v = f["ack_stretch"] as? Bool { ackStretch = v }
    if let v = f["reconnect_s"] as? Int { reconnectMs = Int64(max(0, v)) * 1000 }
    if let v = f["reconnects"] as? Int { reconnects = max(0, v) }
    if let v = f["frame_log"] as? Bool { if v && !frameLog { clearFrames() }; frameLog = v }
    if let v = f["keep_files"] as? Bool { keepFiles = v }
    if let v = f["nodelay"] as? Bool { nodelay = v }
    if let v = f["tls_min"] as? String { tlsMin = v }
    if let v = f["tls_max"] as? String { tlsMax = v }
    if let v = f["tls_ciphers"] as? [String] { tlsCiphers = v.map { $0.lowercased() } }
    if let v = f["alpn"] as? String { alpn = v }
    if let v = f["udp_keepalive_ms"] as? Int { udpKeepaliveMs = max(0, v) }
    if let v = f["ping_ms"] as? Int { pingMs = max(0, v) }
    if let v = f["pong"] as? String { pong = v }
    if let v = f["read_gap_ms"] as? Int { readGapMs = max(0, v) }
    if let v = f["wire_log"] as? Bool { if v && !wireLog { clearWire() }; wireLog = v }
    if let v = f["ws_impl"] as? String { wsImpl = v }
    if let v = f["read_chunk"] as? Int { readChunk = max(1, v) }
    if let v = f["mask"] as? String { mask = v.lowercased() }
    if let v = f["frame_max"] as? Int { frameMax = max(0, v) }
    return flags
  }
  /// A WebSocket frame (`ms`: monotonic, `dir`: in or out, `op`: binary, text, ping, pong, close) while frame_log is on:
  /// its length, and the bean frames in it (Bean.peek). The oldest goes once there are frameCap.
  static func frame(_ ms: Int64, _ dir: String, _ op: String, _ m: [UInt8]) {
    guard frameLog else { return }
    let p = Bean.peek(op == "text" ? Bean.unhex(m) : m)
    let f: [String: Any] = ["ms": ms, "dir": dir, "op": op, "len": m.count, "cmd": p.cmd ?? NSNull(),
                            "first": p.first ?? NSNull(), "last": p.last ?? NSNull()]
    lock.lock(); frames.append(f)
    if frames.count > frameCap { frames.removeFirst(); dropped += 1 }
    lock.unlock()
  }
  /// The frames kept so far gone: frame_log turned on, a debug read begun (BeanSync.debug()), so none of before mixes in.
  static func clearFrames() { lock.lock(); frames = []; dropped = 0; lock.unlock() }
  /// Whether file `id`, left on the bean by keep_files, is said for the first time since the interface opened.
  static func firstKept(_ id: Int64) -> Bool { lock.lock(); defer { lock.unlock() }; return keptSaid.insert(id).inserted }
  /// A WebSocket frame for the wire log: its opcode, FIN and mask bit (nil: Network.framework does not say), its length
  /// (nil: not known) and its first wireHead bytes as hex, unmasked.
  static func wireFrame(_ ms: Int64, _ dir: String, _ op: String, fin: Bool?, masked: Bool?, _ m: [UInt8]?) {
    guard wireLog else { return }
    wired(["t": "frame", "ms": ms, "dir": dir, "op": op, "fin": fin ?? NSNull(), "masked": masked ?? NSNull(),
           "len": m?.count ?? NSNull(), "head": m.map { Bean.hex(Array($0.prefix(wireHead))) } ?? NSNull()])
  }
  /// The TLS a socket asked for and agreed on (tlsKeys; null: not known).
  static func wireTls(_ ms: Int64, _ got: [String: Any]) { wired(keyed("tls", ms, tlsKeys, got)) }
  /// The TCP over the last win_ms (tcpKeys; null: not known).
  static func wireTcp(_ ms: Int64, _ got: [String: Any]) { wired(keyed("tcp", ms, tcpKeys, got)) }
  private static func keyed(_ t: String, _ ms: Int64, _ keys: [String], _ got: [String: Any]) -> [String: Any] {
    keys.reduce(into: ["t": t, "ms": ms]) { $0[$1] = got[$1] ?? NSNull() }
  }
  private static func wired(_ e: [String: Any]) {
    guard wireLog else { return }
    lock.lock(); wire.append(e)
    if wire.count > wireCap { wire.removeFirst(wireDrop); wireDropped += wireDrop }  // a tenth at once: no shifting each time
    lock.unlock()
  }
  /// GET /bean/wire: the events kept, oldest first, and how many went for room.
  static var wireKept: [String: Any] { lock.lock(); defer { lock.unlock() }; return ["platform": "ios", "events": wire, "dropped": wireDropped] }
  /// The wire log emptied: a debug read begun (BeanSync.debug()), so none of before mixes in.
  static func clearWire() { lock.lock(); wire = []; wireDropped = 0; lock.unlock() }
  /// "1.2" and the like as iOS's; nil: its own (default) or none such.
  static func tlsVersion(_ s: String) -> tls_protocol_version_t? {
    ["1.2": .TLSv12, "1.3": .TLSv13][s]
  }
  static func tlsName(_ v: tls_protocol_version_t) -> String {
    [tls_protocol_version_t.TLSv12: "1.2", .TLSv13: "1.3"][v] ?? String(format: "%04x", v.rawValue)
  }
  /// tls_ciphers as iOS's type, in order. iOS says nothing of a code it lacks (whether it still offers it: a capture of
  /// the ClientHello says); the suite agreed is in the wire log.
  static func tlsSuites() -> [tls_ciphersuite_t] { tlsCiphers.compactMap { UInt16($0, radix: 16).flatMap(tls_ciphersuite_t.init(rawValue:)) } }
  /// GET /bean/frames: those kept, oldest first, and how many went for room.
  static var framesKept: [String: Any] { lock.lock(); defer { lock.unlock() }; return ["frames": frames, "dropped": dropped] }
  /// How long the next socket read still waits, a message of `size` bytes having come and `ms` gone since the read
  /// before it: max_kbps's pace for that message alone (0: none), so a pace set mid-way, a pause or the knob off take
  /// effect at the next message. Waited a piece (holdPiece) at a time, each asking anew.
  /// read_gap_ms holds it too: whichever is longer.
  static func hold(_ size: Int64, _ ms: Int64) -> Int64 {
    max(0, (maxKbps > 0 ? size * 1000 / (Int64(maxKbps) * 1024) : 0) - ms, Int64(readGapMs) - ms)
  }
  static let holdPiece: Int64 = 200
  /// The fast transfer under way stopped (POST /bean/wifi {on: false}): only one whose step on the device page
  /// (BeanSync.wifiStep) says it is under way; whether there was one.
  static func halt(step: String?) -> Bool {
    let under = ["hotspot", "join", "socket", "transfer"].contains(step ?? "")
    if under { stopWifi = true }
    return under
  }
  static func reset() {
    lock.lock(); asks = []; frames = []; dropped = 0; keptSaid = []; wire = []; wireDropped = 0; lock.unlock()
    snapshot = [:]; stopWifi = false; stallMs = 10_000; reopens = BeanSync.reopens; autoStart = true; maxKbps = 0; reasks = 0
    ecn = true; ackStretch = true; reconnectMs = 3000; reconnects = 3; frameLog = false; keepFiles = false
    nodelay = false; tlsMin = "default"; tlsMax = "default"; tlsCiphers = []; alpn = "default"; udpKeepaliveMs = 0; pingMs = 0
    pong = "auto"; readGapMs = 0; wireLog = false; wsImpl = "default"; readChunk = 65536; mask = "random"; frameMax = 0
  }
  /// The key the next frame the phone sends is masked with (mask): a new random one, or the one set.
  static func maskKey() -> [UInt8] {
    let m = mask
    guard m.count == 8, let v = UInt32(m, radix: 16) else { return (0..<4).map { _ in UInt8.random(in: 0...255) } }
    return [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> $0) }
  }
}
