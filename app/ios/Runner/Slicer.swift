import AVFoundation
import UIKit

/// The input node's stream, resampled to 16 kHz mono and encoded as Ogg Opus pieces (OggOpus.swift) whose length
/// follows the app state, each named by the wall time of its first sample and its sample count. A run is one
/// encoder over continuous audio; an interruption (a call), a route change (AirPods) or a media services reset ends
/// it, and the next run re-anchors the wall time. Everything that starts or stops the engine runs on the main
/// thread; the run and the files belong to `q`.
final class Slicer {
  /// PlayAndRecord options for phone-microphone capture (#547): mixable with other apps, Bluetooth A2DP output kept
  /// available without pulling AirPods into HFP call mic, and defaultToSpeaker routes to bottom speaker when no wired
  /// or Bluetooth headphones are connected (connected headphones still take precedence).
  static let audioCategoryOptions: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker]

  var foreground = true
  private(set) var files = 0
  private(set) var error: Any?  // a code the app words (recorder_status.dart), or the system's own message
  var isInterrupted: Bool { gapFrom != nil }
  var isRetrying: Bool { resumeRetry.active }
  private let dir: URL
  private var fgS: Int, bgS: Int  // set on q
  let captureGainDb: Int
  let opusBitrateBps: Int
  var activeCapture: ActiveCaptureParams { ActiveCaptureParams(phoneGainDb: captureGainDb, opusBitrateBps: opusBitrateBps) }
  private var engine = AVAudioEngine()  // new after a media services reset
  private let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: OpusPieces.rate, channels: 1, interleaved: false)!
  private let q = DispatchQueue(label: "slicer")  // owns run, anchorMs, fileSlice
  private var run: OpusPieces?
  private var inputLevel = MicInput() // owned by q
  @Shared private(set) var micQuietMs = 0
  private var anchorMs: Int64 = 0, fileSlice = 0
  private var sealRequested = false  // q: seal open piece cleanly on next write boundary
  private var gapFrom: Int64?  // main: the system stopped the recording at this time and it has not resumed yet
  private var observers: [NSObjectProtocol] = []
  private var resumeRetry = MicResumeRetry()  // main: bounded foreground backoff retries after transient route errors
  private var retryWork: DispatchWorkItem?  // main
  private var stopped = false  // main: set on manual stop so no delayed retry can restart recording
  private var interruptNotice = MicInterruptNotice()  // main
  // What the server's timeline says of this recording, as device-log events of the phone's audio name:
  // why it heard nothing (mic_lost, its reason, then mic_back), and when the phone played media aloud (media_on/off)
  private let device = Recorder.defaults.string(forKey: "device") ?? "phone"  // the pieces' device (Recorder.upload)
  private var lost: String?  // main: the reason of the mic_lost sent, until its mic_back
  private var aloud = false  // q: media_on sent, until its media_off
  private var mediaTimer: DispatchSourceTimer?  // q

  init(dir: URL, fgS: Int, bgS: Int, captureGainDb: Int = Int(Capture.gainDb), opusBitrateBps: Int = 24000) {
    self.dir = dir; self.fgS = fgS; self.bgS = bgS
    self.captureGainDb = captureGainDb; self.opusBitrateBps = opusBitrateBps
  }

  func sliceS() -> Int { foreground ? fgS : bgS }

  func setSlices(fg: Int, bg: Int) { q.async { self.fgS = fg; self.bgS = bg } }

  /// Seals the currently open `.part.ogg` piece on the next audio callback without stopping recording.
  func requestSeal() { q.async { self.sealRequested = true } }

  func setForeground(_ on: Bool) {
    foreground = on
    if !on { cancelRetry() }
  }

  private func cancelRetry() {
    retryWork?.cancel()
    retryWork = nil
    resumeRetry.cancel()
  }

  func start() throws {
    try activate()
    try restart()
    watchMedia()
    let nc = NotificationCenter.default, session = AVAudioSession.sharedInstance()
    observers = [
      nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] n in
        guard let self, !self.stopped, let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        // ended: resume whether or not it says shouldResume. It may never come; then the app coming to the front resumes
        if AVAudioSession.InterruptionType(rawValue: raw) == .began {
          self.cancelRetry()
          self.pause()
          // a call, or another app (or Siri) took the microphone: iOS says neither which nor whose. CallKit's
          // CXCallObserver would tell a call, but the App Store in China refuses apps that link CallKit
          self.lose("interrupted")
          if let from = self.gapFrom { Recorder.applyNotice(self.interruptNotice.onInterruptionBegan(at: from)) }
        } else {
          self.resume(retryInForeground: self.foreground)
        }
      },
      // the output moved (headphones in or out): whether media is aloud may have changed with it
      nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: nil) { [weak self] _ in
        self?.q.async { self?.checkMedia() }
      },
      nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
        guard let self, !self.stopped else { return }
        self.cancelRetry()
        self.pause()
        self.engine = AVAudioEngine()  // every audio object of before is dead; the session is set up again in resume
        self.resume(retryInForeground: self.foreground)
      },
      nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] n in
        guard let self, !self.stopped, n.object as AnyObject === self.engine, self.gapFrom == nil else { return }
        do { try self.restart() } catch {
          self.pause()
          self.failed("routeFailed", error)
          if self.foreground, let gen = self.resumeRetry.beginCycle(now: ProcessInfo.processInfo.systemUptime, force: true) {
            self.scheduleNextRetry(gen: gen)
          }
        }
      },
    ]
  }

  func stop() {
    stopped = true
    cancelRetry()
    Recorder.applyNotice(interruptNotice.onRecoveredOrStopped())
    observers.forEach(NotificationCenter.default.removeObserver)
    q.sync {
      mediaTimer?.cancel()
      mediaTimer = nil
      if aloud { aloud = false; DeviceLog.app(device, "media_off", "停止录音，不再看手机外放") }
    }
    if lost != nil { lost = nil; DeviceLog.app(device, "mic_back", "停止录音") }
    engine.inputNode.removeTap(onBus: 0)
    engine.stop()
    q.sync { finishRun() }
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  /// Mixable, so playing a video or a podcast neither silences it nor interrupts the recording (.record did both);
  /// recording is passive and keeps playback on the user's output: .allowBluetoothA2DP keeps AirPods/Bluetooth
  /// headphones available as an output (playAndRecord hides them otherwise; A2DP is output only), and
  /// .defaultToSpeaker routes playback to the bottom speaker instead of the top earpiece when no wired or Bluetooth
  /// headphones are connected (connected headphones still take precedence). No .allowBluetooth: the input would move
  /// to the AirPods' call microphone. .measurement: no voice processing.
  private func activate() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playAndRecord, mode: .measurement, options: Self.audioCategoryOptions)
    if #available(iOS 14.5, *) { try session.setPrefersNoInterruptionsFromSystemAlerts(true) }  // a call as a banner: only answering it interrupts
    try session.setActive(true)
  }

  /// The system took the microphone: the piece being written ends here and the gap starts.
  private func pause() {
    if gapFrom == nil { gapFrom = Recorder.now() }
    error = ["code": "interrupted", "at": gapFrom!]
    q.sync { finishRun() }
  }

  /// Records again after a pause (interruption over, media services back, the app back in front). iOS may refuse
  /// to start recording from the background: then the gap stays open, a local reminder notification alerts the user,
  /// the server gets its start as the end of the recording, and returning to the foreground runs bounded retries
  /// (0.5 s / 1.5 s / 3.0 s) so transient post-call audio-route teardown errors self-heal reliably.
  func resume(retryInForeground: Bool = false, force: Bool = false) {
    guard !stopped, gapFrom != nil else { return }
    if retryInForeground && foreground {
      guard let gen = resumeRetry.beginCycle(now: ProcessInfo.processInfo.systemUptime, force: force) else { return }
      retryWork?.cancel()
      retryWork = nil
      attemptResume(gen: gen, allowRetry: true)
    } else {
      cancelRetry()
      attemptResume(gen: nil, allowRetry: false)
    }
  }

  private func attemptResume(gen: UInt64?, allowRetry: Bool) {
    guard !stopped, let from = gapFrom else {
      cancelRetry()
      return
    }
    do {
      try activate()
      try restart()
      cancelRetry()
      gapFrom = nil
      error = nil
      Recorder.applyNotice(interruptNotice.onRecoveredOrStopped())
      Recorder.resumed(after: from)
      if lost != nil { lost = nil; DeviceLog.app(device, "mic_back", "手机麦克风接着录了") }
      if #available(iOS 17.0, *) { Glance.tick(urgent: true) }
    } catch {
      failed("resumeFailed", error)
      if allowRetry, let gen { scheduleNextRetry(gen: gen) }
    }
  }

  private func scheduleNextRetry(gen: UInt64) {
    guard let next = resumeRetry.nextDelay(foreground: foreground, canRetry: !stopped && gapFrom != nil,
                                           now: ProcessInfo.processInfo.systemUptime),
          next.generation == gen else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.retryWork = nil
      guard self.resumeRetry.isValid(next.generation, foreground: self.foreground,
                                     canRetry: !self.stopped && self.gapFrom != nil) else { return }
      self.attemptResume(gen: next.generation, allowRetry: true)
    }
    retryWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + next.delay, execute: work)
  }

  private func failed(_ code: String, _ e: Error) {
    let from = gapFrom ?? Recorder.now()
    error = ["code": code, "at": from, "detail": e.localizedDescription]
    lose(code == "routeFailed" ? "route" : "system")  // resumeFailed after an interruption: its reason stays
    Recorder.gap(from: from)
    Recorder.applyNotice(interruptNotice.onResumeFailed(at: from, foreground: foreground))
  }

  /// The microphone heard nothing from now: why (interrupted, route, system), once until it records again.
  private func lose(_ reason: String) {
    if lost != nil { return }
    lost = reason
    let why = ["interrupted": "通话中，或麦克风被其他 App 或 Siri 占用", "route": "麦克风切换后没能接着录"][reason] ?? "系统暂停了录音"
    DeviceLog.app(device, "mic_lost", "手机麦克风没在录：\(why)", level: "warn", fields: ["reason": reason])
  }

  /// Every 2 s while recording: another app plays music or video (not mixable: secondaryAudioShouldBeSilencedHint, so
  /// not navigation prompts or a silent keep-alive) and not into headphones or another room's speaker (the microphone
  /// hears it). A Bluetooth speaker, CarPlay, AirPlay and HDMI count as headphones: no telling where they play, and
  /// leaving media unmarked costs less than marking people as media. Not while interrupted (a call is on the receiver).
  private func watchMedia() {
    let t = DispatchSource.makeTimerSource(queue: q)
    t.schedule(deadline: .now() + 2, repeating: 2, leeway: .seconds(1))
    t.setEventHandler { [weak self] in self?.checkMedia() }
    t.resume()
    q.sync { mediaTimer = t }
  }

  private static let quiet: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .carAudio, .airPlay, .HDMI]

  private func checkMedia() {  // on q
    let s = AVAudioSession.sharedInstance()
    if run == nil { return }  // interrupted, or between runs: keep what was said
    let now = s.secondaryAudioShouldBeSilencedHint && !s.currentRoute.outputs.contains { Slicer.quiet.contains($0.portType) }
    if now == aloud || mediaTimer == nil { return }
    aloud = now
    DeviceLog.app(device, now ? "media_on" : "media_off", now ? "手机在外放音乐或视频" : "手机停止外放")
  }

  /// (Re)attach the tap with the input's current format and start a new run at the current wall time. Each tap
  /// has its own resampler and run, so a buffer of the old tap still on its way cannot reach the new ones.
  private func restart() throws {
    let input = engine.inputNode
    input.removeTap(onBus: 0)
    engine.stop()
    let format = input.outputFormat(forBus: 0)
    guard let resampler = AVAudioConverter(from: format, to: out) else { throw NSError(domain: "Slicer", code: 1, userInfo: [NSLocalizedDescriptionKey: "no input (\(format))"]) }
    let run = try q.sync { () throws -> OpusPieces in
      finishRun()
      anchorMs = Recorder.now()
      let r = try OpusPieces(bitRate: opusBitrateBps, open: { [unowned self] first in
        fileSlice = sliceS()
        return dir.appendingPathComponent(String(format: "%lld_g%g.part.ogg", anchorMs + first * 1000 / Int64(OpusPieces.rate), Double(captureGainDb)))
      }, full: { [unowned self] n in  // the slice length is up, or the state changed to a shorter slice that is already over
        if sealRequested { sealRequested = false; return true }
        let sr = Int64(OpusPieces.rate), state = sliceS()
        return n >= Int64(fileSlice) * sr || (state < fileSlice && n >= Int64(state) * sr)
      }, closed: { [unowned self] url, _, n in  // <start>_g<dB>.part.ogg becomes <start>_g<dB>_<n>.ogg (Store.piece)
        let dest = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent.replacingOccurrences(of: ".part.ogg", with: "_\(n).ogg"))
        do {
          try FileManager.default.moveItem(at: url, to: dest)
          Store.pieceCreated?(dest)
          files += 1
        } catch { self.error = error.localizedDescription }
      })
      self.run = r
      return r
    }
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buf, _ in self?.convert(buf, resampler, run) }
    logCapture()
    engine.prepare()
    try engine.start()
  }

  /// How this run captures, in the device log when a value changed (also across runs and launches: DeviceLog.appChanged):
  /// the app's gain, the session mode and the system's own input gain (whether iOS lets it be set: level calibration,
  /// 11-19 E5). Records only.
  private func logCapture() {
    let s = AVAudioSession.sharedInstance()
    let f: [String: Any] = ["capture_gain_db": Double(captureGainDb), "opus_bitrate_bps": opusBitrateBps,
                            "session_mode": s.mode.rawValue, "input_gain": s.inputGain,
                            "input_gain_settable": s.isInputGainSettable]
    DeviceLog.appChanged(device, "capture", String(format: "采集：App 增益 %+g dB · %d kbps · %@ · 系统输入增益 %.2f（%@）", Double(captureGainDb),
                                                   opusBitrateBps / 1000, s.mode.rawValue, s.inputGain, s.isInputGainSettable ? "可调" : "不可调"), fields: f)
  }

  private func convert(_ buf: AVAudioPCMBuffer, _ resampler: AVAudioConverter, _ run: OpusPieces) {
    guard let o = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: AVAudioFrameCount(Double(buf.frameLength) * out.sampleRate / buf.format.sampleRate) + 16)
    else { return }
    var fed = false, err: NSError?
    resampler.convert(to: o, error: &err) { _, status in
      if fed { status.pointee = .noDataNow; return nil }
      fed = true; status.pointee = .haveData; return buf
    }
    if let err { error = "\(err)"; return }
    guard o.frameLength > 0 else { return }
    q.async {
      guard self.run === run else { return }
      let samples = UnsafeMutableBufferPointer(start: o.floatChannelData![0], count: Int(o.frameLength))
      self.inputLevel.observe(UnsafeBufferPointer(samples))
      self.micQuietMs = self.inputLevel.quietMs
      Capture.louder(samples, db: Double(self.captureGainDb))
      do { try run.write(o) } catch {
        self.error = (error as NSError).code == NSFileWriteOutOfSpaceError ? "storageFull" : error.localizedDescription
        self.run = nil // leave the partial file for recovery; do not append to a torn page
      }
    }
  }

  private func finishRun() {  // on q
    inputLevel = MicInput()
    micQuietMs = 0
    do { try run?.finish() } catch { self.error = "\(error)" }
    run = nil
  }
}
