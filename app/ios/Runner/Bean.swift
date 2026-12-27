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

/// What carries a session's bytes (BeanLink.swift, or the checks' fake bean).
protocol BeanIo: AnyObject {
  func send(_ frame: [UInt8]) throws
  /// The next notification, nil after `ms` without one; throws BeanSync.Gone once the link is gone.
  func receive(_ ms: Int64) throws -> [UInt8]?
  func now() -> Int64
  func monotonicNow() -> Int64
  /// Units in a piece while recording live: the app's slice.
  func liveUnits() -> Int
  /// The live page is open: the latest upload's answer said so (slice.watched) and is under a minute old.
  func watched() -> Bool
  func log(_ kind: String, _ text: String, _ level: String?, _ fields: [String: Any], _ at: Int64?)
  func report(_ hw: [String: Any])
  /// prefs hold:<tag>, sent with every upload while set (Uploader); nil: let go.
  func hold(_ at: Int64?)
  func held() -> Int64?
  /// prefs live:<tag>: where the latest live transfer began; the Uploader sends its pieces from there on ahead of a
  /// backlog (what is said now first), the server not asked to wait (no hold: older audio after its finals goes late).
  func liveFrom(_ at: Int64)
  /// The bean's last recording ended at `at` (wall ms) and all of it is up: the server is told (prefs end:<tag>, the
  /// Uploader sends it until the server takes it).
  func end(_ at: Int64)
  func piece()
  /// Starts of this bean's pieces the server could not decode (UploadAnswer.badAudio): their files stay on the bean.
  func refused() -> Set<Int64>
  /// The phone's side of a slow link, for bean_lag and too_slow (BeanSync.diag()): its audio route, a call, power, front.
  func phoneState() -> [String: Any]
  /// Just its heat and low power mode (Recorder.heat()), cheap: for Timeline, each second in /state.
  func heat() -> [String: Any]
  /// Monotonic ms that go on while the phone sleeps (Uploader.monoMs()), monotonicNow()'s do not: for Timeline.
  func bootNow() -> Int64
  /// What a central sees of the link since the last call (link()): notifications a second, their mean size, the longest
  /// gap between two; the connection interval and packets per event iOS does not give.
  func notifications() -> [String: Any]
  /// The fast transfer was asked for (once: reading it clears it).
  func wifiAsked() -> Bool
  /// The person's 暂停 (seconds; 0: go on now), once: reading it clears it (BeanSync.pause()).
  func pauseAsked() -> Int?
  /// defaults pause:<tag>: when the person's pause ends (0: none), across a kill.
  func pauseKeep(_ until: Int64)
  func pauseKept() -> Int64
  /// The app is in the background (iOS suspends it within seconds): a fast transfer ends (wifiLoop(), wifi()).
  func away() -> Bool
  /// The fast transfer under way (BeanSync.wifiStep, from the tap to done) or not: iOS 26's continued-processing task
  /// for all of it (FastTask), begun at the tap with the app in front; `early`: over before a hotspot was asked for (a skip)
  func fastHold(_ on: Bool, early: Bool)
  /// That task: iOS runs it (the app keeps running in the background), it stopped it (the person or resources), or none
  func fastKept() -> BeanSync.Kept
  /// Its progress: the backlog's KB read of all (syncDoneKb, syncTotalKb)
  func fastProgress(_ doneKb: Int64, _ totalKb: Int64)
  /// prefs wifiOpen:<tag>, a hotspot asked for (the next session sends 1A/02), and wifiAt:<tag>, when the fast transfer
  /// under way began (0: none): across the app being killed; unbinding forgets the second.
  func wifiKeep(_ open: Bool, _ fastAt: Int64)
  func wifiKept() -> (open: Bool, fastAt: Int64)
  /// Joins the bean's hotspot and opens its WebSocket (`endpoint`: the 1A/05 answer); send and receive go over it then,
  /// until wifiLeave() (FINISH, the hotspot forgotten).
  func wifiJoin(_ ssid: String, _ password: String, _ endpoint: [UInt8]) throws
  func wifiLeave()
  /// reconnect_s (SU-722): the WebSocket closed and a new one on the same hotspot, within about 5 s, or it throws
  func wifiReconnect() throws
  /// The socket's and the hotspot's state now, for the log of a Wi-Fi read that stopped (BeanWifi.state()).
  func wifiState() -> [String: Any]
  /// GET /api/coverage for this bean over [since, until) (unix ms): its first bind and the spans [from, to) of its audio
  /// the server has; nil without an answer (offline, an older server's 404): nothing is skipped or deleted by it.
  func coverage(_ since: Int64, _ until: Int64) -> (bind: Int64, spans: [(Int64, Int64)])?
  /// Runs `work` off the session's thread (coverage(): up to 10 s a request, the link's thread not held by it).
  func detach(_ work: @escaping () -> Void)
  /// Whether a firmware DFU is active on the app (Dfu.busy): never disconnect BLE for slow-mode retries during DFU.
  func dfuBusy() -> Bool
  /// Manual slow-BLE teardown reconnect requested from the UI (once: reading it clears it).
  func slowReconnectAsked() -> Bool
}

extension BeanIo {  // a link without Wi-Fi (the checks' fakes unless they say otherwise)
  func wifiAsked() -> Bool { false }
  func pauseAsked() -> Int? { nil }
  func pauseKeep(_ until: Int64) {}
  func pauseKept() -> Int64 { 0 }
  func fastHold(_ on: Bool, early: Bool) {}
  func fastKept() -> BeanSync.Kept { .none }
  func fastProgress(_ doneKb: Int64, _ totalKb: Int64) {}
  func wifiJoin(_ ssid: String, _ password: String, _ endpoint: [UInt8]) throws { throw Bean.Fail("no Wi-Fi") }
  func wifiLeave() {}
  func wifiReconnect() throws { throw Bean.Fail("no Wi-Fi") }
  func wifiState() -> [String: Any] { [:] }
}
extension BeanIo { func phoneState() -> [String: Any] { [:] }; func notifications() -> [String: Any] { [:] } }
extension BeanIo { func heat() -> [String: Any] { [:] }; func bootNow() -> Int64 { monotonicNow() } }
extension BeanIo { func coverage(_ since: Int64, _ until: Int64) -> (bind: Int64, spans: [(Int64, Int64)])? { nil } }
extension BeanIo { func detach(_ work: @escaping () -> Void) { Thread.detachNewThread(work) } }
extension BeanIo { func dfuBusy() -> Bool { false }; func slowReconnectAsked() -> Bool { false } }

/// FastTask's bookkeeping (BeanWifi.swift; here for BeanCheck, BackgroundTasks being iOS only), `T` its task. A task
/// a tap (SU-859): 12-15 a tap 16 s after a skip went on with the skip's task, which had said 100% and 「快传结束」,
/// and iOS expired it a second after the app went to the background; a new task a tap had run minutes there (12-14).
final class FastLedger<T: AnyObject> {
  private(set) var tap = 0  // taps so far: the task of tap n is submitted as id.<launch ms>-n
  private(set) var wanted = false, stopped = false  // stopped: iOS ended it mid-transfer
  private(set) var task: T?
  private var began: Int64 = 0, moved: Int64 = 0, shown: Int64 = 0  // its launch, last progress, the units shown

  var kept: BeanSync.Kept { stopped ? .stopped : task != nil ? .running : .none }
  /// The tap: its number, and the last tap's task still on (its grace after the end), to complete now
  func begin() -> (tap: Int, old: T?) {
    tap += 1; wanted = true; stopped = false
    defer { task = nil }
    return (tap, task)
  }
  /// iOS runs tap n's task: kept, or false (that tap over, or another since): to complete now
  func launched(_ t: T, _ n: Int, _ now: Int64) -> Bool {
    guard n == tap, wanted, task == nil else { return false }
    task = t; began = now; moved = now; shown = 0
    return true
  }
  /// The units of 1000 to show for doneKb of totalKb, nil while no task runs: the whole only at the end
  func progress(_ doneKb: Int64, _ totalKb: Int64, _ now: Int64) -> Int64? {
    guard task != nil, totalKb > 0 else { return nil }
    shown = min(999, doneKb * 1000 / totalKb); moved = now
    return shown
  }
  /// The transfer over: its task, completed now when `early` (a skip, no hotspot asked for: nothing to go back to BLE
  /// from), else after the grace (graceOver(tap))
  func end(early: Bool) -> (tap: Int, task: T?) {
    wanted = false; stopped = false
    defer { if early { task = nil } }
    return (tap, task)
  }
  /// Tap n's grace over: its task to complete, unless another tap took it (begin()) or iOS ended it
  func graceOver(_ n: Int) -> T? {
    guard n == tap, !wanted, let t = task else { return nil }
    task = nil
    return t
  }
  /// iOS expired `t`: what to log of it; nil when it is not the one on (completed already)
  func expired(_ t: T, _ now: Int64) -> [String: Any]? {
    guard task === t else { return nil }
    task = nil; stopped = wanted
    return ["tap": tap, "transfer": wanted, "completed": shown, "total": 1000, "since_progress_ms": now - moved, "age_ms": now - began]
  }
}

/// Tracks sustained 0.67x BLE throughput throttling on a bean link (1 packet per 30 ms ≈ 33–35 u/s, e.g. under
/// 30 ms scheduler phase-lock with Apple Watch or wireless CarPlay). Requires 3 consecutive >=30 s active BLE windows
/// in [15, 42) u/s to enter an episode (filtering out 1-minute pre-timeout dips and stalled transfers), and 2
/// consecutive windows >= 45 u/s (or 30 minutes without slow transfer) to clear it. `episode` increments only when a
/// new episode starts so the UI shows its in-app notice at most once per slow episode across reconnects.
struct BeanSlowWatch {
  static let minRate: Double = 15.0        // below this is a stall/silence, not 0.67x BLE throttling
  static let slowBelow: Double = 42.0      // 0.67x slow mode is ~30–40 u/s; normal live is 50 u/s
  static let normalAt: Double = 45.0       // hysteresis above slowBelow avoids flapping
  static let minWindowMs: Int64 = 30_000   // ignore short startup/cutoff windows
  static let minStepMs: Int64 = 45_000     // deduplicate too_slow + link() samples in the same minute
  static let enterStreak: Int = 3          // 3 consecutive ~1 min windows (~3 min sustained)
  static let exitStreak: Int = 2           // 2 consecutive normal windows to leave the episode
  static let staleMs: Int64 = 1_800_000    // 30 min without a slow sample clears the episode

  private(set) var active = false
  private(set) var episode = 0
  private(set) var since: Int64 = 0
  private(set) var unitsS: Double = 0
  private var slowStreak = 0
  private var normalStreak = 0
  private var firstSlowAt: Int64 = 0
  private var lastSampleAt: Int64 = 0
  private var lastSlowAt: Int64 = 0

  /// Returns `true` when `active` changed (entered or exited a slow episode).
  @discardableResult
  mutating func observe(unitsS rate: Double, windowMs: Int64, now: Int64) -> Bool {
    guard windowMs >= Self.minWindowMs else { return false }
    if lastSampleAt > 0 && now - lastSampleAt < Self.minStepMs { return false }
    let expired = expire(now: now)
    lastSampleAt = now
    if rate >= Self.minRate && rate < Self.slowBelow {
      let rounded = (rate * 10).rounded() / 10
      if slowStreak == 0 { firstSlowAt = max(0, now - windowMs) }
      slowStreak += 1
      normalStreak = 0
      lastSlowAt = now
      unitsS = rounded
      if !active && slowStreak >= Self.enterStreak {
        active = true
        episode += 1
        since = firstSlowAt
        return true
      }
      return expired
    }
    if rate >= Self.normalAt {
      slowStreak = 0
      firstSlowAt = 0
      if active {
        normalStreak += 1
        if normalStreak >= Self.exitStreak {
          active = false
          normalStreak = 0
          return true
        }
      }
      return expired
    }
    if !active { slowStreak = 0; firstSlowAt = 0 }
    normalStreak = 0
    return expired
  }

  /// Clears a stale slow episode after 30 min without a slow sample. Returns `true` if cleared.
  @discardableResult
  mutating func expire(now: Int64) -> Bool {
    if active && lastSlowAt > 0 && now - lastSlowAt >= Self.staleMs {
      active = false
      slowStreak = 0
      normalStreak = 0
      firstSlowAt = 0
      return true
    }
    if !active && slowStreak > 0 && lastSlowAt > 0 && now - lastSlowAt >= Self.staleMs {
      slowStreak = 0
      firstSlowAt = 0
    }
    return false
  }

  var state: [String: Any]? {
    active ? ["episode": episode, "units_s": unitsS, "since": since] : nil
  }
}

/// Conservative teardown + jittered delayed reconnect controller for sustained 0.67x BLE throttling (Scheme B).
/// Auto-triggers at most once per slow episode and only when not in CarPlay (`CarAudio`), not watching the live
/// page, not in Wi-Fi fast transfer, not in DFU, and not paused. Manual requests share the same cancel + 15–25 s
/// teardown path with a cooldown to prevent rapid repeat clicks. Tracks post-reconnect throughput (>=30 s window)
/// to emit structured `bean_ble_slow_reconnect` outcome metrics (`rate_after`, `recovered: rate_after >= 45 u/s`).
struct BeanSlowReconnect {
  static let minDelayMs: Int64 = 15_000
  static let maxDelayMs: Int64 = 25_000
  static let manualCooldownMs: Int64 = 90_000
  static let recoverAt: Double = BeanSlowWatch.normalAt
  static let outcomeWindowMinMs: Int64 = BeanSlowWatch.minWindowMs
  static let outcomeMaxWaitMs: Int64 = 600_000

  enum Trigger: String { case auto, manual }

  enum Gate: Equatable {
    case allow
    case block(String)
  }

  struct Plan: Equatable {
    let id: Int
    let episode: Int
    let trigger: Trigger
    let rateBefore: Double
    let delayMs: Int64
    let carAudio: Bool
    let watched: Bool
    let recording: Bool
    let initiatedAt: Int64
  }

  struct Pending {
    let plan: Plan
    var heldAfterCancel: Bool? = nil
    var heldBeforeReconnect: Bool? = nil
    var heldReleasedMs: Int64? = nil
    var actualDelayMs: Int64
    var abortedWhy: String? = nil
    var reconnectedAt: Int64 = 0
  }

  struct Outcome {
    let plan: Plan
    let heldAfterCancel: Bool?
    let heldBeforeReconnect: Bool?
    let heldReleasedMs: Int64?
    let actualDelayMs: Int64
    let abortedWhy: String?
    let reconnectedAt: Int64
    let measuredAt: Int64
    let rateAfter: Double
    let windowMs: Int64
    let recovered: Bool
    let carAudioAfter: Bool
    let watchedAfter: Bool
  }

  private(set) var lastAutoEpisode = 0
  private(set) var nextId = 0
  private(set) var cooldownUntil: Int64 = 0
  private(set) var awaitingReconnect: Plan? = nil
  private(set) var pendingOutcome: Pending? = nil
  private var skippedKeys: Set<String> = []

  static func isCarAudio(_ phoneState: [String: Any]) -> Bool {
    let out = phoneState["audio_out"] as? [String] ?? []
    let inp = phoneState["audio_in"] as? [String] ?? []
    return out.contains("CarAudio") || inp.contains("CarAudio")
  }

  static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }

  func autoGate(slowActive: Bool, episode: Int, currentRate: Double, carAudio: Bool, watched: Bool,
                wifi: Bool, dfu: Bool, paused: Bool) -> Gate {
    if awaitingReconnect != nil { return .block("in_flight") }
    if !slowActive || episode <= 0 || currentRate < BeanSlowWatch.minRate || currentRate >= BeanSlowWatch.slowBelow {
      return .block("not_slow")
    }
    if episode <= lastAutoEpisode { return .block("episode_used") }
    if wifi { return .block("wifi") }
    if dfu { return .block("dfu") }
    if paused { return .block("paused") }
    if carAudio { return .block("car_audio") }
    if watched { return .block("watched") }
    return .allow
  }

  func manualGate(wifi: Bool, dfu: Bool, now: Int64) -> Gate {
    if awaitingReconnect != nil { return .block("in_flight") }
    if wifi { return .block("wifi") }
    if dfu { return .block("dfu") }
    if cooldownUntil > 0 && now < cooldownUntil { return .block("cooldown") }
    return .allow
  }

  /// Returns true once per `(episode, reason)` so gate skip logs never spam `device_log`.
  mutating func shouldLogSkip(episode: Int, reason: String) -> Bool {
    skippedKeys.insert("\(episode):\(reason)").inserted
  }

  mutating func begin(trigger: Trigger, episode: Int, rateBefore: Double, carAudio: Bool, watched: Bool,
                      recording: Bool, now: Int64, jitter: Double? = nil) -> Plan {
    let delayMs: Int64
    if let jitter {
      let clamped = min(1.0, max(0.0, jitter))
      delayMs = Self.minDelayMs + Int64((Double(Self.maxDelayMs - Self.minDelayMs) * clamped).rounded())
    } else {
      delayMs = Int64.random(in: Self.minDelayMs...Self.maxDelayMs)
    }
    nextId += 1
    if episode > 0 { lastAutoEpisode = max(lastAutoEpisode, episode) }
    cooldownUntil = now + Self.manualCooldownMs
    let plan = Plan(id: nextId, episode: episode, trigger: trigger, rateBefore: Self.round1(rateBefore),
                    delayMs: delayMs, carAudio: carAudio, watched: watched, recording: recording, initiatedAt: now)
    awaitingReconnect = plan
    pendingOutcome = nil
    return plan
  }

  /// Records the teardown wait and `held` probe results right before `find()` reconnects.
  @discardableResult
  mutating func noteWait(heldAfterCancel: Bool?, heldBeforeReconnect: Bool?, heldReleasedMs: Int64?,
                         actualDelayMs: Int64, abortedWhy: String?) -> Pending? {
    guard let plan = awaitingReconnect else { return nil }
    awaitingReconnect = nil
    let pending = Pending(plan: plan, heldAfterCancel: heldAfterCancel, heldBeforeReconnect: heldBeforeReconnect,
                          heldReleasedMs: heldReleasedMs, actualDelayMs: actualDelayMs, abortedWhy: abortedWhy,
                          reconnectedAt: 0)
    if abortedWhy == nil || abortedWhy == "bg_expire" || abortedWhy == "bg_low" {
      pendingOutcome = pending
    }
    return pending
  }

  /// Marks the new BLE session as established after a slow reconnect.
  mutating func noteConnected(now: Int64) {
    if let plan = awaitingReconnect {
      awaitingReconnect = nil
      pendingOutcome = Pending(plan: plan, actualDelayMs: plan.delayMs, reconnectedAt: now)
    } else if var p = pendingOutcome, p.reconnectedAt == 0 {
      p.reconnectedAt = now
      pendingOutcome = p
    }
  }

  /// Consumes the pending attempt once a stable post-reconnect BLE window (>= 30 s) completes.
  mutating func observePostRate(unitsS rate: Double, windowMs: Int64, carAudio: Bool, watched: Bool, now: Int64) -> Outcome? {
    guard let p = pendingOutcome else { return nil }
    if now - p.plan.initiatedAt > Self.outcomeMaxWaitMs {
      pendingOutcome = nil
      return nil
    }
    guard p.reconnectedAt > 0, windowMs >= Self.outcomeWindowMinMs, now - p.reconnectedAt >= Self.outcomeWindowMinMs else {
      return nil
    }
    pendingOutcome = nil
    let rounded = Self.round1(rate)
    return Outcome(plan: p.plan, heldAfterCancel: p.heldAfterCancel, heldBeforeReconnect: p.heldBeforeReconnect,
                   heldReleasedMs: p.heldReleasedMs, actualDelayMs: p.actualDelayMs, abortedWhy: p.abortedWhy,
                   reconnectedAt: p.reconnectedAt, measuredAt: now, rateAfter: rounded, windowMs: windowMs,
                   recovered: rounded >= Self.recoverAt, carAudioAfter: carAudio, watchedAfter: watched)
  }
}

/// One bean, session after session (BeanLink connects, then calls session()), as BeanSync in Bean.kt: the key exchange,
/// its info and clock, its files, its start when idle (start(), once a connection), then one transfer at a time, as
/// the bean allows no more and cannot be stopped mid-file: the file being recorded, from where the phone lacks it on to
/// live (plan()), else the oldest file this phone lacks units of (the backlog, files begun since its first bind: `since`, the server's by cover()). Units
/// go into dated Ogg pieces in `chunks` (the Uploader's queue). Per file (`state`, JSON, kept after every piece): when
/// its unit 0 was on the phone's clock (its anchor), the anchors it was dated by anew while live (reanchor()) and which
/// units are in pieces already. A file the server has whole
/// is then deleted on the bean (prune()); nothing else is. See Bean.kt for the whole story; the logic is the same.
final class BeanSync {
  /// The link went (an IOException on Android): the next connection starts the bean again.
  struct Gone: Error, CustomStringConvertible { let description: String; init(_ s: String = "link gone") { description = s } }
  /// The session ends on purpose: the link goes, which is how a transfer stops early; BeanLink connects again.
  struct Again: Error, CustomStringConvertible {
    let description: String
    var naturalRollover = false
    var slowReconnect: BeanSlowReconnect.Plan? = nil
  }

  static let tries = 3
  /// Hotspots opened anew after a stop since the tap, each after one that brought units new to the phone (wifiLoop()):
  /// 12-10 every hotspot sent 3–8 min of audio and stopped, and `tries` of them left the rest to BLE
  static let reopens = 8
  static let dayTries = 10  // reads of a closed file that left it short before it waits a day (tried())
  static let paceMs: Int64 = 200  // between transfers (ws/soundcore: the SDK's 200 ms)
  static let wifiDoneMs: Int64 = 600  // over Wi-Fi after a file's 1A/0A answered, before the next 1A/07 (Feishu's SDK)
  static let restUnits: Int64 = 1500  // 30 s of audio, 5 s to send (about 300 units/s): about what a new connection costs
  static let holdMarginMs: Int64 = 60_000  // the hold a minute before what is said now: the clocks' drift
  static let watchedGapUnits: Int64 = 3000  // the owner, 10-27: a hole of up to a minute is read first even while /live watches
  static let clockUnits: Int64 = 1500  // half a minute of live units: the fastest of each dates the file (reanchor())
  static let stepUnits = 250  // while a live file is off its target, pieces of 5 s: a step each (step(), ≤ 1800 ppm)
  static let coverMs: Int64 = 300_000  // the server's coverage asked again after (cover())
  static let marginUnits: Int64 = 200  // 4 s in from each end of what the server has: two phones' anchors apart (1–3 s) (cover())
  /// A fast transfer's wait for BLE (asked, reopen, back) before it ends (wifiWait()): back took 2–92 s in 53 of 53
  /// (11-08 to 11-23), the bean's own ~90 s after the phone left a stalled read (3 of 3); twice the longest
  static let wifiWaitMs: Int64 = 180_000
  /// A fast transfer going on with the app in the background and no continued-processing task (below iOS 26, or none
  /// given): the hotspot kept there (joinOnce false), the background task (BeanLink.wentBack()) ~30 s, the hotspot left
  /// and BLE asked for in what is left of it (12-14 BG4, K2: 24 s, then a clean end)
  static let awayMs: Int64 = 24_000
  /// FastTask's: iOS runs it, stopped it, or there is none
  enum Kept { case none, running, stopped }
  static let fillMs: Int64 = 600_000  // a file read live only after `tries` misses is tried at realtime=0 again after (fallback())
  static let fastMs: Int64 = 1_800_000  // a fast transfer the app was killed in holds the start this long at most (init)

  final class F {
    var anchor: Int64, have: [(Int64, Int64)], total: Int64, tries: Int
    var wait: Int64  // not read before (tried()): `tries` were over
    /// (seq, anchor): from that unit on the file is dated by that anchor instead (step()), in order
    var anchors: [(Int64, Int64)]
    var wifiTries = 0  // over Wi-Fi in this fast transfer (wifi()), not saved: BLE keeps all of `tries` (tried())
    var fromStart = false  // its length unknown, the unit before the phone's end refused: asked from unit 0 (header())
    var raw: [(Int64, Int64)] = []  // the units the server's spans hold, their margins too (cover()); not saved
    var pausedMs: Int64 = 0  // paused this long while recorded, the anchor not past it yet (edge()); not saved
    var empty = 0  // reads of it in a row that brought no unit (unreadable()), saved: a relaunch goes on counting
    var repeatedTail: (offset: Int64, count: Int)?
    var busy = 0  // code 4s in a row to its BLE reads (header()); not saved
    init(_ anchor: Int64, have: [(Int64, Int64)] = [], total: Int64 = -1, tries: Int = 0, wait: Int64 = 0, anchors: [(Int64, Int64)] = []) {
      self.anchor = anchor; self.have = have; self.total = total; self.tries = tries; self.wait = wait; self.anchors = anchors
    }
    /// A unit's time on the phone's clock: by the anchor in force at its seq.
    func at(_ seq: Int64) -> Int64 { (anchors.last { $0.0 <= seq }?.1 ?? anchor) + seq * Bean.frameMs }
    var latest: Int64 { anchors.last?.1 ?? anchor }
  }

  /// live: the file being recorded (pieces of the app's slice, the stall guard); realtime: the wire's flag (plan());
  /// watched: begun for the live page (tail_short, live_now): ended when the page closes or opens (loop()).
  private final class Xfer {
    let file: Int64, live: Bool, from: Int64, realtime: Bool, watched: Bool
    var until: Int64 = -1  // the phone has the rest of the file from here: the link goes once this unit is in (rest())
    var cut = false
    var key: [UInt8]?
    var nonce = [UInt8](repeating: 0, count: 16)
    var first: Int64 = -1, last: Int64 = -1
    var units = 0, dupes = 0
    var again = 0  // units the bean sent again in this transfer (seq ≤ the highest before: 12-13 one frame ~1750 times)
    /// The holes its jumps left (`lost` counts them all, for complete()'s try): a unit that comes late into one is
    /// `filled`, not again; what is lacking at the end, for the logs, is lost − filled.
    var holes: [(Int64, Int64)] = [], filled: Int64 = 0
    func fill(_ seq: Int64) -> Bool {
      guard let i = holes.firstIndex(where: { seq >= $0.0 && seq < $0.1 }) else { return false }
      let (a, b) = holes.remove(at: i)
      if seq + 1 < b { holes.insert((seq + 1, b), at: i) }
      if a < seq { holes.insert((a, seq), at: i) }
      return true
    }
    var lost: Int64 = 0, at: Int64 = 0
    var asked = 1  // over Wi-Fi: how often its 1A/07 went (the bean may ignore the first on a fresh socket, ws/soundcore)
    var seen: Int64 = 0  // when its last unit came
    /// When its last unit new to it came (above the highest, or into a hole), and the units sent again since: the same
    /// hotspot's new socket (wifiLoop()) goes by these, a bean stuck sending one frame again and again too (SU-758)
    var fresh: Int64 = 0, againSince = 0
    var firstAt: Int64 = 0  // when its first unit came (bean_lag: units a second)
    var half: Int64 = -1, fastest = Int64.max, before: Int64?  // reanchor(): this half minute's first seq and fastest, the last's
    var target: Int64?  // the anchor the units' timing says, live (reanchor()); pieces go there a step at a time (step())
    var clockSaid: Int64 = 0  // when bean_clock was last logged
    var resent = false  // live, the bean went back in the file: what comes after is late by the resend, no clock
    var lag: Int64?  // live, once within 10 s: how long after its end its last unit came (report(), bean_lag)
    var gainAt: Int64 = 0, gainBehind: Int64 = 0, gainLast: Int64 = 0  // slow(): this minute's start, behind and last unit
    /// The debug interface's read (debugXfer()): from its unit whatever the phone or the server has, to its `until`; no
    /// try counted. keep false: its units counted only, nothing written, so nothing uploaded
    var debug = false, keep = true
    var rekey = false  // asked again after a stall (BeanDebug.reasks): its answer's header taken again
    var reconnected: Int64 = 0  // a new socket's ask went then (wifiLoop()), no unit since: the first says bean_wifi_resumed
    init(_ file: Int64, _ live: Bool, _ from: Int64, realtime: Bool = false, watched: Bool = false) {
      self.file = file; self.live = live; self.from = from; self.realtime = realtime; self.watched = watched
    }
  }

  // Read by the app's status (main thread) while the session thread writes them
  @Shared var state: [String: Any] = ["code": "encrypting"]
  @Shared var hw: [String: Any] = [:] {  // free_kb stays at the last 01/01 reading while a transfer is live
    // 「豆子正在录音」 says what is now: gone once it is not (its stop, or a connection that finds it stopped)
    didSet { if !recording, wifiNote?["code"] as? String == "beanWifiRecording" { wifiNote = nil } }
  }
  @Shared var syncDoneKb: Int64 = 0
  @Shared var syncTotalKb: Int64 = 0
  /// What of the bean's recording this phone lacks, for the status and its reports (owe()): sync's fields as they were
  /// before it (backlog_s, backlog_eta_s, backlog_held), read still by the web, the server and phones on older builds
  @Shared var owed: [String: Any] = [:]
  /// What owe() counted last, ledger()'s facts but the fast transfer's step and the bytes read: units lacking of the
  /// file being recorded (now), of closed files waiting for the stop (closed) or read now (idle), of closed files the
  /// bean would not give (stuck, tried again in a day: tried()); the live page; the file read live only; the rate
  @Shared private var counted: (now: Int64, closed: Int64, idle: Int64, stuck: Int64, watched: Bool, live: Bool, rate: Double?) =
    (0, 0, 0, 0, false, false, nil)
  /// The sync summary every page reads (the status's `sync`: Flutter's syncSpec(), Android's notification), afresh
  var sync: [String: Any] {
    let c = counted
    return Self.ledger(now: c.now, closed: c.closed, idle: c.idle, stuck: c.stuck, watched: c.watched, live: c.live, rate: c.rate,
                       recording: recording, wifi: wifiStep.map { $0["step"] as? String != "done" } ?? false,
                       doneKb: syncDoneKb, totalKb: syncTotalKb)
  }
  /// Sustained BLE 0.67x throttling episode for the in-app notice (`episode`, `units_s`, `since`); nil when normal.
  @Shared var bleSlow: [String: Any]? = nil
  /// Whether a slow-BLE teardown reconnect is currently waiting to reconnect (read from UI thread via BeanLink).
  @Shared private(set) var slowReconnectInFlight = false
  /// Wall ms until which manual slow-BLE reconnect is in cooldown (read from UI thread via BeanLink).
  @Shared private(set) var slowReconnectCooldownUntil: Int64 = 0
  /// Deterministic jitter override in [0, 1] for unit tests; nil uses random 15–25 s jitter.
  var slowReconnectJitter: Double? = nil
  /// Why the last fast transfer got nothing, for the device page (recorder_status.dart): its end only, never a try of
  /// the join that a later one got past; nil once one starts
  @Shared var wifiNote: [String: Any]?
  /// Where the fast transfer asked for last is, for the device page (recorder_status.dart): step asked, hotspot, join and socket
  /// (with its try), transfer, reopen (a new hotspot asked for after a stop: wifiLoop()), then back (the way back to BLE)
  /// and done, with how it ended (end: all, part, none, fail; s of audio it got, ms it took, all the tap's hotspots); each
  /// with the hotspot anew it is at (reopen: 0 the tap's own, wifiAt()); nil before the first
  @Shared var wifiStep: [String: Any]? {
    // under way from the tap to done, kept in the prefs (io.wifiKeep) with when it began: a kill meanwhile is seen (init)
    didSet {
      let on = wifiStep.map { $0["step"] as? String != "done" } ?? false
      // the screen on meanwhile, and iOS 26 keeping the app running in the background for all of it
      if on != (fastAt > 0) {
        fastAt = on ? io.now() : 0; keep(); Awake.hold("bean", on)
        io.fastHold(on, early: oldValue?["step"] as? String == "asked")  // asked to done: no hotspot (a skip)
      }
    }
  }
  private var fastAt: Int64 = 0  // when the fast transfer under way began (wifiStep), 0: none
  var recording: Bool {
    get { hw["recording"] as? Bool == true }
    set { var h = hw; h["recording"] = newValue; hw = h }
  }
  /// The file being deleted, while it is: the one id a 1A/10 may carry (Bean.allowed).
  @Shared private(set) var deletable: Set<Int64> = []
  private var kept: Set<Int64> = []  // a delete the bean did not confirm: not asked again until the app restarts
  /// Files deleted here, or taken as had though the bean gives none of them (unreadable()): kept in the state file, out of
  /// the listing if the bean lists them again (12-09: one deleted, listed again 2 h on, its header answered and never a
  /// unit: the backlog held at 0 KB on it for 7 h, the fast transfer and unbinding too); those listed (`ghosts`) are
  /// deleted once more an app run (prune()). Each with its listed ms: one listed at another length is a new file of that id (list()).
  /// A file of its own (`goneFile`), so an older build reading the state file keeps its records
  private var gone: [Int64: Int64] = [:], ghosts: Set<Int64> = []
  private let goneFile: URL
  private var listSaid: [[Int64]] = []  // the listing bean_list said last (list())
  private(set) var files: [Int64: F] = [:]
  private let tag: String, stateFile: URL, chunks: URL
  private unowned let io: BeanIo  // BeanLink owns this
  private var key: [UInt8] = []
  private var reader = Bean.Reader()
  private var inbox: [Bean.Frame] = []
  private var listing = Bean.Listing(files: [], open: 0)
  private var needList = true
  private var listedAt: Int64 = 0, askedAt: Int64 = 0
  private var liveAgain: Int64 = 0   // when a refused realtime transfer is tried again
  private var quietUntil: Int64 = 0  // no 1A/07 before: the bean has just ended a transfer (code 4 when asked at once)
  private var busy: Int64 = 0        // code 4s in a row
  private var paused = false  // only the bean's button state can suspend the live silence guard
  private var pausedAt: Int64 = 0  // when it paused: edge() stays there
  private var liveFile: Int64 = 0
  private var liveSeen: Int64 = 0   // includes waiting for a header and gaps between code-4 retries
  private var liveStalled = false  // one warning until audio resumes, across reconnects
  private var lagging = false  // live audio over a minute behind: one warning until it is back within 10 s
  private var linkUnits: Int64 = 0, linkAt: Int64 = 0  // BLE units of the transfer since linkAt (its start or the last status)
  private var slowWatch = BeanSlowWatch()
  private var slowReconnect = BeanSlowReconnect()
  private var pendingAutoReconnect: BeanSlowReconnect.Plan? = nil
  private var xfer: Xfer?
  private var since: Int64 = 0
  private var bind: Int64?  // the server's first bind of the bean (cover()): `since` once known, the phone's own bind before
  private var coverAt: Int64 = 0, coverFailed = false, coverSaid = false
  private var asking = false, heard = false  // a coverage asked for, not taken yet (askCover()); one taken since the app began
  @Shared private var answer: Answer?  // what askCover()'s thread got, for cover() on the session's
  private struct Answer { let c: (bind: Int64, spans: [(Int64, Int64)])? }
  private var served: Set<Int64> = []  // files the server's coverage gave units of (cover()), for bean_delete
  private var pendingEnd: Int64 = 0  // kept in the state file: a kill before the pieces are up does not lose it
  private var caught: Int64 = 0      // backlog units taken since the backlog began
  private var caughtSince: Int64 = 0
  private var shrunk: [(Int64, Int64)] = []  // owe(): (when, units lacking), the last 3 min of this catch-up and channel
  private var marked = false
  private var unknown: Set<Int> = []
  private var run: [Data] = []
  private var fills: [Int64: (n: Int, at: Int64)] = [:]  // realtime=0 reads of the open file that came to nothing, the last when (missed())
  private var runFile: Int64 = -1, runFrom: Int64 = 0
  private var writeFailed = false  // said once until a piece is written again
  private var overWifi = false  // wifi(): the transfers go over the hotspot's WebSocket
  private var wifiNext = false  // asked for: before the next transfer
  private var wifiOpen = false { didSet { keep() } }  // a hotspot was asked for: the next session closes it (1A/02), the app killed too
  private var wifiOffs = 0  // 1A/02s BLE went before the answer of, in a row: given up at BeanSync.tries (wifiOff())
  private var wifiUnits = 0, wifiDupes = 0  // over Wi-Fi: units come, and those the phone had already
  /// Over Wi-Fi, this round's: units sent again (Xfer.again), new to the phone (neither had nor again), skipped by the
  /// bean and not sent later (Xfer.lost − filled), and not come by a transfer's end (complete()'s `short`; not counted
  /// when it ends failed, by BLE going or by the debug interface): bean_wifi_done, /state. Uploading, wifiDupes has the
  /// units sent again too (they are had by then); it stays as it is, for reopen and tries.
  private var wifiAgain = 0, wifiNew = 0, wifiLost: Int64 = 0, wifiShort: Int64 = 0
  private var wifiReopens = 0  // hotspots opened anew after a read stopped mid-file or a late join, since the last tap
  private var wifiAway = false  // the tap's fast transfer ended for the app in the background: BLE back starts the bean (wifiOff())
  private var wifiGot = 0, wifiTook: Int64 = 0  // since the last tap, all its hotspots: units over Wi-Fi, ms they took (wifiEnd())
  private var wifiEnded: Int64 = 0, wifiBattery: Any = NSNull()  // for the log of the way back (wifiOff())
  private(set) var timeline = Bean.Timeline()  // since recording (the bean link) started (SU-722): /state, bean_wifi_socket
  /// The debug server on: the 01/01 just come, raw, for /state (its unnamed bytes: an uptime among them?). No log has it.
  private func rawInfo(_ p: [UInt8]) {
    if BeanDebug.on { timeline.infoRaw = Bean.hex(p); timeline.infoAt = io.bootNow() }
  }
  private var waiting: (step: String, since: Int64)?  // wifiWait(): the step BLE is waited for at, since when
  private var startDone = false  // this connection's start is settled (sent, the bean was recording, or its button was
                                 // pressed): a stop by hand holds until the link goes (Gone), not across the app's own
                                 // reconnects (a cut re-pull, a stalled transfer)
  private var killedAt: Int64 = 0  // the fast transfer the app was killed in began then (init), 0: none; the next start only
  /// The debug interface's read over Wi-Fi (debug()): wifi() reads it alone, then ends; begun once its 1A/07 went
  private var debugRead: (file: Int64, from: Int64, to: Int64, keep: Bool)?, debugEnd: String?, debugReasked = 0
  private var wifiReconnected = 0  // this hotspot's new sockets after units stopped (BeanDebug.reconnectMs)
  @Shared private(set) var stopping = false  // the debug interface's stop on its way: 18/82 00 may go (Bean.allowed)
  @Shared private(set) var pausing = false  // the person's pause on its way: 18/82 02 may go (Bean.allowed)
  /// When the person's pause ends (wall ms; 0: none): the session sends the start then (pause()). Kept by the io
  /// (pauseKeep) across a kill: the bean keeps no time and would stay paused.
  @Shared private(set) var pausedUntil: Int64 = 0
  private var pauseTryAt: Int64 = 0  // a start at the pause's end that failed: not tried again before
  private var snapAt: Int64 = 0

  init(tag: String, stateFile: URL, chunks: URL, io: BeanIo) {
    self.tag = tag; self.stateFile = stateFile; self.chunks = chunks; self.io = io
    goneFile = stateFile.deletingPathExtension().appendingPathExtension("gone.json")
    pausedUntil = io.pauseKept()
    if FileManager.default.fileExists(atPath: goneFile.path) {
      do {
        guard let g = try JSONSerialization.jsonObject(with: Data(contentsOf: goneFile)) as? [[NSNumber]] else { throw Bean.Fail("not a list") }
        for e in g where e.count == 2 { gone[e[0].int64Value] = e[1].int64Value }
      } catch { log("bean_state", "手机上删过的录音豆文件记录读不了（\(error)），从头记", "warn") }
    }
    // the report's 6 (11-19 23:53): killed with a hotspot on, the app never closed it; killed in a fast transfer, the bean
    // was started on the next connection. Now 1A/02 first, and that start held as on the app's own reconnect (Q4)
    let k = io.wifiKept()
    wifiOpen = k.open
    killedAt = k.fastAt
    if k.fastAt > 0 { io.wifiKeep(wifiOpen, 0) }  // once: a relaunch after this one starts the bean as ever
    try? FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
    guard FileManager.default.fileExists(atPath: stateFile.path) else { return }
    do {
      guard let o = try JSONSerialization.jsonObject(with: Data(contentsOf: stateFile)) as? [String: Any] else { throw Bean.Fail("not an object") }
      for (k, v) in o {
        if k == "end" { pendingEnd = (v as? NSNumber)?.int64Value ?? 0; continue }
        guard let id = Int64(k), let f = v as? [String: Any], let h = f["h"] as? [[NSNumber]] else { throw Bean.Fail("file \(k)") }
        files[id] = F((f["a"] as? NSNumber)?.int64Value ?? id * 1000, have: h.map { ($0[0].int64Value, $0[1].int64Value) },
                      // "r", before: tries for good (11-19's file, given up), not read: such a file is read again
                      total: (f["t"] as? NSNumber)?.int64Value ?? -1, tries: (f["n"] as? NSNumber)?.intValue ?? 0,
                      wait: (f["w"] as? NSNumber)?.int64Value ?? 0,
                      anchors: (f["p"] as? [[NSNumber]] ?? []).map { ($0[0].int64Value, $0[1].int64Value) })
        files[id]!.empty = (f["e"] as? NSNumber)?.intValue ?? 0
      }
    } catch { log("bean_state", "手机上的录音豆文件记录读不了（\(error)），从头记", "warn") }
  }

  private func log(_ kind: String, _ text: String, _ level: String? = nil, _ fields: [String: Any] = [:], at: Int64? = nil) {
    io.log(kind, text, level, fields, at)
  }

  private func log(_ kind: String, _ text: String, fields: [String: Any], at: Int64? = nil) { log(kind, text, nil, fields, at: at) }

  private func keep() { io.wifiKeep(wifiOpen, fastAt) }

  private func save() {
    var o: [String: Any] = [:]
    for (id, f) in files {
      o["\(id)"] = ["a": f.anchor, "t": f.total, "n": f.tries, "w": f.wait, "e": f.empty, "h": f.have.map { [$0.0, $0.1] }, "p": f.anchors.map { [$0.0, $0.1] }]
    }
    if pendingEnd > 0 { o["end"] = pendingEnd }
    try? FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONSerialization.data(withJSONObject: o).write(to: stateFile, options: .atomic)
  }

  private func saveGone() {
    let g = gone.keys.sorted().suffix(500).map { [$0, gone[$0]!] }  // shortcut: the newest 500; a bean lists far fewer
    try? FileManager.default.createDirectory(at: goneFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONSerialization.data(withJSONObject: g).write(to: goneFile, options: .atomic)
  }

  /// One connection, from the key exchange until the link goes (io.receive throws). `steps`: the link's own, for the log.
  func session(since: Int64, steps: String) throws {
    self.since = bind ?? since
    timeline.connected(io.bootNow())
    reader = Bean.Reader(); inbox = []; xfer = nil; needList = true; askedAt = io.now(); liveFile = 0
    pendingAutoReconnect = nil; _ = io.slowReconnectAsked()
    // the person's pause still on (pause()): paused as the bean's own would be, its guards with it (after a kill from now)
    if pausedUntil > io.now() { if !paused { pausedAt = io.now() }; paused = true } else { paused = false }
    waiting = nil
    var t = steps
    func step<T>(_ code: String, _ what: String, _ block: () throws -> T) rethrows -> T {
      state = ["code": code]
      let t0 = io.monotonicNow()
      defer {
        let elapsed = io.monotonicNow() - t0
        t += (t.isEmpty ? "" : "，") + "\(what) \(elapsed) ms"
        log("bean_connect_step", what, nil, ["step": what, "elapsedMs": elapsed])
      }
      return try block()
    }
    defer {
      flush(); xfer = nil; pendingAutoReconnect = nil; syncDoneKb = 0; syncTotalKb = 0; owed = [:]
      // a fast transfer not over (back to BLE, a new hotspot): what it lacked stays till the next owe(), never 已同步 meanwhile
      if wifiStep.map({ $0["step"] as? String == "done" }) ?? true { counted = (0, 0, 0, 0, false, false, nil) }
    }
    do {
      let mine = Bean.keys()
      key = try step("encrypting", "密钥交换") { try Bean.session(mine, try ask(Bean.hello(Bean.pub(mine)), 0x2E01).payload) }
      let p = try step("status", "读设备信息") { try ask(Bean.info(), 0x0101).payload }
      rawInfo(p)
      hw = try Bean.info(p)
      try step("clock", "对时") { try clock() }
      if wifiOpen { try wifiOff() }
      listing = try step("status", "读文件列表") { try list() }
      log("connect", "连上：\(t)；固件 \(hw["fw"] ?? "")，序列号 \(Bean.serial(p))，电量 \(hw["battery"] ?? "")%，" +
          (recording ? "在录音（文件 \(listing.open)）" : "没在录音") + "，豆子上 \(listing.files.count) 个文件",
          fields: hw.merging(["files": listing.files.count, "open": listing.open]) { $1 })
      owe()
      slowReconnect.noteConnected(now: io.now())
      expireBleSlow(io.now())
      publishSlowState()
      io.report(hw.merging(owed) { $1 })
      // killed in a fast transfer under 30 min before this connection (not the relaunch: the bean may come hours later):
      // this one start skipped, the next connection's as ever (more recorded rather than less)
      let ago = io.now() - killedAt, skip = killedAt > 0 && (0..<BeanSync.fastMs).contains(ago)
      if skip { log("bean_start", "App 在 Wi-Fi 快传途中被关掉后重新拉起：这次连上不自动开始录音", fields: ["since_ms": ago]) }
      killedAt = 0
      // a tap's reconnect (SU-866, a BLE read stopped for it): no start, the fast transfer would skip a recording bean;
      // its end decides, as after a stop by hand (wifiOff(), wifi())
      if !startDone && !skip { startDone = true; if !recording && !wifiNext && pausedUntil <= io.now() { try start() } }  // a pause of the person's: loop() ends it
      try loop()
    } catch let e as Gone {
      startDone = false  // the link went: the next connection starts the bean again
      throw e
    }
  }

  private func loop() throws {
    var reported = io.now(), settled: Int64 = 0
    while true {
      // a pool per pass: this thread lives as long as the link, and what Foundation autoreleases here (the queue listed
      // every 5 s, each piece and the state written) would stay until it ends (Ble.swift's session loop, 10-06)
      try autoreleasepool {
        snap()
        if let a = BeanDebug.peek() { try debug(a) }
        if let s = io.pauseAsked() { try pause(s) }
        if pausedUntil > 0 && pausedUntil <= io.now() && io.now() >= pauseTryAt { try pause(0) }  // its time is up
        if io.wifiAsked() {  // a transfer cannot be stopped but by the link going: Wi-Fi first in the next session
          wifiReopens = 0; wifiGot = 0; wifiTook = 0; wifiAway = false
          if recording { wifiRecording() } else {
            wifiNext = true
            if xfer != nil { flush(); xfer = nil; throw Again(description: "Wi-Fi asked for: the transfer stops") }
          }
        }
        if io.slowReconnectAsked() {
          let now = io.now()
          switch slowReconnect.manualGate(wifi: wifiBusy, dfu: io.dfuBusy(), now: now) {
          case .allow:
            let ps = io.phoneState()
            let plan = slowReconnect.begin(trigger: .manual, episode: slowWatch.episode, rateBefore: currentBleRate(now),
                                           carAudio: BeanSlowReconnect.isCarAudio(ps), watched: io.watched(),
                                           recording: recording, now: now, jitter: slowReconnectJitter)
            publishSlowState()
            logSlowReconnectStart(plan)
            flush(); xfer = nil
            throw Again(description: "BLE slow reconnect (manual, delay \(plan.delayMs) ms)", slowReconnect: plan)
          case .block(let reason):
            log("bean_ble_slow_reconnect", "手动蓝牙拆链重连被拦截：\(reason)",
                fields: ["phase": "skip", "episode": slowWatch.episode, "trigger": "manual", "reason": reason,
                         "wifi": wifiBusy, "dfu": io.dfuBusy()])
          }
        }
        // nor Wi-Fi before the first coverage: it would send what the server has (the review of #428); a failed one is heard
        if xfer == nil && wifiNext && !(asking && !heard) { wifiNext = false; try wifi() }
        if xfer == nil && io.now() >= quietUntil {
          if needList || recording && listing.open == 0 && io.now() - listedAt > 10_000 { listing = try list() }
          if !asking && io.now() - coverAt >= BeanSync.coverMs { askCover() }
          if let a = answer { answer = nil; asking = false; heard = true; cover(a.c) }
          let open = listing.open
          // the backlog waits for the first coverage (what the server has is not read), live does not (11-24: the link's
          // thread held up to 10 s by it twice, iOS then suspended the app)
          let x: Xfer? = recording && open != 0 && io.now() >= liveAgain ? plan(open) : recording || wifiNext || asking && !heard ? nil : backlog()
          if let x { try begin(x) } else { state = ["code": "beanIdle"] }
        }
        let quiet = quietUntil - io.now()
        if let f = try next(xfer == nil && quiet > 0 ? quiet : 1000) { try take(f) }
        if let x = xfer, x.cut {
          complete(x, 0)
          if let g = files[x.file].flatMap(gap), g <= x.from { missed(x) }
          throw Again(description: "file \(x.file): the rest is here already")
        }
        if let x = xfer, x.live && !x.realtime && !x.watched && io.watched() {  // the live page opened
          let at = x.last >= 0 ? x.last + 1 : x.from
          let behind = edge(x.file) - at
          if behind > BeanSync.watchedGapUnits {
            flush()
            log("bean_xfer", "实时页开了：实时文件 \(x.file) 补到单元 \(at)，离实时还差 \(behind * Bean.frameMs / 1000) s，" +
                "超过 1 分钟：断开重连再定，没取的留在豆子上", fields: ["file": x.file, "realtime": false, "reason": "watched_abort",
                "from": at, "hole_units": behind, "hole_ms": behind * Bean.frameMs, "watched": true])
            throw Again(description: "file \(x.file): the live page opened \(behind) units behind")
          }
        }
        if let x = xfer, x.live && x.realtime && x.watched && x.first >= 0 && !io.watched(),  // the page closed
           let f = files[x.file], let g = gap(f), g < x.first {  // a hole live_now left: the next start fills it
          let hole = (f.have.first { $0.0 > g }?.0 ?? x.first) - g
          flush()
          log("bean_xfer", "实时页关了：实时文件 \(x.file) 单元 \(g) 起缺 \(hole * Bean.frameMs / 1000) s，断开重连去补",
              fields: ["file": x.file, "realtime": true, "reason": "watched_end", "from": g, "hole_units": hole,
                       "hole_ms": hole * Bean.frameMs, "watched": false])
          throw Again(description: "file \(x.file): the live page closed, a hole from \(g)")
        }
        if let x = xfer, case let (behind, pace)? = slow(x) {
          flush()
          let unitsS = pace * 1000 / Double(Bean.frameMs)
          let ps = io.phoneState()
          observeBleRate(unitsS, windowMs: 60_000, now: io.now(), phoneState: ps)
          fills[x.file] = (BeanSync.tries, io.now())
          log("bean_xfer", "实时文件 \(x.file) 补读 1 分钟没追近：读到单元 \(x.last)，离实时还差 \(behind * Bean.frameMs / 1000) s，" +
              "读速 \(String(format: "%.2f", pace)) 倍：这个文件改实时读，缺的停录后补", "warn",
              ["file": x.file, "realtime": false, "reason": "too_slow", "from": x.last + 1, "hole_units": behind,
               "hole_ms": behind * Bean.frameMs, "pace": (pace * 100).rounded() / 100, "watched": x.watched]
                .merging(diag(unitsS, phoneState: ps)) { $1 })
          let plan = pendingAutoReconnect
          pendingAutoReconnect = nil
          throw Again(description: "file \(x.file): read at \(pace) of real time, \(behind) units behind", slowReconnect: plan)
        }
        let now = io.now()
        if paused { liveSeen = now }
        if (recording || xfer?.live == true) && !paused && liveFile != 0 && now - liveSeen > 30_000 {
          flush()
          if !liveStalled { log("bean_stall", "实时文件 \(liveFile) 30 s 没收到单元，断开重连", "warn", ["file": liveFile]) }
          liveStalled = true
          if let x = xfer, x.units == 0 { missed(x) }
          throw Again(description: "file \(liveFile): no audio for 30 s")
        }
        if let x = xfer {  // the bean did not answer, or a transfer stopped: on with the next
          if x.key == nil && now - x.at > 15_000 { failed(x, "no answer") }
          // the bean cannot be stopped mid-file: a new connection starts it afresh, no stray units of this file then go
          // to the next one's. Any read: a live one too once the bean stopped (liveFile 0, the guard above off: the review's
          // window, a read from behind not yet within 10 s of live at the stop)
          else if (!x.live || liveFile == 0) && now - x.seen > 30_000 {
            complete(x, -1, "；30 s 没收到单元，断开重连")
            if x.units == 0 { unreadable(x) }
            throw Again(description: "file \(x.file): no audio for 30 s")
          }
        }
        if xfer == nil && now - askedAt > 60_000 {  // not during a transfer: its pushes say battery and charging
          askedAt = now
          let p = try ask(Bean.info(), 0x0101).payload
          rawInfo(p)
          let info = try Bean.info(p)
          if info["recording"] as? Bool == true && !recording { needList = true }
          hw = info
        }
        if now - settled >= 5000 { settled = now; settle(); owe(); if xfer == nil && !recording { try prune() } }
        if now - reported >= 60_000 {
          reported = now
          let linkInfo = link(now)
          io.report(hw.merging(owed) { $1 }.merging(xfer?.lag.map { ["live_lag_s": $0 / 1000] } ?? [:]) { $1 }.merging(linkInfo) { $1 })
          if let plan = pendingAutoReconnect {
            pendingAutoReconnect = nil
            flush(); xfer = nil
            throw Again(description: "BLE slow reconnect (auto, ep \(plan.episode), delay \(plan.delayMs) ms)", slowReconnect: plan)
          }
        }
      }
    }
  }

  /// The owner, 10-26: a bean connected records. Its answer only echoes the command (01 9c, 10-25); it has started once
  /// its new file comes (1A/06, 850 ms on, 10-25) or its button's state says so (take()). Not asked again in the
  /// connection; never stopped by the app, paused only when the person asks (pause()).
  /// auto false: an agent's ask (debug()), whatever BeanDebug.autoStart says.
  private func start(auto: Bool = true) throws {
    if auto && !BeanDebug.autoStart { return log("bean_start", "调试接口关了自动开始录音：这次不开始", fields: ["auto_start": false]) }
    let why: String
    do {
      _ = try ask(Bean.startFrame(), Bean.startCmd, 3000)
      let until = io.now() + 3000
      while !recording, let f = try next(until - io.now()) { try take(f) }
      if recording { log("bean_start", "自动开始录音"); return }
      why = "答了，3 s 内没开始录新文件"
    } catch let e as Gone { throw e } catch let e as Again { throw e } catch { why = "\(error)" }
    log("bean_start", "自动开始录音没成功（\(why)），这次连接不再试", "warn")
  }

  /// 暂停 from the lock screen or the notification (SU-776), as on Android (Bean.kt): the bean's own pause (18/82 02)
  /// for `s` seconds, then its start (18/82 01) from the session that sees the time pass (loop()); `s` 0: the start now.
  /// Only a recording bean pauses. The bean keeps no time: a connection after a kill starts it as ever (startDone); a
  /// failed start at the end is tried again every 10 s (more recorded rather than less). Its 18/82 state answer clears
  /// the time (take()).
  private func pause(_ s: Int) throws {
    do {
      if s > 0 {
        guard recording else { return log("pause", "豆子没在录音，不暂停", "warn") }
        keepPause(io.now() + Int64(s) * 1000)  // first: an answer lost after the bean paused still has it resumed
        pausing = true
        defer { pausing = false }
        _ = try ask(Bean.pauseFrame(), Bean.startCmd, 3000)
        pausedNow(true)  // ask() took the answer: no button state comes for it
        log("pause", "暂停录音 \(s % 60 == 0 ? "\(s / 60) 分钟" : "\(s) 秒")", fields: ["s": s])
      } else if pausedUntil > 0 || paused {
        let due = pausedUntil > 0 && pausedUntil <= io.now()
        _ = try ask(Bean.startFrame(), Bean.startCmd, 3000)
        pausedNow(false)
        keepPause(0)
        log("resume", due ? "暂停到时，恢复录音" : "恢复录音")
      }
    } catch let e as Gone { throw e } catch let e as Again { throw e } catch {
      if s > 0 { keepPause(io.now()) }  // it may have paused all the same: START in 10 s, harmless if it records
      pauseTryAt = io.now() + 10_000
      log("pause", "\(s > 0 ? "暂停" : "恢复录音")没成（\(error)）", "warn")
    }
  }

  /// The bean paused (true) or records again (false): its button's state, or the app's pause and its end.
  private func pausedNow(_ on: Bool) {
    if on && !paused { pausedAt = io.now() }
    if !on && paused { liveSeen = io.now(); files[listing.open]?.pausedMs += io.now() - pausedAt }
    paused = on
  }

  private func keepPause(_ until: Int64) { if pausedUntil != until { pausedUntil = until; io.pauseKeep(until) } }

  /// An ask of the debug interface (BeanDebug, SU-710), taken once no transfer is under way: one under way stops first
  /// (the link goes, as for Wi-Fi; the next session takes the ask). read: a file from a unit (to `to`, -1 its end) over
  /// BLE now, or over Wi-Fi (wifi() with it alone), what the phone or the server has not looked at, its units uploaded
  /// unless upload is false; record: the bean's recording on or off; delete: a file off the bean, whatever the server
  /// has. The agent asked for each: nothing is put back after it. Each one's outcome in the log (bean_debug).
  private func debug(_ a: [String: Any]) throws {
    let what = a["do"] as? String ?? ""
    if let x = xfer { flush(); xfer = nil; throw Again(description: "debug \(what): the transfer of file \(x.file) stops") }
    BeanDebug.pop()
    func n(_ k: String) -> Int64? { (a[k] as? NSNumber)?.int64Value }
    func said(_ text: String, _ level: String? = nil, _ more: [String: Any] = [:]) {
      log("bean_debug", "调试接口：" + text, level, a.merging(more) { $1 })
    }
    do {
      switch what {
      case "read":
        guard let file = n("file") else { return said("读文件没给文件号", "warn") }
        BeanDebug.clearFrames()
        BeanDebug.clearWire()
        let from = max(0, n("from") ?? 0), to = n("to") ?? -1, keep = a["upload"] as? Bool ?? true
        let range = "文件 \(file) 单元 \(from) 起" + (to >= from ? "到 \(to)" : "到结尾") + (keep ? "" : "，不上传")
        if a["via"] as? String == "ble" {
          try begin(debugXfer(file, from, to, keep))
          said("蓝牙读\(range)")
        } else {
          debugRead = (file, from, to, keep); wifiNext = true
          wifiReopens = 0; wifiGot = 0; wifiTook = 0; wifiAway = false
          said("Wi-Fi 读\(range)" + (recording ? "；豆子在录音，Wi-Fi 快传要停录后才行" : ""), recording ? "warn" : nil)
        }
      case "record":
        if a["on"] as? Bool == true { try start(auto: false); return said("开始录音：\(recording ? "在录" : "没开始")") }
        stopping = true
        defer { stopping = false }
        let f = try ask(Bean.stopFrame(), Bean.startCmd, 3000)
        startDone = true  // stopped by hand: the app's own start waits for the link to go
        BeanDebug.autoStart = false  // and after it, until the interface closes (the owner: nothing put back after)
        said("停止录音：豆子答了（\(Bean.hex(f.payload))）")
      case "delete":
        guard let file = n("file") else { return said("删文件没给文件号", "warn") }
        deletable = [file]
        defer { deletable = [] }
        let f = try ask(Bean.delete(file, deletable), Bean.deleteCmd, 3000)
        forget(file)
        needList = true
        said("删了豆子上的文件 \(file)（\(Bean.hex(f.payload))）")
      default: said("不认识的动作 \(what)", "warn")
      }
    } catch let e as Gone { said("\(what) 途中蓝牙断了（\(e)）", "warn"); throw e }
    catch let e as Again { throw e }
    catch { said("\(what) 没成（\(error)）", "warn") }
  }

  private func debugXfer(_ file: Int64, _ from: Int64, _ to: Int64, _ keep: Bool) -> Xfer {
    let x = Xfer(file, false, from)
    x.debug = true; x.keep = keep
    if to >= from { x.until = to + 1 }  // cut once unit `to` is in (unit())
    return x
  }

  /// The session as the debug interface's /state shows it, at most once a second, while the interface is open.
  private func snap() {
    let t = io.monotonicNow()
    guard BeanDebug.on, t - snapAt >= 1000 else { return }
    snapAt = t
    BeanDebug.snapshot = [
      "at": io.now(), "state": state, "recording": recording, "open": listing.open, "over_wifi": overWifi,
      "listing": listing.files.map { ["file": $0.id, "ms": $0.ms] },
      "files": files.keys.sorted().map { id -> [String: Any] in
        let f = files[id]!
        return ["file": id, "total": f.total, "have": f.have.map { [$0.0, $0.1] }, "tries": f.tries, "wait": f.wait, "wifi_tries": f.wifiTries]
      },
      "wifi_read": ["units": wifiUnits, "dupes": wifiDupes, "again": wifiAgain, "new": wifiNew, "lost": wifiLost, "short": wifiShort],
      "xfer": xfer.map { ["file": $0.file, "from": $0.from, "first": $0.first, "last": $0.last, "units": $0.units, "dupes": $0.dupes,
                          "again": $0.again, "lost": $0.lost - $0.filled, "filled": $0.filled,
                          "live": $0.live, "realtime": $0.realtime, "debug": $0.debug, "upload": $0.keep] as [String: Any] } ?? NSNull(),
      "wifi": overWifi ? io.wifiState() : [:], "wifi_reopens": wifiReopens, "timeline": timeline.fields(io.bootNow(), io.heat())
        .merging(["info_raw": timeline.infoRaw ?? NSNull(), "info_raw_ms": timeline.infoAt ?? NSNull()]) { $1 },
    ]
  }

  /// Wi-Fi fast transfer (#431; by hand: the device page's button). The bean opens a hotspot of a new
  /// name (1A/05; its BLE goes, ws/soundcore), the phone joins it (io.wifiJoin) and reads what it lacks over its
  /// WebSocket as over BLE, into the same pieces (the same units, dated the same): the backlog, only while the bean is
  /// not recording (wifiRecording()). Then back to BLE (Again), whose next session turns the hotspot off (1A/02) in case
  /// it is on still.
  private func wifi() throws {
    defer { debugRead = nil }  // read once, whatever came of it
    debugEnd = nil; debugReasked = 0; wifiReconnected = 0; BeanDebug.stopWifi = false
    if debugRead != nil && !BeanDebug.on { return log("bean_debug", "调试接口关了：这次 Wi-Fi 读不做了") }
    if recording { return wifiRecording() }
    if io.away() {  // a new hotspot after a stop, BLE back with the app in the background: iOS would join none
      log("bean_wifi_skip", "App 在后台，不开新热点，结束快传，接着用蓝牙", fields: ["away": true, "reopens": wifiReopens])
      wifiNote = ["code": "beanWifiLeft"]
      wifiEnd("done", "fail")
      if !recording && pausedUntil <= io.now() { try start() }  // nobody on the page: the bean records again, as after a transfer that got all
      return
    }
    let battery = hw["battery"] as? Int
    log("bean_wifi_start", "开始 Wi-Fi 快传（\(wifiReopens > 0 ? "重开热点，第 \(wifiReopens) 次" : "手动")）：" +
        "电量 \(battery.map { "\($0)%" } ?? "?")，没在录音，积压 \(owed["backlog_s"] ?? 0) s",
        fields: ["reason": wifiReopens > 0 ? "reopen" : "manual", "reopens": wifiReopens, "battery": battery ?? NSNull(), "recording": recording, "open": listing.open,
                 "backlog_s": owed["backlog_s"] ?? 0, "files": listing.files.count])
    wifiNote = nil
    if needList {  // a file just closed: its length
      do { listing = try list() } catch {  // whatever it was, the page's step ends (not stuck at asked, its button off, the screen held)
        let gone = error is Gone
        log("bean_wifi_fail", gone ? "读文件列表时蓝牙断了（\(error)），没开热点" : "读文件列表没成（\(error)），没开热点", "warn",
            ["step": "list", "error": "\(error)"])
        wifiNote = gone ? ["code": "beanWifiGone"] : ["code": "beanWifiFailed", "detail": "\(error)"]; wifiEnd("done", "fail")
        throw error
      }
    }
    owe()
    if owed.isEmpty && debugRead == nil {  // nothing lacking (a minute or less behind live is none: owe()): 11-08 a second tap did one for nothing
      log("bean_wifi_skip", "没有积压，不开热点", fields: ["battery": battery ?? NSNull(), "recording": recording])
      wifiEnd("done", "none")
      if !recording && pausedUntil <= io.now() { try start() }  // the owner, 11-27: nothing to fetch ends the stop the tap needed, as one that got all
      return
    }
    if let battery, battery < 30 {  // the bean opens no hotspot below 30% (Feishu's manual), and it costs power
      log("bean_wifi_fail", "电量 \(battery)% 低于 30%，不开热点，接着用蓝牙", "warn", ["step": "battery", "battery": battery])
      wifiNote = ["code": "beanWifiLowBattery", "battery": battery]
      wifiEnd("done", "fail")
      return
    }
    wifiBattery = battery ?? NSNull()
    var r = [UInt8](repeating: 0, count: 12)
    for i in r.indices { r[i] = UInt8.random(in: 0...255) }
    let ssid = "LR-" + Bean.hex(Array(r[0..<4])), password = Bean.hex(Array(r[4...]))
    let t0 = io.monotonicNow()
    wifiAt(["step": "hotspot"])
    let a: Bean.Frame
    do { a = try ask(Bean.wifiOn(ssid, password), 0x1A05, 45_000) }
    catch let e as Gone {  // the bean dropped BLE for its hotspot before the answer came: not a link lost (a stop by hand holds)
      wifiOpen = true
      timeline.opened(io.bootNow(), io.now())  // most likely: its BLE went for it
      timeline.ended("fail", "问热点时蓝牙先断了")
      log("bean_wifi_fail", "问热点时蓝牙先断了（\(e)），没拿到地址，回蓝牙", "warn", ["step": "hotspot", "away": io.away()])
      wifiNote = ["code": "beanWifiNoHotspot"]
      if io.away() { wifiAway = true; wifiNote = ["code": "beanWifiLeft"] }  // nobody to tap again: BLE back starts the bean
      wifiEnd("back", "fail")  // the next session's wifiOff() says done
      throw Again(description: "BLE went while asking for the hotspot")
    } catch let e as Again { throw e }
    catch {
      log("bean_wifi_fail", "豆子没开热点（\(error)），接着用蓝牙", "warn", ["step": "hotspot"])
      wifiNote = ["code": "beanWifiNoHotspot"]; wifiEnd("done", "fail")
      return
    }
    wifiOpen = true
    let opened = io.monotonicNow() - t0
    guard let at = Bean.endpoint(a.payload) else {
      log("bean_wifi_fail", "豆子没开热点（回了 \(Bean.hex(a.payload))，状态 \(a.status)），接着用蓝牙", "warn",
          ["step": "hotspot", "ms": opened, "reply": Bean.hex(a.payload), "status": a.status])
      wifiNote = ["code": "beanWifiNoHotspot"]; wifiEnd("done", "fail")
      return
    }
    timeline.opened(io.bootNow(), io.now())
    let tl = timeline.fields(io.bootNow(), io.heat())  // the open's: here and at the join (Timeline.atJoin)
    log("bean_wifi_hotspot", "豆子开了热点 \(ssid)（\(opened) ms）：回复 \(Bean.hex(a.payload))，地址 \(at)",
        fields: ["ms": opened, "reply": Bean.hex(a.payload), "endpoint": at, "ssid": ssid].merging(tl) { $1 })
    if io.away() {  // the app went while the bean opened it: no join (iOS would refuse it), BLE's next session turns it off
      log("bean_wifi_fail", "热点开了，App 已在后台：不加入，回蓝牙", "warn", ["step": "hotspot", "away": true])
      wifiNote = ["code": "beanWifiLeft"]; wifiAway = true
      timeline.ended("fail", "热点开了，App 已在后台")
      wifiEnd("back", "fail")
      throw Again(description: "the app in the background: back to BLE")
    }
    overWifi = true; wifiUnits = 0; wifiDupes = 0; wifiAgain = 0; wifiNew = 0; wifiLost = 0; wifiShort = 0
    files.values.forEach { $0.wifiTries = 0 }
    state = ["code": "beanWifi"]
    wifiAt(["step": "join", "try": 1])  // io.wifiJoin says its tries and the socket's
    var t1 = io.monotonicNow(), why = "", rollover = false, note: String?
    Bean.Timeline.atJoin = tl
    do {
      try io.wifiJoin(ssid, password, a.payload)
      t1 = io.monotonicNow()
      wifiAt(["step": "transfer"])
      reader = Bean.Reader(); inbox = []
      why = try wifiLoop()
    } catch let e as Again { why = "豆子换了文件"; rollover = e.naturalRollover } catch { why = "\(error)"; note = (error as? Bean.Fail)?.note ?? "beanWifiFailed" }
    // joined late (BeanWifi.open()): a new hotspot, the page told nothing till they are all done. It counts in
    // wifiReopens with the reopens after a stop: one late past `tries` hotspots ends the transfer, BLE reads the rest
    if note == "beanWifiJoinLate" && wifiReopens < BeanSync.tries && debugRead == nil { wifiReopens += 1; wifiNext = true }
    else if wifiUnits == 0, let code = note ?? Bean.wifiEnds[why] { wifiNote = ["code": code, "detail": why] }
    // ended for the app in the background: the page says so even with units, and the bean records again once BLE is back
    if why == "App 进了后台" || ["beanWifiLeft", "beanWifiBackground"].contains(note ?? "") {
      wifiAway = true
      if wifiNote == nil { wifiNote = ["code": "beanWifiLeft"] }
    }
    if let x = xfer { complete(x, -1, "；Wi-Fi 快传结束") }
    overWifi = false; shrunk = []  // BLE's own rate from here
    io.wifiLeave()
    wifiEnded = io.monotonicNow()
    timeline.closed(io.bootNow(), io.now())
    let ms = max(1, wifiEnded - t1), kb = Int64(wifiUnits) * Int64(Bean.unit) / 1024
    let audio = Int64(wifiUnits) * Bean.frameMs, x = Double(audio) / Double(ms)
    let fresh = Int64(wifiNew) * Bean.frameMs / 1000  // what the backlog went down by (11-11 14:01: 87% had)
    let q = queued().count  // what is still to go up: the bean gives faster than the phone uploads (11-08: 200× vs 40×)
    log("bean_wifi_done", "Wi-Fi 快传结束（\(why)）：\(wifiUnits) 个单元（\(audio / 1000) s 音频，手机没有的 \(fresh) s，已有的 \(wifiDupes) 个，" +
        "豆子重发的 \(wifiAgain) 个，跳过没补的 \(wifiLost) 个，没来的 \(wifiShort) 个），\(kb) KB，用时 \(ms / 1000) s，" +
        String(format: "%.0f KB/s，%.1f 倍实时", Double(kb) * 1000 / Double(ms), x) + "；上传队列还有 \(q) 块", wifiUnits == 0 ? "warn" : nil,
        // uploading, dupes has the units sent again too; lost: skipped and not sent later; short: complete()'s only
        ["why": why, "units": wifiUnits, "dupes": wifiDupes, "again": wifiAgain, "new": wifiNew, "lost": wifiLost, "short": wifiShort, "new_s": fresh, "kb": kb, "ms": ms, "kbps": Double(kb) * 1000 / Double(ms), "x": x, "queued": q])
    if wifiUnits > 0 { wifiGot += wifiUnits; wifiTook += ms }
    timeline.ended(wifiUnits == 0 ? "fail" : why == "都取到了" ? "all" : "part", why)
    // a new hotspot next (wifiLoop()): not over yet, the page goes on (the next session's wifiOff() leaves it)
    if wifiNext { wifiAt(["step": "reopen"]) } else { wifiEnd("back", wifiUnits == 0 ? "fail" : why == "都取到了" ? "all" : "part") }
    throw Again(description: "Wi-Fi transfer over: \(why)", naturalRollover: rollover)
  }

  /// wifi()'s transfers, one at a time as over BLE, until the backlog is in or the bean records. The reason they ended.
  private func wifiLoop() throws -> String {
    var at = io.monotonicNow(), was = 0, shown: Int64 = 0
    var awaySince: Int64?  // when the app went to the background, while it is there
    while true {
      let t = io.monotonicNow()
      if t - shown >= 1000 { shown = t; io.fastProgress(syncDoneKb, syncTotalKb) }
      if io.wifiAsked() { log("bean_wifi_ask", "已在 Wi-Fi 快传，这次请求忽略") }  // not kept for after it (11-08)
      if t - at >= 10_000 {  // progress: what came in the last 10 s, and the upload queue (does it drain meanwhile?)
        let n = wifiUnits - was, kbps = Double(n * Bean.unit) / 1.024 / Double(t - at), x = Double(Int64(n) * Bean.frameMs) / Double(t - at)
        log("bean_wifi_progress", String(format: "Wi-Fi 快传：共 %d 个单元（已有的 %d 个），近 10 s %.0f KB/s，%.1f 倍实时，", wifiUnits, wifiDupes, kbps, x) +
            "文件 \(xfer?.file ?? 0) 到单元 \(xfer?.last ?? -1)，上传队列 \(queued().count) 块",
            fields: ["units": wifiUnits, "dupes": wifiDupes, "kb": Int64(wifiUnits) * Int64(Bean.unit) / 1024, "kbps": kbps, "x": x, "file": xfer?.file ?? 0,
                     "seq": xfer?.last ?? -1, "lag_s": xfer?.lag.map { $0 / 1000 } ?? NSNull(), "queued": queued().count])
        at = t; was = wifiUnits
      }
      let why: String? = try autoreleasepool {
        // 12-09: the app in the background mid-transfer, iOS suspended it, the bean's hotspot on 6 h and no BLE: the
        // hotspot left while BeanLink's background task lasts (awayMs), and BLE asked for again. iOS 26's
        // continued-processing task (FastTask) keeps the app running: on to the end (12-14 P2: 140 s in the background,
        // L2: 4.6 min locked), unless iOS or the person stops it
        if io.away() {
          let kept = io.fastKept()
          if awaySince == nil {
            awaySince = t
            log("bean_wifi_bg", kept == .running ? "App 进了后台，有持续后台任务，快传接着走" : "App 进了后台，没有持续后台任务，快传最多再走 \(BeanSync.awayMs / 1000) s",
                fields: ["kept": "\(kept)", "units": wifiUnits])
          }
          if kept == .stopped || kept == .none && t - awaySince! >= BeanSync.awayMs { return "App 进了后台" }
        } else if let a = awaySince {
          log("bean_wifi_bg", "App 回到前台（在后台 \((t - a) / 1000) s），快传接着走", fields: ["ms": t - a, "units": wifiUnits])
          awaySince = nil
        }
        if recording { return "豆子开始录音，回蓝牙" }  // its button: it answers nothing over Wi-Fi then (wifiRecording())
        if BeanDebug.stopWifi { BeanDebug.stopWifi = false; return "调试接口停了快传" }
        if debugRead != nil && !BeanDebug.on { return "调试接口关了" }
        snap()
        if xfer == nil {
          if io.now() < quietUntil { if let f = try next(quietUntil - io.now()) { try take(f) }; return nil }
          if busy > 20 { return "豆子一直忙（code 4）" }
          if let r = debugRead {  // the debug interface's read alone (debug())
            if let debugEnd { return debugEnd }
            debugEnd = "调试读取未完成"
            try begin(debugXfer(r.file, r.from, r.to, r.keep))
            return nil
          }
          // a file Wi-Fi gave up on (tried()) is not had: BLE reads it after
          guard let x = backlog() else { return files.values.contains { $0.wifiTries > BeanSync.tries && gap($0) != nil } ? "Wi-Fi 上有文件取不全，留给蓝牙" : "都取到了" }
          try begin(x)
        }
        if let f = try next(1000) { try take(f) }
        guard let x = xfer else { return nil }
        if x.cut { complete(x, 0); return "调试读到了单元 \(x.until - 1)" }  // only a debug read has an `until` over Wi-Fi
        let now = io.now()
        // units came, then none: over Wi-Fi the bean sends far faster than real time, and 11-09 it stopped 16 units
        // short of the end, sending no 1A/0A either; a new hotspot or BLE fills what is left (no 30 s wait for nothing)
        let idle: Int64 = x.last >= 0 ? BeanDebug.stallMs : 30_000
        var lost = false  // a new socket did not come up: the stop as ever, now
        // SU-722: a new socket on the same hotspot, from the next unit (its header taken again), before the asks again,
        // reasks and the stall; at or above stall_s the stall comes first, so never. A second client joining or leaving
        // the hotspot stops the bean mid-file or right at the ask (12-14: no answer, the asks again on that socket
        // neither), so with no unit yet too. An ask's first unit (none yet, or none since a new socket) waited for 8 s at
        // least: the bean answers 2 s after an ask and its first unit came 2.3–4.3 s on (12-14 frame logs)
        let r = BeanDebug.reconnectMs, wait = x.last < 0 || x.reconnected > 0 ? max(r, 8000) : r
        // read to its end (no 1A/0A yet): nothing to ask a new socket for (it would answer 3, said as a read cut short)
        let end = files[x.file].map { $0.total >= 0 && x.last + 1 >= $0.total } ?? false
        // not in the background: iOS may suspend the app mid-way (12-14), the stop as ever then
        if r > 0 && !end && wait < idle && now - x.fresh > wait && wifiReconnected < BeanDebug.reconnects && awaySince == nil {
          wifiReconnected += 1
          let at = io.monotonicNow(), from = max(x.last + 1, x.from), waited = now - x.fresh, again = x.againSince
          let head = x.key != nil && !x.rekey  // the last ask's header came (the first, or the last new socket's)
          do {
            try io.wifiReconnect()
            let ms = io.monotonicNow() - at
            x.rekey = true; x.seen = io.now(); x.fresh = x.seen; x.againSince = 0; x.reconnected = x.seen
            reader = Bean.Reader(); inbox = []  // what the old socket sent and was not taken yet: not the new one's
            if x.key == nil { x.at = x.seen }  // unanswered: asked again 8 s after this ask, not the first
            log("bean_wifi_reconnect", "Wi-Fi 上文件 \(x.file) 到单元 \(x.last) 后 \(waited / 1000) s 没收到" + (again > 0 ? "新单元（只有重发的 \(again) 个）" : "单元") + "，同一个热点上新开 WebSocket（第 \(wifiReconnected) 次，\(ms) ms），从单元 \(from) 再要",
                "warn", ["file": x.file, "seq": x.last, "from": from, "reconnect": wifiReconnected, "ms": ms, "waited_ms": waited, "again_since": again, "head": head, "ok": true])
            try send(Bean.wifiTransfer(x.file, from * Int64(Bean.unit)))
            return nil
          } catch {
            log("bean_wifi_reconnect", "Wi-Fi 上文件 \(x.file) 到单元 \(x.last) 后新开 WebSocket 没成（第 \(wifiReconnected) 次，\(io.monotonicNow() - at) ms）：\(error)",
                "warn", ["file": x.file, "seq": x.last, "reconnect": wifiReconnected, "ms": io.monotonicNow() - at, "waited_ms": waited, "again_since": again, "head": head, "ok": false, "error": "\(error)"])
            lost = true
          }
        }
        if !lost && x.key == nil && now - x.at > 8000 {  // ws/soundcore: 3 asks 8 s apart
          if x.asked < 3 {
            x.asked += 1; x.at = now
            log("bean_xfer", "补传文件 \(x.file) Wi-Fi 上 8 s 没回音，第 \(x.asked) 次再要", "warn",
                ["file": x.file, "from": x.from, "asked": x.asked, "recording": recording])
            try send(Bean.wifiTransfer(x.file, x.from * Int64(Bean.unit)))
            return nil
          }
          failed(x, "Wi-Fi 上要了 \(x.asked) 次都没回音（同热点重连已用 \(wifiReconnected) 次）")
          return "豆子没回音"
        }
        guard lost || now - x.seen > idle else { return nil }
        if !lost && x.debug && debugReasked < BeanDebug.reasks {  // SU-722: does the bean go on, asked again on the same socket?
          debugReasked += 1
          x.rekey = true; x.seen = now
          let from = max(x.last + 1, x.from)  // none came: from where it was asked, not unit 0
          log("bean_debug", "Wi-Fi 上文件 \(x.file) 到单元 \(x.last) 后 \(idle / 1000) s 没收到单元，在同一个 WebSocket 上从单元 \(from) 再要（第 \(debugReasked) 次）",
              "warn", ["file": x.file, "seq": x.last, "from": from, "reask": debugReasked].merging(io.wifiState()) { $1 })
          try send(Bean.wifiTransfer(x.file, from * Int64(Bean.unit)))
          return nil
        }
        let waited = (lost ? now - x.seen : idle) / 1000  // a new socket that did not come up: as long as it was
        complete(x, -1, "；\(waited) s 没收到单元")
        // the bean's, not iOS's: 11-23 the phone still on the hotspot (its address, the socket ready) and the same socket's
        // ask unanswered; 11-19/20 a new socket on the same hotspot 0 of 5 (TLS errors, or up and no 1A/07 answered); a new
        // hotspot right after a stop sent each time (6 of 6, by hand). So the hotspot off and a new one (the next session:
        // 1A/02, then wifi(); iOS asks the person again, the name being new), while each hotspot brings units new to
        // the phone (none: it ends), up to `reopens` since the last tap
        let reopen = debugRead == nil && wifiUnits > wifiDupes && wifiReopens < BeanDebug.reopens
        if reopen { wifiReopens += 1; wifiNext = true }
        log("bean_wifi_stall", "Wi-Fi 上文件 \(x.file) 到单元 \(x.last) 后 \(waited) s 没收到单元（同热点重连已用 \(wifiReconnected) 次），" +
            (reopen ? "关掉热点，新开一个再要（第 \(wifiReopens) 次）" : "结束快传"), "warn",
            ["file": x.file, "seq": x.last, "units": x.units, "new": wifiNew, "reopen": reopen, "reopens": wifiReopens, "reconnects": wifiReconnected,
             "head": x.key != nil && !x.rekey]
              .merging(io.wifiState()) { $1 })
        return "\(waited) s 没收到单元"
      }
      if let why { return why }
    }
  }

  /// No fast transfer while the bean records: over Wi-Fi it answers no 1A/07 then, for the file it records or a closed one
  /// (11-08 22:36, 23:41, 11-09 10:12: three asks each, nothing; stopped, 11-08 21:26, the first answered), and Anker's
  /// SDK demo refuses it (「正在录音中，无法传输文件」). BLE goes on live.
  private func wifiRecording() {
    log("bean_wifi_skip", "豆子在录音，Wi-Fi 快传要停录后用；接着用蓝牙", fields: ["recording": true, "backlog_s": owed["backlog_s"] ?? 0])
    wifiNote = ["code": "beanWifiRecording"]
    wifiEnd("done", "fail")
  }

  /// Between sessions (BeanLink's thread, finding the bean): a fast transfer waiting for BLE at asked, reopen or back
  /// for `wifiWaitMs` ends, the page says why; the next session is an ordinary one, its wifiOff() turns a hotspot off
  func wifiWait() {
    guard var step = wifiStep, let s = step["step"] as? String, ["asked", "reopen", "back"].contains(s) else { waiting = nil; return }
    let now = io.monotonicNow()
    guard let w = waiting, w.step == s else { waiting = (s, now); return }
    guard now - w.since >= BeanSync.wifiWaitMs else { return }
    waiting = nil; wifiNext = false; _ = io.wifiAsked()  // no hotspot asked for when it comes back
    log("bean_wifi_fail", "快传停在 \(s) 等蓝牙 \(BeanSync.wifiWaitMs / 1000) s 没等到豆子，结束这次快传，之后照常用蓝牙连" +
        (wifiOpen ? "（连回后先关热点）" : ""), "warn", ["step": "wait", "at": s, "ms": now - w.since, "hotspot": wifiOpen])
    var note: [String: Any] = ["code": "beanWifiNoBle"]
    if s != "asked" { note["before"] = wifiNote }  // this tap's own failure said first, what to do about it kept (asked: the last tap's)
    wifiNote = note
    switch s {
    case "back":  // how it ended kept; one that got all ends the stop it needed, BLE just came back late (wifiOff())
      step["step"] = "done"; wifiStep = step
      if step["end"] as? String == "all" || wifiAway { startDone = false }
    case "asked": wifiStep = ["step": "done", "end": "fail"]  // nothing got this tap (wifiGot is the last one's)
    default: wifiEnd("done", "fail")
    }
  }

  /// The device page's step (wifiStep), with the hotspot anew it is at since the tap (reopen: 0 the tap's own)
  func wifiAt(_ step: [String: Any]) { wifiStep = step.merging(["reopen": wifiReopens]) { $1 } }

  /// How the tap's fast transfer ended: all its hotspots' audio and time. One that got some ended all (nothing left) or
  /// part, whatever the last hotspot did.
  private func wifiEnd(_ step: String, _ end: String) {
    wifiAt(["step": step, "end": wifiGot == 0 ? end : ["all", "none"].contains(end) ? "all" : "part",
            "s": Int64(wifiGot) * Bean.frameMs / 1000, "ms": wifiTook])
  }

  /// After a fast transfer: the hotspot off, in case it is on still.
  private func wifiOff() throws {
    let back = wifiEnded > 0 ? io.monotonicNow() - wifiEnded : -1
    log("bean_wifi_back", "快传后蓝牙连回来了：离开热点后 \(back / 1000) s；电量 \(wifiBattery) → \(hw["battery"] ?? "?")%",
        fields: ["ms": back, "battery_before": wifiBattery, "battery": hw["battery"] ?? NSNull(), "recording": recording])
    if var w = wifiStep, w["step"] as? String == "back" {
      w["step"] = "done"; wifiStep = w
      // the owner, 11-27: one that got all ends the stop it needed, the bean records again; failed or part: held (tap again)
      if w["end"] as? String == "all" || wifiAway { startDone = false }  // left for the background: nobody to tap again
    }
    do {
      let f = try ask(Bean.wifiOff(), 0x1A02, 5000)
      timeline.closed(io.bootNow(), io.now())  // if the phone had not left it (the app went before the join)
      log("bean_wifi_off", "关了热点（1A/02，状态 \(f.status)，" + (f.payload.isEmpty ? "回复不带数据）" : "回复 \(Bean.hex(f.payload))）"),
          fields: ["reply": Bean.hex(f.payload), "status": f.status])
    } catch is Gone {  // the next session sends it again, up to `tries` in all: a bean that never answers blocks no BLE sync
      wifiOffs += 1
      if wifiOffs >= BeanSync.tries {
        log("bean_wifi_off", "关热点 \(wifiOffs) 次都没等到回复（蓝牙先断了），不再发 1A/02", "warn", ["tries": wifiOffs])
        wifiOpen = false; wifiOffs = 0
      }
      // not a link lost (Gone would start the bean on the next connection): a stop by hand holds, as at 1A/05
      throw Again(description: "BLE went before 1A/02's answer")
    } catch { log("bean_wifi_off", "关热点没有回音（\(error)）", "warn", ["error": "\(error)"]) }
    wifiOpen = false; wifiOffs = 0  // only now: BLE gone before the answer, the next session sends 1A/02 again
  }

  private func clock() throws {
    let now = io.now()
    let tz = TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: Double(now) / 1000)) / 3600
    do { _ = try ask(Bean.clock(now / 1000, tz), 0x01A6, 3000) }
    catch let e as Gone { throw e }
    catch { log("bean_clock", "对时没有回音（\(error)），文件时间按豆子自己的钟", "warn") }
  }

  /// This bean's pieces still in the upload queue, by start (Uploader: <start>@<tag>.ogg).
  private func queued() -> [Int64] {
    let suffix = "@\(tag).ogg"
    return ((try? FileManager.default.contentsOfDirectory(atPath: chunks.path)) ?? [])
      .compactMap { $0.hasSuffix(suffix) ? Int64($0.dropLast(suffix.count)) : nil }
  }

  /// Every page of the bean's files: page by page until one adds none.
  private func list() throws -> Bean.Listing {
    var all: [Int64: Int64] = [:], order: [Int64] = []
    var open: Int64 = 0
    for page in 0..<64 {
      let l = try Bean.listing(try ask(Bean.list(page), 0x1A0E).payload)
      if page == 0 { open = l.open }
      let n = all.count
      for (id, ms) in l.files { if all[id] == nil { order.append(id) }; all[id] = ms }
      if all.count == n { break }
    }
    needList = false; listedAt = io.now()
    // listed at another length than when it went: the bean's clock gave a new file that id (a reset clock), read as any
    // other; one that holds no unit goes by the server's coverage after `tries` reads (unreadable())
    for id in order where gone[id].map({ all[id]! != $0 }) == true {
      log("bean_reuse", "文件 \(id) 删过（当时 \(gone[id]! / 1000) s），现在列出 \(all[id]! / 1000) s，长度不同：当新文件照常读", "warn",
          ["file": id, "was_ms": gone[id]!, "ms": all[id]!])
      gone[id] = nil; saveGone()
    }
    ghosts = Set(order.filter { gone[$0] != nil && $0 != open })
    // the files as listed, each time that changes (12-09: a deleted file listed again went unseen); the one recorded by its id
    let said = order.map { $0 == open ? [$0] : [$0, all[$0]!] }
    if said != listSaid {
      listSaid = said
      log("bean_list", order.isEmpty ? "豆子上没有文件" : "豆子上的文件：" + order.map {
        "\($0) \(all[$0]! / 1000) s" + ($0 == open ? "（在录）" : ghosts.contains($0) ? "（删过又列出）" : "") }.joined(separator: "，"),
          fields: ["files": order.map { [$0, all[$0]!] }, "open": open, "again": ghosts.sorted()])
    }
    // A just-closed file can be absent briefly. Keep its ranges until the server has every piece.
    let q = queued() + io.refused()
    for (id, f) in files where all[id] == nil && id != open &&
      (f.have.isEmpty || gap(f) == nil && !q.contains { $0 >= f.at(0) && $0 < f.at(f.total) }) {
      files[id] = nil
      if id * 1000 >= since {
        let missing = gap(f) != nil
        log("bean_gone", "文件 \(id) 已不在豆子上，" + (missing ? "手机还缺它的一部分" : "服务端都有了，清掉手机记录"), missing ? "warn" : nil, ["file": id])
      }
    }
    save()
    return Bean.Listing(files: order.filter { !ghosts.contains($0) }.map { (id: $0, ms: all[$0]!) }, open: open)
  }

  /// What the server has of the bean's closed files (GET /api/coverage; the owner, 11-23: only the first bind starts the
  /// account's audio, a later one is the bean handed between phones): had here too, so not read, not sent, and a file it
  /// has whole goes off the bean (prune()); audio begun before its first bind is not this account's (`since`). Of each span
  /// the server has, only what lies marginUnits in from both its ends counts as had (two phones' anchors apart): at worst
  /// a few seconds are read again, never one the server lacks taken as had. All it lacks is read, whatever its cause (a
  /// trim's silence too: once read it is had, not read again). No answer: as before, nothing skipped.
  private func cover(_ c: (bind: Int64, spans: [(Int64, Int64)])?) {
    let closed = listing.files.filter { $0.id != listing.open }
    let margin = BeanSync.marginUnits * Bean.frameMs
    guard let c else {
      if !coverFailed { log("bean_coverage", "问不到服务端已有哪些（离线，或服务端没有这个接口），照旧读、照旧删", "warn") }
      coverFailed = true
      return
    }
    coverFailed = false
    bind = c.bind; since = c.bind
    var got: Int64 = 0
    for e in closed where e.id * 1000 >= since {
      let f = files[e.id] ?? F(e.id * 1000)
      let n = f.total >= 0 ? f.total : e.ms / Bean.frameMs
      let was = covered(f)
      f.raw = c.spans.flatMap { units(f, $0.0, $0.1, n) }
      for r in c.spans.flatMap({ units(f, $0.0 + margin, $0.1 - margin, n) }) { add(f, r.0, r.1) }
      if covered(f) > was { files[e.id] = f; served.insert(e.id); got += covered(f) - was }
    }
    if got > 0 { save() }
    guard got > 0 || !coverSaid else { return }
    coverSaid = true
    let left = lacking(pending())
    log("bean_coverage", "服务端已有 \(c.spans.count) 段：豆子上 \(closed.count) 个录完的文件里，新算作已有 \(got * Bean.frameMs / 1000) s（不读、不传），" +
        "还缺 \(left * Bean.frameMs / 1000) s", fields: ["spans": c.spans.count, "files": closed.count, "had_s": got * Bean.frameMs / 1000,
        "lacking_s": left * Bean.frameMs / 1000, "first_bind": c.bind])
  }

  /// GET /api/coverage over the closed files, off the session's thread (io.detach()): cover() takes the answer.
  private func askCover() {
    coverAt = io.now()
    let closed = listing.files.filter { $0.id != listing.open }
    guard let hi = closed.map({ $0.id * 1000 + $0.ms }).max(), let lo = closed.map({ files[$0.id]?.at(0) ?? $0.id * 1000 }).min() else { return }
    let margin = BeanSync.marginUnits * Bean.frameMs
    asking = true
    let io = io  // held while it asks: the link may go meanwhile
    io.detach { [self] in
      // shortcut: files begun over a year before the newest (a bean's clock unset) are read as before; ask further if that matters
      var c: (bind: Int64, spans: [(Int64, Int64)])?, from = max(lo - margin, hi + margin - 12 * 31 * 86_400_000)
      repeat {  // the server answers 31 days at most at a time
        let to = min(from + 31 * 86_400_000, hi + margin)
        guard let p = io.coverage(from, to) else { c = nil; break }
        c = (p.bind, (c?.spans ?? []) + p.spans); from = to
      } while from < hi + margin
      answer = Answer(c: c)
    }
  }

  /// The units of `f` (of `n`) wholly in [a, b) (unix ms), by the anchors it is dated by: a range per anchor.
  private func units(_ f: F, _ a: Int64, _ b: Int64, _ n: Int64) -> [(Int64, Int64)] {
    let by = [(Int64(0), f.anchor)] + f.anchors
    return by.indices.compactMap { i in
      let (s0, t) = by[i], s1 = i + 1 < by.count ? by[i + 1].0 : n
      // before the anchor: the division rounds toward 0, up for a negative a - t, and lo is at least s0 ≥ 0 anyway
      let lo = max(s0, (a - t + Bean.frameMs - 1) / Bean.frameMs), hi = min(s1, (b - t) / Bean.frameMs)
      return lo < hi ? (lo, hi) : nil
    }
  }

  /// The oldest file begun since the bean was added here that this phone lacks units of.
  private func pending() -> [(id: Int64, ms: Int64)] {
    listing.files.filter { $0.id * 1000 >= since && $0.id != listing.open && (files[$0.id].map { !done($0) } ?? true) }.sorted { $0.id < $1.id }
  }

  /// Units of these files the phone lacks.
  private func lacking(_ p: [(id: Int64, ms: Int64)]) -> Int64 {
    p.reduce(Int64(0)) { acc, e in
      acc + (files[e.id].map { f in max(0, (f.total >= 0 ? f.total : e.ms / Bean.frameMs) - covered(f)) } ?? e.ms / Bean.frameMs)
    }
  }

  private func backlog() -> Xfer? {
    let p = pending()
    if p.isEmpty {
      if caught > 0 { log("sync", "补传 \(caught * Int64(Bean.unit) / 1024) KB，用时 \((io.now() - caughtSince) / 1000) s") }
      caught = 0; syncDoneKb = 0; syncTotalKb = 0
      return nil
    }
    if caught == 0 { caughtSince = io.now() }
    let left = lacking(p)
    syncTotalKb = (caught + left) * Int64(Bean.unit) / 1024; syncDoneKb = caught * Int64(Bean.unit) / 1024
    // holes first, margins last (hole()): on BLE once no file has a hole, the bean idle; never over Wi-Fi (on to the end)
    // A live read can run past the listed duration. Verify its header, but only after
    // fetching likely missing audio: each header-only cut costs a BLE reconnect.
    let candidates = p.filter { e in files[e.id].map { hole($0) != nil } ?? true }
    let real = candidates.first { e in
      guard let f = files[e.id], f.total < 0, e.ms > 0 else { return true }
      return (gap(f) ?? 0) < e.ms / Bean.frameMs
    } ?? candidates.first
    if overWifi && real == nil { return nil }
    guard let w = overWifi ? widest(p) : real.map({ ($0.id, files[$0.id].flatMap(hole) ?? 0) }) ?? (p[0].id, files[p[0].id].flatMap(gap) ?? 0)
    else { return nil }
    let (id, from) = w
    let f = files[id]
    // read live only, its length never came (11-19: code 2 four times, asked where the phone's units end; the review:
    // past its end): from the phone's last unit, so the header says it, and one the phone has whole is so (deleted then)
    guard let f, f.total < 0, from > 0 else { return Xfer(id, false, from) }
    // The listing is a seek hint only. Never infer completion or deletion from it.
    let listed = (p.first { $0.id == id }?.ms ?? 0) / Bean.frameMs
    let probe = !overWifi && listed > 0 && from > listed ? listed - 1 : from - 1
    return Xfer(id, false, f.fromStart ? 0 : probe)
  }

  /// Over Wi-Fi the bean sends on to the file's end, units the phone has too (header()): the file and unit the widest hole
  /// of these begins at, the older on a tie (11-24: each hotspot went on an old file's first 4 s, cover()'s margin, then
  /// 6 h of units had, while 4.5 h lacking waited in the newest two). A file of unknown length is as long as listed.
  /// None, no hole but margins (hole() has one in a file of unknown length): those are BLE's (backlog()).
  private func widest(_ p: [(id: Int64, ms: Int64)]) -> (Int64, Int64)? {
    var best: (Int64, Int64)?, most: Int64 = 0
    for e in p {
      guard let f = files[e.id] else { if e.ms / Bean.frameMs > most { most = e.ms / Bean.frameMs; best = (e.id, 0) }; continue }
      let n = f.total >= 0 ? f.total : e.ms / Bean.frameMs
      var at: Int64 = 0
      for r in (f.have + f.raw).sorted(by: { $0.0 < $1.0 }) + [(n, n)] {  // margins are no hole (hole())
        if r.0 - at > most { most = r.0 - at; best = (e.id, at) }
        at = max(at, r.1)
      }
    }
    return best
  }

  /// What of the bean's recording this phone lacks (the owner, 11-07: the app said 已同步 with 42 min on the bean, held
  /// back by the live page), in the status and its reports: `backlog_s`, how long until it is all here at the rate it
  /// went down lately (`backlog_eta_s`) and why it waits (`backlog_held`: `live`, the live
  /// page is open, plan()'s live_now; `recording`, it goes after the bean stops: files closed meanwhile, a file read
  /// live only); none: being read. A minute or less behind is no backlog (watchedGapUnits: the live page's own line).
  private func owe() {
    let open = recording ? listing.open : 0
    var now: Int64 = 0  // units of the file being recorded, begun since the bean was added here
    if open != 0 && open * 1000 >= since { now = max(0, edge(open) - (files[open].map(covered) ?? 0)) }
    if now <= BeanSync.watchedGapUnits { now = 0 }
    let closed = lacking(pending())
    // closed files given up for a day (tried()): out of pending(), still lacking (11-19's file said 已同步)
    let stuck = lacking(listing.files.filter { e in e.id * 1000 >= since && e.id != listing.open &&
      files[e.id].map { gap($0) != nil && io.now() < $0.wait } == true })
    // the rate is the backlog's own over 1–3 min, reconnects and units had included (11-23 11:25: 3.3 times real time,
    // one read's speed said 6–10; after Wi-Fi, Wi-Fi's 116)
    let t = io.now()
    shrunk = shrunk.filter { t - $0.0 <= 180_000 } + [(t, now + closed)]
    let (at, was) = shrunk[0]
    let rate = t - at >= 60_000 ? Double((was - now - closed) * Bean.frameMs) / Double(t - at) : nil
    // the count alone (not fallback()'s 10 min): the chip says 等停录后补 while read live only, its realtime=0 retry is plan()'s
    counted = (now, recording ? closed : 0, recording ? 0 : closed, stuck, io.watched(), (fills[open]?.n ?? 0) >= BeanSync.tries, rate)
    let l = sync
    owed = l["owed_s"] as! Int64 > 0 ? ["backlog_s": l["owed_s"]!, "backlog_eta_s": l["eta_s"]!, "backlog_held": l["held"]!] : [:]
    if !(l["held"] is NSNull) || owed.isEmpty { shrunk = [] }  // the next catch-up measured afresh
  }

  /// The sync summary from the three facts (what the bean has, the phone has, the server has: units lacking, owe()),
  /// the fast transfer's step and the bytes of closed files read now; the one answer of the top bar's chip, the status
  /// panel, the device page and Android's notification (11-23: the chip said 补传中, the device page 已连接). Units
  /// lacking: `now` of the file being recorded, `closed` of files that wait for the bean to stop, `idle` of files read
  /// now (the bean stopped), `stuck` of files the bean would not give (tried again in a day); `live`: the recorded file
  /// is read live only (live_fallback); `rate`: s of it gone a s lately (owe()); `doneKb` / `totalKb`: closed files
  /// read now (the LR recorder's card too), `kbEta` its own end. Same table: fixtures/sync-ledger.json.
  /// phase: wifi (from the tap to Bluetooth back), catching (lacking: read now, or `held` back: live, recording), stuck
  /// (lacking only what the bean would not give), live (recording, all here), synced (not recording, all here).
  static func ledger(now: Int64, closed: Int64, idle: Int64, stuck: Int64, watched: Bool, live: Bool, rate: Double?,
                     recording: Bool, wifi: Bool, doneKb: Int64, totalKb: Int64, kbEta: Int64? = nil) -> [String: Any] {
    let s = (now + closed + idle) * Bean.frameMs / 1000
    // closed files wait for the stop whatever the page does (11-08: 3.5 h of one said 补传中)
    let held: String? = now > 0 && live || closed > 0 ? "recording" : now > 0 && watched ? "live" : nil
    // held, or under 6 s a minute (live, or a read not gaining on the recording): no end in sight, none said
    let eta: Int64? = s > 0 ? held == nil ? rate.flatMap { $0 >= 0.1 ? Int64(Double(s) / $0) : nil } : nil : totalKb > 0 ? kbEta : nil
    let phase = wifi ? "wifi" : s > 0 || totalKb > 0 ? "catching" : stuck > 0 ? "stuck" : recording ? "live" : "synced"
    return ["phase": phase, "owed_s": s, "eta_s": eta ?? NSNull(), "held": held ?? NSNull(),
            "stuck_s": stuck * Bean.frameMs / 1000, "done_kb": doneKb, "total_kb": totalKb]
  }

  /// The file being recorded, from where the phone lacks it (the owner, 10-27; Bean.kt's plan()). realtime=0 reads it
  /// from the offset at about twice real time, then goes on live with no end (10-27 probe); realtime=1 starts where the
  /// bean is, whatever the offset. While the live page is open a tail hole of up to a minute is read first, a longer
  /// one is left until the page closes (watched_end) and live starts now; else the holes go oldest first, each cut
  /// where a long stretch the phone has begins (rest(); the link goes, the next hole from its own offset), then the
  /// tail, which carries on live. A new file has no stretch here yet: read from unit 0.
  private func plan(_ open: Int64) -> Xfer {
    let f = files[open]
    let tail = f?.have.last?.1 ?? 0  // the first unit after the phone's latest stretch
    let lack = f.flatMap(gap) ?? tail  // all of it here (its length known): nothing older to fill, on from the tail
    let watched = io.watched()
    let now = edge(open)
    let mine = open * 1000 >= since  // a file begun before the bean was added here: live only, its start is not this phone's
    let fallback = fallback(open)  // realtime=0 came to nothing `tries` times: live, the holes after stop
    let x: Xfer
    if !mine || fallback { x = Xfer(open, true, tail, realtime: true) }  // not for the page: the page closing never ends it
    else if watched { x = Xfer(open, true, tail, realtime: now - tail > BeanSync.watchedGapUnits, watched: true) }
    else if let f, lack < tail { x = Xfer(open, true, lack); x.until = rest(f, lack) }
    else { x = Xfer(open, true, tail) }
    let older = x.from < tail
    let hole = older ? f!.have.first { $0.0 > x.from }!.0 - x.from : max(0, now - tail)
    let reason = mine && fallback ? "live_fallback" : x.realtime ? "live_now" : watched ? "tail_short" : older ? "fill_hole" : "fill_tail"
    let s = hole * Bean.frameMs / 1000
    let how: String
    switch reason {
    case "live_now": how = "直接实时（realtime=1）：" + (mine ? "实时页开着，尾部缺 \(s) s，超过 1 分钟，留到以后补" : "文件在豆子加到这台手机前就开始了")
    case "live_fallback": how = "直接实时（realtime=1）：realtime=0 取不到或追不上实时，这个文件改回实时，缺的停录后补"
    case "tail_short": how = "补尾部 \(s) s（realtime=0）：实时页开着，不超过 1 分钟，补上接着实时"
    case "fill_hole": how = "补前面的洞 \(s) s（realtime=0）" + (x.until > 0 ? "，单元 \(x.until) 起手机已有，到那里断开" : "，补完接着实时")
    default: how = "补尾部 \(s) s（realtime=0），补上接着实时"
    }
    log("bean_xfer", "实时文件 \(open) 从单元 \(x.from) 起" + how, fields: ["file": open, "realtime": x.realtime, "reason": reason,
        "from": x.from, "hole_units": hole, "hole_ms": hole * Bean.frameMs, "watched": watched])
    return x
  }

  /// A realtime=0 read of the file being recorded that does not gain on it never gets to live: 11-07/08 the bean sent it
  /// at 0.67 of real time for hours (one unit a notification, 33 a second; the same bean's closed files 5 times faster;
  /// nothing in 1A/07 sets a rate, iOS sets no connection interval for a central), the server's audio ever later. Each
  /// minute of such a read: (units behind, its pace) when still over a minute behind and no nearer than a minute before
  /// (then live_fallback: realtime=1, the holes after the stop), else nil.
  private func slow(_ x: Xfer) -> (Int64, Double)? {
    let now = io.now()
    guard x.live && !x.realtime && x.last >= 0 && !paused else { x.gainAt = 0; return nil }
    let behind = edge(x.file) - x.last - 1
    if x.gainAt == 0 { x.gainAt = now; x.gainBehind = behind; x.gainLast = x.last; return nil }
    if now - x.gainAt < 60_000 { return nil }
    let pace = Double((x.last - x.gainLast) * Bean.frameMs) / Double(now - x.gainAt)
    let stuck = behind > BeanSync.watchedGapUnits && behind >= x.gainBehind
    x.gainAt = now; x.gainBehind = behind; x.gainLast = x.last
    return stuck ? (behind, pace) : nil
  }

  /// What may slow a live read, logged with bean_lag and too_slow (11-08: 0.67 for hours, cause unknown; the owner's
  /// AirPods in call mode that day?): the phone's side (BeanIo.phoneState), the bean's battery and case, units a second.
  private func diag(_ unitsS: Double, phoneState: [String: Any]? = nil) -> [String: Any] {
    var d = phoneState ?? io.phoneState()
    for k in ["battery", "charge", "case_battery", "case_charging"] { d["bean_\(k)"] = hw[k] ?? NSNull() }
    d["units_s"] = (unitsS * 10).rounded() / 10
    return d
  }

  /// Remaining manual slow-BLE reconnect cooldown in seconds (0 when ready); safe to read from the UI thread.
  func slowReconnectCooldownLeftS() -> Int {
    let left = slowReconnectCooldownUntil - io.now()
    return left > 0 ? Int((Double(left) / 1000.0).rounded(.up)) : 0
  }

  private var wifiBusy: Bool {
    overWifi || wifiNext || (wifiStep.map { $0["step"] as? String != "done" } ?? false)
  }

  private func currentBleRate(_ now: Int64) -> Double {
    if xfer != nil && !overWifi && linkAt > 0 && now - linkAt >= 10_000 {
      return BeanSlowReconnect.round1(Double(linkUnits) * 1000.0 / Double(now - linkAt))
    }
    return slowWatch.unitsS
  }

  private func publishSlowState() {
    slowReconnectInFlight = slowReconnect.awaitingReconnect != nil
    slowReconnectCooldownUntil = slowReconnect.cooldownUntil
    if var s = slowWatch.state {
      s["reconnect_cooldown_until"] = slowReconnect.cooldownUntil
      s["reconnecting"] = slowReconnect.awaitingReconnect != nil
      s["auto_attempted"] = slowReconnect.lastAutoEpisode >= slowWatch.episode
      bleSlow = s
    } else {
      bleSlow = nil
    }
  }

  private func logSlowReconnectStart(_ p: BeanSlowReconnect.Plan) {
    let delayS = BeanSlowReconnect.round1(Double(p.delayMs) / 1000.0)
    log("bean_ble_slow_reconnect",
        "蓝牙持续 0.67× 慢速，发起拆链延迟重连（\(p.trigger == .auto ? "自动" : "手动")，第 \(p.episode) 段）：当前 \(String(format: "%.1f", p.rateBefore)) u/s，计划等待 \(String(format: "%.1f", delayS)) s",
        fields: ["phase": "start", "attempt_id": p.id, "episode": p.episode, "trigger": p.trigger.rawValue,
                 "rate_before": p.rateBefore, "delay_s": delayS,
                 "car_audio": p.carAudio, "watched": p.watched, "recording": p.recording])
  }

  private func logSlowReconnectOutcome(_ o: BeanSlowReconnect.Outcome) {
    let p = o.plan
    let delayS = BeanSlowReconnect.round1(Double(o.actualDelayMs) / 1000.0)
    let plannedS = BeanSlowReconnect.round1(Double(p.delayMs) / 1000.0)
    let reconnectMs = max(Int64(0), o.reconnectedAt - p.initiatedAt)
    log("bean_ble_slow_reconnect",
        "蓝牙慢速拆链重连结果（\(p.trigger == .auto ? "自动" : "手动")，第 \(p.episode) 段）：\(String(format: "%.1f", p.rateBefore)) → \(String(format: "%.1f", o.rateAfter)) u/s（\(o.recovered ? "已恢复" : "仍受限")）",
        o.recovered ? nil : "warn",
        ["phase": "outcome", "attempt_id": p.id, "episode": p.episode, "trigger": p.trigger.rawValue,
         "rate_before": p.rateBefore, "rate_after": o.rateAfter, "recovered": o.recovered,
         "delay_s": delayS, "planned_delay_s": plannedS,
         "held_after_cancel": o.heldAfterCancel ?? NSNull(),
         "held_before_reconnect": o.heldBeforeReconnect ?? NSNull(),
         "held_released_ms": o.heldReleasedMs ?? NSNull(),
         "aborted": o.abortedWhy ?? NSNull(),
         "car_audio": p.carAudio, "watched": p.watched,
         "car_audio_after": o.carAudioAfter, "watched_after": o.watchedAfter,
         "recording": p.recording, "window_ms": o.windowMs, "reconnect_ms": reconnectMs])
  }

  /// Called by BeanLink right after the 15–25 s teardown wait finishes and before `find()` reconnects.
  func slowReconnectWaited(heldAfterCancel: Bool?, heldBeforeReconnect: Bool?, heldReleasedMs: Int64?,
                           actualDelayMs: Int64, abortedWhy: String?) {
    guard let pending = slowReconnect.noteWait(heldAfterCancel: heldAfterCancel,
                                               heldBeforeReconnect: heldBeforeReconnect,
                                               heldReleasedMs: heldReleasedMs,
                                               actualDelayMs: actualDelayMs,
                                               abortedWhy: abortedWhy) else { return }
    publishSlowState()
    let p = pending.plan
    let delayS = BeanSlowReconnect.round1(Double(actualDelayMs) / 1000.0)
    let plannedS = BeanSlowReconnect.round1(Double(p.delayMs) / 1000.0)
    let heldDesc = heldBeforeReconnect.map { $0 ? "held=true" : "held=false" } ?? "held=?"
    log("bean_ble_slow_reconnect",
        "蓝牙慢速拆链等待结束（\(p.trigger == .auto ? "自动" : "手动")，第 \(p.episode) 段）：等待 \(String(format: "%.1f", delayS)) s，\(heldDesc)" +
          (abortedWhy.map { "，提前结束：\($0)" } ?? "") + "，开始重连",
        fields: ["phase": "reconnect", "attempt_id": p.id, "episode": p.episode, "trigger": p.trigger.rawValue,
                 "rate_before": p.rateBefore, "planned_delay_s": plannedS, "delay_s": delayS,
                 "held_after_cancel": heldAfterCancel ?? NSNull(),
                 "held_before_reconnect": heldBeforeReconnect ?? NSNull(),
                 "held_released_ms": heldReleasedMs ?? NSNull(),
                 "aborted": abortedWhy ?? NSNull(),
                 "car_audio": p.carAudio, "watched": p.watched, "recording": p.recording])
  }

  /// How the BLE link goes, with each status (11-20: a live read at 0.67 of real time for an hour, front or back, then
  /// three times as fast for ten minutes in the same connection, the trigger not in the status): units a second since
  /// the transfer began or the last status (50: real time), what is read, the live page, the phone's side
  /// (BeanIo.phoneState), its notifications, and how far a live read is from the bean (live_lag_s only comes once it has
  /// been within 10 s). None without a BLE transfer.
  private func observeBleRate(_ unitsS: Double, windowMs: Int64, now: Int64, phoneState ps: [String: Any]) {
    let carAudio = BeanSlowReconnect.isCarAudio(ps)
    let watched = io.watched()
    if let outcome = slowReconnect.observePostRate(unitsS: unitsS, windowMs: windowMs, carAudio: carAudio, watched: watched, now: now) {
      logSlowReconnectOutcome(outcome)
    }
    let changed = slowWatch.observe(unitsS: unitsS, windowMs: windowMs, now: now)
    if changed {
      log("bean_ble_slow",
          slowWatch.active
            ? "蓝牙吞吐持续受限（约 \(String(format: "%.1f", slowWatch.unitsS)) u/s，第 \(slowWatch.episode) 段）"
            : "蓝牙吞吐受限已恢复（第 \(slowWatch.episode) 段）",
          slowWatch.active ? "warn" : nil,
          ["active": slowWatch.active, "episode": slowWatch.episode, "units_s": slowWatch.unitsS, "since": slowWatch.since])
    }
    if pendingAutoReconnect == nil {
      switch slowReconnect.autoGate(slowActive: slowWatch.active, episode: slowWatch.episode, currentRate: unitsS,
                                    carAudio: carAudio, watched: watched, wifi: wifiBusy, dfu: io.dfuBusy(), paused: paused) {
      case .allow:
        let plan = slowReconnect.begin(trigger: .auto, episode: slowWatch.episode, rateBefore: unitsS,
                                       carAudio: carAudio, watched: watched, recording: recording, now: now,
                                       jitter: slowReconnectJitter)
        pendingAutoReconnect = plan
        logSlowReconnectStart(plan)
      case .block(let reason):
        if slowWatch.active && ["car_audio", "watched", "wifi", "dfu", "paused"].contains(reason) &&
           slowReconnect.shouldLogSkip(episode: slowWatch.episode, reason: reason) {
          log("bean_ble_slow_reconnect", "蓝牙持续慢速（第 \(slowWatch.episode) 段），满足门控跳过自动拆链：\(reason)",
              fields: ["phase": "skip", "episode": slowWatch.episode, "trigger": "auto", "reason": reason,
                       "rate_before": BeanSlowReconnect.round1(unitsS), "car_audio": carAudio, "watched": watched,
                       "wifi": wifiBusy, "dfu": io.dfuBusy(), "paused": paused])
        }
      }
    }
    publishSlowState()
  }

  private func expireBleSlow(_ now: Int64) {
    if slowWatch.expire(now: now) {
      publishSlowState()
      log("bean_ble_slow", "蓝牙吞吐受限状态已过期清除（第 \(slowWatch.episode) 段）",
          fields: ["active": false, "episode": slowWatch.episode, "since": slowWatch.since])
    }
  }

  private func link(_ now: Int64) -> [String: Any] {
    defer { linkUnits = 0; linkAt = now }
    let notes = io.notifications()  // counted since the last status, transfer or not
    guard let x = xfer, !overWifi, now > linkAt else { expireBleSlow(now); return [:] }
    let windowMs = now - linkAt
    let unitsS = Double(linkUnits) * 1000 / Double(windowMs)
    let ps = io.phoneState()
    if !paused { observeBleRate(unitsS, windowMs: windowMs, now: now, phoneState: ps) }
    let behind: Any = x.live && x.last >= 0 ? (edge(x.file) - x.last - 1) * Bean.frameMs / 1000 : NSNull()
    return ps.merging(notes) { $1 }.merging(["link_units_s": (unitsS * 10).rounded() / 10, "xfer_live": x.live,
        "xfer_realtime": x.realtime, "watched": io.watched(), "live_behind_s": behind]) { $1 }
  }

  /// The unit the bean is at in the file it records, by the phone's clock less its pauses seen (one before the
  /// connection would put it early).
  private func edge(_ file: Int64) -> Int64 {
    let f = files[file]
    return max(0, ((paused ? pausedAt : io.now()) - (f?.latest ?? file * 1000) - (f?.pausedMs ?? 0)) / Bean.frameMs)
  }

  private func begin(_ x: Xfer) throws {
    xfer = x; x.at = io.now(); x.seen = x.at; x.fresh = x.at; marked = false; linkUnits = 0; linkAt = x.at
    if x.live && liveFile != x.file { liveFile = x.file; liveSeen = x.at }
    if !overWifi { state = ["code": x.live ? "joining" : "beanIdle"] }
    if x.live { syncDoneKb = 0; syncTotalKb = 0 }  // a backlog waits while the bean records
    try send(overWifi ? Bean.wifiTransfer(x.file, x.from * Int64(Bean.unit)) : Bean.transfer(x.file, x.from * Int64(Bean.unit), x.realtime))
  }

  /// Release legacy holds while recording: even closed-file backlog cannot be fetched then. After a stop, finish
  /// reading it first. Already-cut older pieces must be uploaded before letting go in either case.
  private func settle() {
    if !recording && !pending().isEmpty { return }
    let q = queued()
    if let h = io.held(), !q.contains(where: { $0 < h + BeanSync.holdMarginMs }) { io.hold(nil); log("hold", "旧录音不再压住定稿") }
    if !recording && xfer == nil && pendingEnd > 0 && q.isEmpty {
      let f = DateFormatter()
      f.dateFormat = "HH:mm:ss"
      log("end", "录音到 \(f.string(from: Date(timeIntervalSince1970: Double(pendingEnd) / 1000))) 结束，都上传了：告诉服务端", fields: ["at": pendingEnd])
      io.end(pendingEnd); pendingEnd = 0; save()
    }
  }

  /// Files the server has whole: begun since the bean was added here, closed on the bean, every unit on the phone and
  /// every piece of them taken by the server (none queued still, none refused).
  private func confirmed() -> [Int64] {
    let q = queued() + io.refused()
    return listing.files.map(\.id).filter { id in
      guard let f = files[id] else { return false }
      return id * 1000 >= since && id != listing.open && gap(f) == nil && !q.contains { $0 >= f.at(0) && $0 < f.at(f.total) }
    }
  }

  /// The files the server has whole go off the bean, one at a time, each once (the owner, 10-25: what stays on it can
  /// be read by anyone near while no phone is connected; Feishu deletes too). An unclear answer leaves the file.
  private func prune() throws {
    for id in confirmed() + ghosts.sorted() where !kept.contains(id) {
      if BeanDebug.keepFiles {  // SU-722: nothing noted, so with it off the next prune() deletes as ever
        if BeanDebug.firstKept(id) { log("bean_delete", "keep_files 开着，豆子上的文件 \(id) 没删", fields: ["file": id, "keep_files": true]) }
        continue
      }
      let again = ghosts.contains(id)
      if again { kept.insert(id) }  // listed again after it went: once an app run, whatever the answer
      deletable = [id]
      do { _ = try ask(Bean.delete(id, deletable), Bean.deleteCmd, 3000) }  // the SDK's 3 s
      catch let e as Gone { deletable = []; throw e }
      catch let e as Again { deletable = []; throw e }
      catch {
        deletable = []
        kept.insert(id)
        log("bean_delete", again ? "豆子上又列出的文件 \(id) 没删掉（\(error)），不再要它" : "豆子上的文件 \(id) 没删掉（\(error)），留在豆子上", "warn",
            ["file": id, "again": again])
        continue
      }
      deletable = []
      if again {
        ghosts.remove(id)
        log("bean_delete", "豆子上又列出的文件 \(id) 再删了一次：服务端都有了", fields: ["file": id, "again": true])
        continue
      }
      let f = files[id]!
      forget(id)
      let other = served.contains(id)  // some of it from the server's coverage: another phone's, or this one's before
      log("bean_delete", "豆子上的文件 \(id) 删了：服务端都有了\(other ? "（有的是服务端原有的）" : "")（\(f.total) 个单元，\(f.total * Bean.frameMs / 1000) 秒）",
          fields: ["file": id, "units": f.total, "s": f.total * Bean.frameMs / 1000, "coverage": other])
    }
  }

  /// A file deleted off the bean (prune(), debug()): noted as gone, as a bean lists such a file again hours after
  /// (list()), and out of what the phone keeps.
  private func forget(_ id: Int64) {
    if let ms = listing.files.first(where: { $0.id == id })?.ms ?? files[id].map({ $0.total * Bean.frameMs }) { gone[id] = ms; saveGone() }
    files[id] = nil
    listing.files.removeAll { $0.id == id }
    save()
  }

  private func take(_ f: Bean.Frame) throws {
    let x = xfer, p = f.payload
    switch f.cmd {
    case 0x1A07:
      if let x, x.key == nil || x.rekey {
        let again = x.rekey
        x.rekey = false
        try header(x, f)
        // asked again (reconnect_s, reasks) and not answered 0 (code 4: busy still): it ends here, not read through
        if again && xfer !== x {
          log("bean_wifi_reask", "Wi-Fi 上再要文件 \(x.file) 时豆子没给（状态 \(f.status)，回复 \(Bean.hex(Array(f.payload.suffix(1))))），这次读到单元 \(x.last) 为止，不是读完",
              "warn", ["file": x.file, "seq": x.last, "status": f.status, "code": f.payload.last.map { Int($0) } ?? -1])
        }
      }
    case 0x1A08, 0x1A12: if let x, x.key != nil { for s in try Bean.slices(p) { try unit(x, s) } }
    case 0x1A0A:
      guard let x, p.count < 9 || Bean.u32(p, 5) == 0 || Bean.u32(p, 5) == x.file else { break }
      let result = p.first.map(Int.init) ?? 0
      complete(x, result)
      // over Wi-Fi, a file read whole: answered, and the next asked for 600 ms on (Feishu's SDK)
      if overWifi && result == 0 { try send(Bean.wifiDone()); quietUntil = max(quietUntil, io.now() + BeanSync.wifiDoneMs) }
    case 0x1A06:  // a new file: recording began, or the bean went on in the next file
      guard p.count >= 4 else { break }
      let open = Bean.u32(p, 0)
      let naturalRollover = x != nil && liveFile == x!.file && recording && !paused
      paused = false
      if let x, x.live, x.file != open {
        // The bean may skip 1A/0A at rollover: flush as usual, fetch the old tail after stop.
        complete(x, 0, "；豆子开始录新文件 \(open)，缺的停录后补传")
        liveAgain = 0
        throw Again(description: "file \(x.file): rolled over to \(open)", naturalRollover: naturalRollover)
      }
      if let x, !x.live {
        // Recording began mid catch-up: the bean sends no more of it. Live at once on a new connection, not a try.
        flush()
        log("bean_xfer", "豆子开始录音，补传文件 \(x.file) 停在单元 \(max(x.last + 1, x.from))，停录后接着补",
            fields: ["file": x.file, "open": open, "units": x.units, "last": x.last])
        xfer = nil
        liveAgain = 0
        save()
        throw Again(description: "file \(x.file): the bean began recording \(open)")
      }
      recording = true
      listing.open = open
      let pre = p.count > 8 ? Int(p[8]) : p.count > 4 ? Int(p[4]) : -1
      log("bean_file", "豆子开始录新文件 \(open)", fields: ["file": open, "pre": pre])
    case 0x1882:  // the bean's button: 0 stopped, 1 recording, 2 paused
      switch p.first {
      case 0:
        if paused, let x { x.seen += io.now() - max(pausedAt, x.seen) }  // stopped from a pause: the pause is no silence of the read's 30 s
        liveFile = 0; paused = false; recording = false; startDone = true; log("bean_stop", "豆子停止录音")
        keepPause(0)  // stopped from the button: nothing to start at the pause's end
        needList = true  // the file just closed: a catch-up now, though no read is on (a refused live read's wait)
        // 11-23: a live read still behind (realtime=0 from unit 0, 3.6 h) went on after the stop unseen: no syncTotal, no
        // log, no stall guard. A realtime=1 live read (e.g. after too_slow fallback on a 0.67x BLE link, or live_now)
        // also leaves an unread hole and may keep streaming a buffered tail for minutes after stop without syncTotal.
        // The file is closed now: the rest as its catch-up on a new connection (backlog()).
        if let x, x.live, x.realtime || (x.first >= 0 && x.lag == nil) {
          complete(x, 0, x.realtime
            ? "；豆子停录，结束实时读并断开重连，剩下的按补传接着取"
            : "；豆子停录时还没追上实时，断开重连，剩下的按补传接着取")
          throw Again(description: "file \(x.file): the bean stopped, the rest as a catch-up")
        }
      case 1:
        if !recording { needList = true }
        pausedNow(false); recording = true; log("bean_record", "豆子开始录音")
        keepPause(0)  // going on (the pause's end, or the button)
      case 2: pausedNow(true); startDone = true; log("bean_pause", "豆子暂停录音")
      default: break
      }
    case 0x0103: if p.count >= 2 { var h = hw; h["battery"] = Bean.pct(p[0]); h["case_battery"] = Bean.pct(p[1]); hw = h }
    case 0x0104:
      if !p.isEmpty {
        var h = hw
        h["charge"] = p[0] == 1 ? "charging" : "battery"
        if p.count > 1 { h["case_charging"] = p[1] == 1 }
        hw = h
      }
    default:
      if unknown.insert(f.cmd).inserted { log("bean_frame", String(format: "豆子发来 %02X/%02X（%d B），不认识，略过", f.type, f.id, p.count)) }
    }
  }

  private func header(_ x: Xfer, _ fr: Bean.Frame) throws {
    if !fr.ok { return failed(x, "status \(fr.status)") }
    let h = try Bean.header(key, fr.payload)
    if h.file != x.file { return failed(x, "it answered with file \(h.file)") }
    if overWifi {
      let offset = max(x.from, x.last + 1)
      log("bean_wifi_header", "Wi-Fi 文件 \(x.file) 从单元 \(offset) 请求，文件头回复 \(h.code)",
          fields: ["file": x.file, "from": offset, "code": Int(h.code), "units": x.units, "debug": x.debug])
      if x.debug && h.code != 0 {
        debugEnd = h.code == 4 ? "豆子一直忙（code 4）" : "调试读取未完成（code \(h.code)）"
      }
    }
    switch h.code {
    case 0:
      x.key = h.key; x.nonce = h.nonce; if !x.live { busy = 0; files[x.file]?.busy = 0 }
      if x.live { liveSeen = io.now() }
      if !x.live || h.size != 0xFFFF_FFFF {
        if h.size % Int64(Bean.unit) != 0 { return failed(x, "file of \(h.size) B") }
        let f = file(x.file, x.file * 1000)
        f.total = h.size / Int64(Bean.unit)
        // over Wi-Fi read through what the phone has (5,000–10,000 units/s): after its first socket closed the bean sent
        // nothing more on its hotspot (11-19, 11-20: 3 of 3 new sockets failed or got no answer to 1A/07), Wi-Fi ended
        if !x.live && !overWifi && !x.debug { x.until = rest(f, x.from) }
        // the phone has it all (a length-unknown file shorter on the bean, 11-08): cut now, not all of it sent again
        if !x.live && !overWifi && !x.debug && gap(f) == nil { x.until = x.from; x.cut = true }
      }
    case 3 where x.live: failed(x, "code 3")  // the file being recorded goes on: never its end
    case 3:  // nothing after `from`: all of it is here
      let f = file(x.file, x.file * 1000)
      if f.total < 0 { f.total = max(has(f, x.from) ? x.from + 1 : x.from, gap(f) ?? 0) }  // asked from a unit had (backlog()): it ends after that
      xfer = nil; save()
    // 11-08: live had 14,340 units, the bean's file 12,000, refused past its end: its length from unit 0, not a try
    case 2 where !x.live && x.from > 0 && file(x.file, x.file * 1000).total < 0:
      log("bean_xfer", "补传文件 \(x.file) 从单元 \(x.from) 要被拒（code 2），长度不明：从单元 0 再要一次取长度", fields: ["file": x.file, "from": x.from])
      files[x.file]!.fromStart = true; xfer = nil
    case 1: file(x.file, x.file * 1000).tries = BeanSync.dayTries - 1; failed(x, "no such file")  // its last try today
    case 4:  // still at the transfer before (10-25: asked 2 ms after its end): again in a moment, not a try
      if busy == 0 { log("bean_xfer", "\(x.live ? "实时" : "补传")文件 \(x.file) 豆子还忙（code 4），稍后再要", fields: ["file": x.file]) }
      busy += 1
      quietUntil = io.now() + min(5000, BeanSync.paceMs * busy)
      xfer = nil
      // its own 20 in a row over BLE (about a minute and more; Wi-Fi's and live reads' not counted): a read that brought
      // nothing, and a new connection, the bean perhaps stuck in a transfer before
      if !x.live && !overWifi {
        let f = file(x.file, x.file * 1000)
        f.busy += 1
        if f.busy >= 20 { f.busy = 0; unreadable(x); throw Again(description: "file \(x.file): busy (code 4) 20 times") }
      }
    default: failed(x, "code \(h.code)")
    }
  }

  private func failed(_ x: Xfer, _ why: String) {
    log("bean_xfer", "\(x.live ? "实时" : "补传")文件 \(x.file) 没开始：\(why)", "warn", ["file": x.file, "from": x.from, "realtime": x.realtime])
    if x.live { liveAgain = io.now() + 30_000; missed(x) } else if !x.debug { tried(x.file, file(x.file, x.file * 1000)) }
    xfer = nil
    save()
  }

  /// A read of a closed file over BLE that brought no unit (its header and none in 30 s, 20 code 4s in a row). `tries` in
  /// a row: the bean does not give it. The server's spans lacking at most marginUnits of it: had (gone), deleted once
  /// more, never read or counted again; else it waits a day (as tried()), the device page saying the bean's file cannot
  /// be read, the backlog, the fast transfer and unbinding not held by it.
  private func unreadable(_ x: Xfer) {
    guard !x.live && !overWifi && !x.debug else { return }
    defer { save() }
    let f = file(x.file, x.file * 1000)
    f.empty += 1
    guard f.empty >= BeanSync.tries else { return }
    f.empty = 0
    let n = f.total >= 0 ? f.total : (listing.files.first { $0.id == x.file }?.ms ?? 0) / Bean.frameMs
    let lack = max(0, n - f.raw.reduce(0) { $0 + $1.1 - $1.0 }), s = lack * Bean.frameMs / 1000
    if n > 0 && !f.raw.isEmpty && lack <= BeanSync.marginUnits {
      gone[x.file] = listing.files.first { $0.id == x.file }?.ms ?? n * Bean.frameMs; saveGone()
      ghosts.insert(x.file); files[x.file] = nil; listing.files.removeAll { $0.id == x.file }
      log("bean_xfer", "补传文件 \(x.file) 连着 \(BeanSync.tries) 次没读出单元，服务端都有（只缺 \(s) s）：当作已有，删一次，不再要它", "warn",
          ["file": x.file, "lack_s": s, "gone": true])
    } else {
      f.tries = 0; f.wait = io.now() + 86_400_000
      log("bean_xfer", "补传文件 \(x.file) 连着 \(BeanSync.tries) 次没读出单元，服务端还缺 \(s) s：豆子上这个文件读不出来，明天再试", "error",
          ["file": x.file, "lack_s": s, "gone": false])
    }
  }

  /// A read of a closed file that left it short: a try. Over Wi-Fi one of its own for this fast transfer, so Wi-Fi
  /// going wrong leaves BLE all of its tries (#262 review: four taps the bean did not answer over Wi-Fi left a file
  /// unread, and unsaid). Giving it up is logged.
  private func tried(_ id: Int64, _ f: F) {
    if overWifi { f.wifiTries += 1 } else {
      f.tries += 1
      // 11-19: refused four times in 0.27 s, then never asked again: each ask waits longer, up to 5 s, as for code 4
      quietUntil = max(quietUntil, io.now() + min(5000, BeanSync.paceMs * Int64(f.tries)))
    }
    let n = overWifi ? f.wifiTries : f.tries
    guard n == (overWifi ? BeanSync.tries + 1 : BeanSync.dayTries) else { return }
    if !overWifi { f.tries = 0; f.wait = io.now() + 86_400_000 }  // the next day, its tries anew
    log("bean_xfer", "文件 \(id) 从单元 \(gap(f) ?? -1) 起\(overWifi ? "在 Wi-Fi 上" : "")取了 \(n) 次仍不全，" +
        (overWifi ? "这次快传不再取它，留给蓝牙" : "取不到，明天再试"), overWifi ? "warn" : "error", ["file": id, "gap": gap(f) ?? -1, "wifi": overWifi])
  }

  /// A realtime=0 read of the open file came to nothing: refused, no answer, no unit in 30 s, or cut with its hole where
  /// it was (the bean did not honour the offset). After `tries` in a row (a read from its offset clears them: first())
  /// that file is read realtime=1, as before (plan()).
  private func missed(_ x: Xfer) { if x.live && !x.realtime { fills[x.file] = ((fills[x.file]?.n ?? 0) + 1, io.now()) } }

  /// The file being recorded is read live only (plan()): `tries` misses, the last under `fillMs` ago. After that one
  /// realtime=0 read again (the review's D: one too_slow held a file live only for hours, till the app restarted).
  private func fallback(_ open: Int64) -> Bool {
    fills[open].map { $0.n >= BeanSync.tries && io.now() - $0.at < BeanSync.fillMs } ?? false
  }

  private func file(_ id: Int64, _ anchor: Int64) -> F {
    if let f = files[id] { return f }
    let f = F(anchor)
    files[id] = f
    return f
  }

  private func unit(_ x: Xfer, _ s: Bean.Slice) throws {
    // over Wi-Fi the bean may still send a file the phone gave up on (failed()) behind the next file's header: its units
    // carry no file and decrypt to noise with this key, and once had they would never be read again; the bean has always
    // begun at the offset asked for, so anything else ends Wi-Fi here, nothing of it written, BLE reads on
    if overWifi && x.first < 0 && s.seq != x.from {
      log("bean_xfer", "补传文件 \(x.file) Wi-Fi 上首单元 \(s.seq) 不是要的 \(x.from)：可能是上一个文件的，不写，回蓝牙", "warn",
          ["file": x.file, "seq": s.seq, "from": x.from])
      throw Bean.Fail("首单元 \(s.seq) 不是要的 \(x.from)，回蓝牙")
    }
    if x.debug && x.until >= 1 && s.seq >= x.until { return }  // past the debug read's `to`, in the same notification
    let audio = try Bean.opus(x.key!, x.nonce, s)
    if x.first < 0 { first(x, s, audio) }
    let f = files[x.file]!
    if x.last >= 0 && s.seq > x.last + 1 {  // units the bean did not send: the file has a hole, asked for again later
      x.lost += s.seq - x.last - 1
      x.holes.append((x.last + 1, s.seq))
      if overWifi { wifiLost += s.seq - x.last - 1 }
      log("bean_gap", "文件 \(x.file) 缺单元 \(x.last + 1)..\(s.seq - 1)（\((s.seq - x.last - 1) * Bean.frameMs) ms）", "warn",
          ["file": x.file, "from": x.last + 1, "to": s.seq])
    }
    let now = io.now()
    let late = now - x.seen - (s.seq - x.last) * Bean.frameMs
    // the bean paused mid-file (the app never asks it to) or the link stalled; a unit sent again (seq ≤ the highest seen)
    // is not late, else a resend logs one warn per unit (11-08 16:42 would have been ~20,000)
    if x.live && x.last >= 0 && s.seq > x.last && late > 5000 {
      log("bean_gap_time", "文件 \(x.file) 实时单元 \(x.last)→\(s.seq) 之间过了 \((now - x.seen) / 1000) s：豆子若暂停过，" +
          "之后的单元按序号排会早 \(late / 1000) s", "warn", ["file": x.file, "seq": s.seq, "late_ms": late])
    }
    if x.live && x.last >= 0 && s.seq <= x.last && !x.resent {  // 11-08 16:42: 20704→0, then 41 s behind all along
      x.resent = true
      log("bean_xfer", "实时文件 \(x.file) 豆子从单元 \(x.last) 退回到 \(s.seq) 重发：这次传输之后的单元不再用来对钟", "warn",
          ["file": x.file, "from": x.last, "to": s.seq])
    }
    let back = x.last >= 0 && s.seq <= x.last
    let filled = back && x.fill(s.seq)  // into a hole it skipped: sent late, not again
    let again = back && !filled
    if filled { x.filled += 1; if overWifi { wifiLost -= 1 } }
    if again { x.againSince += 1 } else { x.fresh = now; x.againSince = 0 }
    if x.reconnected > 0 && !again {  // the new socket brought units new to it (SU-758: does the bean go on there?)
      log("bean_wifi_resumed", "Wi-Fi 上同一个热点新开 WebSocket（第 \(wifiReconnected) 次）后 \(now - x.reconnected) ms 收到单元 \(s.seq)",
          fields: ["file": x.file, "seq": s.seq, "reconnect": wifiReconnected, "ms": now - x.reconnected])
      x.reconnected = 0
    }
    x.units += 1; x.last = max(x.last, s.seq); x.seen = now; linkUnits += 1
    if overWifi { wifiUnits += 1 }
    if again { x.again += 1; if overWifi { wifiAgain += 1 } }
    if x.live {
      liveSeen = now; liveStalled = false; busy = 0
      // the link can slow to a fraction of real time and stay up (iOS in the background, 10-28): how far behind, once
      // the transfer has caught up (a read from a unit behind starts behind by the hole it fills)
      if !x.resent { reanchor(x, f, s.seq, now - (s.seq + 1) * Bean.frameMs) }
      let lag = now - f.at(s.seq + 1)
      if x.lag != nil || lag <= 10_000 {
        x.lag = lag
        if lagging ? lag <= 10_000 : lag > 60_000 {
          lagging.toggle()
          let fields: [String: Any] = ["file": x.file, "seq": s.seq, "lag_s": lag / 1000]
          log("bean_lag", "实时文件 \(x.file) " + (lagging ? "落后 \(lag / 1000) s" : "追上了，落后 \(lag / 1000) s"), lagging ? "warn" : nil,
              lagging ? fields.merging(diag(Double(s.seq - x.first + 1) * 1000 / Double(max(1, now - x.firstAt)))) { $1 } : fields)
        }
      }
    }
    if s.flags & 4 != 0 { f.total = s.seq + 1 }
    let dupe = has(f, s.seq) || runFile == x.file && s.seq >= runFrom && s.seq < runFrom + Int64(run.count)
    let mark = s.flags & 1 != 0
    if mark && !marked && !dupe { log("mark", "双击标记", fields: ["file": x.file, "seq": s.seq], at: f.at(s.seq)) }
    marked = mark  // also on units had already: a mark that goes on past them is not a new one
    if x.until >= 1 && x.until <= s.seq + 1 { x.cut = true }
    // counted kept or not: a debug read with no upload (12-13 N5) said 0 of ~42,000 sent again
    if dupe { x.dupes += 1; if overWifi { wifiDupes += 1 } } else if !again && overWifi { wifiNew += 1 }
    if !x.keep || dupe { return }
    let n = Int64(run.count)  // a piece is dated by one anchor
    if !run.isEmpty && (runFile != x.file || s.seq != runFrom + n || f.at(s.seq) != f.at(runFrom) + n * Bean.frameMs) { flush() }
    if run.isEmpty { runFile = x.file; runFrom = s.seq; if x.live { step(x, f, s.seq) } }
    run.append(Data(audio))
    if !x.live { caught += 1; syncDoneKb = caught * Int64(Bean.unit) / 1024 }
    // off the target (step()): a live piece ends at 5 s, the next one a step nearer, whatever the slice (iOS in the
    // background 20 s, Android with the screen off 60 s: a step a piece could not keep up with 750 ppm)
    let owed = x.target.map { abs($0 - f.latest) >= 5 } ?? false
    if run.count >= (!x.live ? Bean.pieceUnits : owed ? min(io.liveUnits(), BeanSync.stepUnits) : io.liveUnits()) { flush() }
  }

  /// The bean's units do not keep the phone's time (#233: up to 750 ppm slow for half an hour, then on time, 2–3 s over
  /// six hours): while live the file's anchor is measured each half minute. A unit never comes before its end, so the
  /// fastest one of a half minute (`est`: now − (seq + 1) × 20 ms) says it; when two halves in a row agree within 50 ms
  /// the units come as recorded (not a fill catching up, not a link slowed to a fraction) and that is the target.
  private func reanchor(_ x: Xfer, _ f: F, _ seq: Int64, _ est: Int64) {
    if x.half < 0 || seq < x.half { x.half = seq; x.fastest = est; x.before = nil; return }
    x.fastest = min(x.fastest, est)
    if seq - x.half + 1 < BeanSync.clockUnits { return }
    if let b = x.before, abs(x.fastest - b) <= 50 {
      let d = x.fastest - f.latest
      let now = io.now()
      if abs(d) >= 200 || abs(d) >= 20 && now - x.clockSaid >= 600_000 {  // a jump, else at most once in 10 min
        x.clockSaid = now
        log("bean_clock", "文件 \(x.file) 到单元 \(seq) 按序号排比手机的钟\(d >= 0 ? "早" : "晚") \(abs(d)) ms，之后的块逐段对齐",
            fields: ["file": x.file, "seq": seq, "ms": d])
      }
      x.target = x.fastest
    }
    x.before = x.fastest; x.half = seq + 1; x.fastest = .max
  }

  /// A live piece begins at `seq`: from it on the file is dated a step nearer the target, at most 9 ms so the server's
  /// decoder goes on from the piece before (audio.before(): a join within 10 ms, else a click), at once when 0.2 s or
  /// more off. Units before keep their dates, a hole among them filled later too.
  /// ponytail: what is read on return from an absence (the tail before live) goes by the anchor from before it, off by
  /// what the bean drifted meanwhile (≤ 750 ppm × the absence); extrapolate by the last rate if that matters.
  private func step(_ x: Xfer, _ f: F, _ seq: Int64) {
    guard let t = x.target, seq > f.anchors.last?.0 ?? 0 else { return }
    let d = t - f.latest
    guard abs(d) >= 5 else { return }
    let move = abs(d) >= 200 ? d : max(-9, min(9, d))
    if move > 0 { f.pausedMs = max(0, f.pausedMs - move) }  // the anchor past a pause: edge() goes by it alone
    f.anchors.append((seq, f.latest + move))
  }

  /// A transfer's first unit: establish the file's anchor. Live never holds finals: backlog is read only after stop.
  private func first(_ x: Xfer, _ s: Bean.Slice, _ audio: [UInt8]) {
    x.first = s.seq; x.firstAt = io.now()
    if x.live && !x.realtime && s.seq == x.from { fills[x.file] = nil }  // the bean honoured the offset: misses start again
    let now = io.now(), byId = x.file * 1000, est = now - s.seq * Bean.frameMs
    if files[x.file] == nil {
      let phone = x.realtime && (-2000...3000).contains(est - byId)  // realtime=0 starts behind: its first unit is not now
      _ = file(x.file, phone ? est : byId)
      if x.realtime {
        log("bean_clock", "文件 \(x.file) 的起点按\(phone ? "手机" : "豆子")的钟：豆子的钟比手机\(est >= byId ? "慢" : "快") \(abs(est - byId)) ms",
            fields: ["file": x.file, "ms": est - byId])
      }
    }
    files[x.file]!.empty = 0
    let toc = Int(audio.first ?? 0)
    log("bean_xfer", "\(x.live ? "实时" : "补传")文件 \(x.file) 开始：首单元 \(s.seq)（请求从 \(x.from) 起），Opus 配置 \(toc >> 3)",
        fields: ["file": x.file, "seq": s.seq, "from": x.from, "realtime": x.realtime, "toc": toc])
    if x.live { state = ["code": "connected"]; io.liveFrom(files[x.file]!.at(s.seq) - BeanSync.holdMarginMs) }
  }

  private func complete(_ x: Xfer, _ result: Int, _ why: String = "") {
    flush()
    xfer = nil
    quietUntil = io.now() + BeanSync.paceMs
    let f = files[x.file]
    // what of it never came, to where it was to end (the debug read's `to`, rest()'s cut, else the file's end): nil unknown
    let end = x.until >= 1 ? x.until : f?.total ?? -1
    let short: Int64? = x.cut ? 0 : end > 0 ? max(0, end - max(x.last + 1, x.from)) : nil
    if overWifi, let short { wifiShort += short }
    // A rejected re-request also clears xfer. Only an actual, complete read can
    // report success to the debug client, even when the bean says result zero.
    if overWifi && x.debug && result == 0 && x.units > 0 && short == 0 && x.lost == x.filled {
      debugEnd = "调试读完"
    }
    log("bean_xfer", "\(x.live ? "实时" : "补传")文件 \(x.file) \(x.cut ? "缺的取到了" : "传完（结果 \(result)）")：\(x.units) 个单元，seq \(x.first)..\(x.last)，" +
        "重复 \(x.dupes)，豆子重发 \(x.again)，缺 \(x.lost - x.filled)" + (x.filled > 0 ? "（跳过后补回 \(x.filled)）" : "") +
        (short.map { "，没来 \($0)" } ?? "") + "，用时 \((io.now() - x.at) / 1000) s" +
        (x.cut ? "；单元 \(x.until) 起的一段手机已有，断开连接让豆子停下，缺的再从各自的位置要" : "") + why,
        result == 0 && x.lost == 0 && x.again == 0 ? nil : "warn",
        // lost: skipped and not sent later; filled: skipped, sent later. Uploading, dupes has the units sent again too
        ["file": x.file, "units": x.units, "first": x.first, "last": x.last, "dupes": x.dupes, "again": x.again, "lost": x.lost - x.filled, "filled": x.filled,
         "short": short ?? NSNull(), "result": result, "cut": x.cut])
    if x.live {
      listing.open = 0; needList = true; askedAt = 0  // recording on? the info says
      if x.units == 0 { liveAgain = io.now() + 30_000 }
    }
    guard let f, !x.debug else { return }  // a debug read is no try
    if x.live {
      if x.last >= 0 { pendingEnd = max(pendingEnd, f.at(x.last + 1)) }
    } else if gap(f) == nil {
      pendingEnd = max(pendingEnd, f.at(f.total))
    // cut with the hole filled, or over Wi-Fi read whole to its end (holes before it: widest() picks again): not a try
    } else if !(x.cut && (hole(f) ?? gap(f)!) > x.from) && !(overWifi && result == 0 && x.lost == 0 && x.last + 1 == f.total && !writeFailed) {
      if x.units > x.dupes { f.tries = 0 }  // units new to the phone: only reads in a row that bring none count
      // Some closed files return zero-indexed duplicates instead of their last
      // frames. Back off after three identical replies. Keep the gap and the file.
      if !overWifi {
        if result == 0 && !x.cut && x.from > 0 && gap(f) == x.from &&
            f.total > x.from && (f.total - x.from) * Bean.frameMs < 1000 && x.units > 0 && x.dupes == x.units &&
            x.first == 0 && x.last == 0 && !writeFailed {
          let prior = f.repeatedTail
          let count = (prior?.offset == x.from ? prior?.count ?? 0 : 0) + 1
          f.repeatedTail = (x.from, count)
          if count >= BeanSync.tries {
            f.repeatedTail = nil
            f.tries = 0; f.wait = io.now() + 86_400_000
            log("bean_xfer", "文件 \(x.file) 连续 \(count) 次只返回单元 0，保留末尾缺口，明天再试", "warn",
                ["file": x.file, "gap": x.from, "missing_ms": (f.total - x.from) * Bean.frameMs])
            save()
            return
          }
        } else { f.repeatedTail = nil }
      }
      tried(x.file, f)
    }
    save()
  }

  /// The units taken so far into a piece, dated by its file's anchor.
  private func flush() {
    if run.isEmpty { return }
    guard let f = files[runFile] else { run = []; return }
    let start = f.at(runFrom)
    // one atomic write: a piece is whole or not there (Uploader takes <start>@<tag>.ogg)
    do {
      let dest = chunks.appendingPathComponent("\(start)@\(tag).ogg")
      try Store.oggOpus(run, frameMs: Bean.frameMs, channels: 2).write(to: dest, options: .atomic)
      Store.pieceCreated?(dest)
      writeFailed = false
    } catch {  // its units are dropped, not marked had: asked for again as a gap (Android: the session ends)
      if !writeFailed { log("bean_piece", "录音豆的一段写不进手机（\(error)），这段之后再从豆子上取", "warn") }
      writeFailed = true
      run = []
      return
    }
    add(f, runFrom, runFrom + Int64(run.count))
    run = []
    save()
    io.piece()
  }

  private func has(_ f: F, _ seq: Int64) -> Bool { f.have.contains { seq >= $0.0 && seq < $0.1 } }
  private func covered(_ f: F) -> Int64 { f.have.reduce(0) { $0 + $1.1 - $1.0 } }

  private func add(_ f: F, _ from: Int64, _ to: Int64) {
    var merged: [(Int64, Int64)] = []
    for r in (f.have + [(from, to)]).sorted(by: { $0.0 < $1.0 }) {
      if let l = merged.last, r.0 <= l.1 { merged[merged.count - 1].1 = max(l.1, r.1) } else { merged.append(r) }
    }
    f.have = merged
  }

  /// The first unit this phone lacks; nil: it has the whole file (its length known).
  func gap(_ f: F) -> Int64? {
    var at: Int64 = 0
    for r in f.have { if r.0 > at { break } else { at = max(at, r.1) } }
    return f.total >= 0 && f.total <= at ? nil : at
  }

  /// Where the phone's first lack holding a unit the server's spans do not starts (its margins with it): cover()'s
  /// margins alone wait until no file has one (11-24: an old file's first and last 4 s, which the server has, read before
  /// hours it lacked), still read, so a file the server has whole goes off the bean (prune(), by gap() alone). nil: only
  /// margins lacking.
  private func hole(_ f: F) -> Int64? {
    var at: Int64 = 0
    for r in (f.have + f.raw).sorted(by: { $0.0 < $1.0 }) { if r.0 > at { break } else { at = max(at, r.1) } }
    return f.total >= 0 && f.total <= at ? nil : f.have.last { $0.1 <= at }?.1 ?? 0
  }

  private func done(_ f: F) -> Bool { gap(f) == nil || io.now() < f.wait || overWifi && f.wifiTries > BeanSync.tries }

  /// Where the first range the phone has after `from` that is long enough to skip begins: a new connection costs less
  /// than taking it again (the bean sends from the offset to the end and cannot be stopped mid-file). -1: take it all.
  private func rest(_ f: F, _ from: Int64) -> Int64 { f.have.first { $0.0 > from && $0.1 - $0.0 >= BeanSync.restUnits }?.0 ?? -1 }

  private func send(_ frame: [UInt8]) throws {
    guard Bean.allowed(frame, deletable, wifi: overWifi, stop: stopping, pause: pausing) else { throw Bean.Fail("not sent: \(Bean.hex(frame))") }  // the last check before the radio
    try io.send(frame)
  }

  private func next(_ ms: Int64) throws -> Bean.Frame? {
    let until = io.now() + ms
    while inbox.isEmpty {
      let left = until - io.now()
      if left <= 0 { return nil }
      guard let b = try io.receive(left) else { return nil }
      inbox += reader.push(b)
    }
    return inbox.removeFirst()
  }

  /// A command and its answer; what else comes meanwhile (a push, audio) is taken as it comes.
  private func ask(_ frame: [UInt8], _ cmd: Int, _ ms: Int64 = 10_000) throws -> Bean.Frame {
    try send(frame)
    let until = io.now() + ms
    while true {
      guard let f = try next(until - io.now()) else { throw Bean.Fail(String(format: "no answer to %02X/%02X", cmd >> 8, cmd & 255)) }
      if f.cmd != cmd { try take(f); continue }
      if !f.ok { throw Bean.Fail(String(format: "%02X/%02X refused (status %d)", f.type, f.id, f.status)) }
      return f
    }
  }
}
