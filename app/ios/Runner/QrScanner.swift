import AVFoundation
import Flutter
import UIKit
import Vision

private let qrChannel = "live_record/qr"

final class QrScanner: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  static func register(with registrar: FlutterPluginRegistrar) {
    let messenger = registrar.messenger()
    registrar.register(QrScanner(messenger), withId: qrChannel)
    FlutterMethodChannel(name: qrChannel, binaryMessenger: messenger).setMethodCallHandler { call, reply in
      switch call.method {
      case "cameraGranted":
        reply(AVCaptureDevice.authorizationStatus(for: .video) == .authorized)
      case "cameraAccess":
        AVCaptureDevice.requestAccess(for: .video) { allowed in
          DispatchQueue.main.async { reply(allowed) }
        }
      case "decodePhoto":
        guard let path = call.arguments as? String else { reply([]); return }
        DispatchQueue.global(qos: .userInitiated).async {
          let texts = autoreleasepool { decodePhoto(URL(fileURLWithPath: path)) }
          DispatchQueue.main.async { reply(texts) }
        }
      default: reply(FlutterMethodNotImplemented)
      }
    }
  }

  private static func decodePhoto(_ url: URL) -> [String] {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 2560,
    ]
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return [] }
    func scan(revision: Int) throws -> [String] {
      let request = VNDetectBarcodesRequest()
      request.revision = revision
      request.symbologies = [.qr]
      try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
      return request.results?.compactMap { $0.payloadStringValue } ?? []
    }
    // On systems where Vision cannot create its inference context (including the
    // simulator), the original detector still works. An ordinary no-match needs no retry.
    return (try? scan(revision: VNDetectBarcodesRequest.defaultRevision))
        ?? (try? scan(revision: VNDetectBarcodesRequestRevision1)) ?? []
  }

  private init(_ messenger: FlutterBinaryMessenger) { self.messenger = messenger }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    QrCamera(frame, channel: FlutterMethodChannel(name: "\(qrChannel)/\(viewId)", binaryMessenger: messenger))
  }
}

private final class QrPreview: UIView {
  override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
  var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard let orientation = window?.windowScene?.interfaceOrientation,
          let video = AVCaptureVideoOrientation(rawValue: orientation.rawValue) else { return }
    preview.connection?.videoOrientation = video
  }
}

private final class QrCamera: NSObject, FlutterPlatformView, AVCaptureMetadataOutputObjectsDelegate {
  private let channel: FlutterMethodChannel
  private let surface: QrPreview
  private let session = AVCaptureSession()
  private let queue = DispatchQueue(label: "live_record.qr")

  init(_ frame: CGRect, channel: FlutterMethodChannel) {
    self.channel = channel
    surface = QrPreview(frame: frame)
    super.init()
    // Scanning during a recording must not reconfigure the microphone's audio session.
    session.automaticallyConfiguresApplicationAudioSession = false
    surface.preview.videoGravity = .resizeAspectFill
    surface.preview.session = session
    channel.setMethodCallHandler { [weak self] call, reply in
      guard call.method == "start" else { reply(FlutterMethodNotImplemented); return }
      guard let self else { reply(false); return }
      // Never let the session queue own the platform view, even during startRunning().
      // The last release must unregister the Flutter handler on the main thread.
      let output = AVCaptureMetadataOutput()
      output.setMetadataObjectsDelegate(self, queue: .main)
      let finished = { [weak self] (running: Bool) in
        self?.surface.setNeedsLayout()
        reply(running)
      }
      self.queue.async { [session = self.session] in
        let running = QrCamera.start(session, output)
        DispatchQueue.main.async { finished(running) }
      }
    }
  }

  func view() -> UIView { surface }

  private static func start(_ session: AVCaptureSession, _ output: AVCaptureMetadataOutput) -> Bool {
    guard let camera = AVCaptureDevice.default(for: .video),
          let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return false }
    session.addInput(input)
    guard session.canAddOutput(output) else { return false }
    session.addOutput(output)
    guard output.availableMetadataObjectTypes.contains(.qr) else { return false }
    output.metadataObjectTypes = [.qr]
    session.startRunning()
    return session.isRunning
  }

  func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                      from connection: AVCaptureConnection) {
    let texts = objects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
    if !texts.isEmpty { channel.invokeMethod("codes", arguments: texts) }
  }

  deinit {
    channel.setMethodCallHandler(nil)
    queue.async { [session] in session.stopRunning() }
  }
}
