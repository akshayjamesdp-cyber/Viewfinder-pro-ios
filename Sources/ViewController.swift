import UIKit
import WebKit
import AVFoundation
import Photos
import UniformTypeIdentifiers
import Darwin

final class ViewController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, AVCaptureVideoDataOutputSampleBufferDelegate, UIDocumentPickerDelegate {

  private var webView: WKWebView!
  private let camQueue = DispatchQueue(label: "com.akshai.viewfinder.cam", qos: .userInitiated)
  private let mjpegQueue = DispatchQueue(label: "com.akshai.viewfinder.mjpeg", qos: .userInitiated)
  private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

  private var captureSession: AVCaptureSession?
  private var videoOutput: AVCaptureVideoDataOutput?
  private var activeDevice: AVCaptureDevice?
  private var activeCameraId: String = ""
  private var activeZoomRatio: CGFloat = 1.0
  private var nativeCamWanted: Bool = false
  private var lastFrameTimeMs: Int64 = 0

  private var serverFd: Int32 = -1
  private var mjpegPort: UInt16 = 0
  private let clientsLock = NSLock()
  private var mjpegClients: [Int32] = []

  struct LensSpec: Codable {
    let cameraId: String
    let label: String
    let ffEqMm: Double
    let physFocalMm: Double
    let physW: Double
    let physH: Double
    let mp: Double
    let zoomRatio: Double
    let useZoomRatio: Bool
    let isMain: Bool
  }

  struct DeviceCameraInfo: Codable {
    let deviceModel: String
    let lenses: [LensSpec]
  }

  override var prefersStatusBarHidden: Bool { true }
  override var prefersHomeIndicatorAutoHidden: Bool { true }
  override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
  override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = UIColor(red: 0.035, green: 0.039, blue: 0.051, alpha: 1.0)
    UIApplication.shared.isIdleTimerDisabled = true

    startMjpegServer()

    let cameraInfoJson = buildDeviceCameraInfoJson()
    let escapedInfoJson = escapeForJsString(cameraInfoJson)

    let bridgeScript = """
    (function() {
      var cachedInfo = "\(escapedInfoJson)";
      window.Android = {
        getDeviceCameraInfo: function() {
          return cachedInfo;
        },
        startNativeCamera: function(cameraId, zoomRatio) {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.startNativeCamera) {
            window.webkit.messageHandlers.startNativeCamera.postMessage({
              cameraId: String(cameraId || ""),
              zoomRatio: Number(zoomRatio || 1.0)
            });
          }
        },
        stopNativeCamera: function() {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.stopNativeCamera) {
            window.webkit.messageHandlers.stopNativeCamera.postMessage({});
          }
        },
        pickLutFile: function() {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.pickLutFile) {
            window.webkit.messageHandlers.pickLutFile.postMessage({});
          }
        },
        saveImageToGallery: function(base64DataUrl, fileName) {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.saveImageToGallery) {
            window.webkit.messageHandlers.saveImageToGallery.postMessage({
              dataUrl: String(base64DataUrl || ""),
              fileName: String(fileName || "")
            });
            return "OK:" + String(fileName || "capture.jpg");
          }
          return "ERR:Bridge unavailable";
        },
        print: function(jobName) {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.print) {
            window.webkit.messageHandlers.print.postMessage({
              jobName: String(jobName || "Viewfinder Pro")
            });
          } else {
            window.print();
          }
        }
      };
    })();
    """

    let userContent = WKUserContentController()
    let userScript = WKUserScript(source: bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    userContent.addUserScript(userScript)

    let handlerNames = ["startNativeCamera", "stopNativeCamera", "pickLutFile", "saveImageToGallery", "print"]
    for name in handlerNames {
      userContent.add(self, name: name)
    }

    let config = WKWebViewConfiguration()
    config.userContentController = userContent
    config.allowsInlineMediaPlayback = true
    config.mediaTypesRequiringUserActionForPlayback = []
    config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

    let wv = WKWebView(frame: view.bounds, configuration: config)
    wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    wv.isOpaque = false
    wv.backgroundColor = view.backgroundColor
    wv.scrollView.isScrollEnabled = false
    wv.scrollView.bounces = false
    wv.scrollView.contentInsetAdjustmentBehavior = .never
    wv.navigationDelegate = self
    view.addSubview(wv)
    self.webView = wv

    if let htmlUrl = Bundle.main.url(forResource: "index", withExtension: "html") {
      wv.loadFileURL(htmlUrl, allowingReadAccessTo: htmlUrl.deletingLastPathComponent())
    }
  }

  deinit {
    stopNativeCameraInternal()
    stopMjpegServer()
  }

  override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
    super.viewWillTransition(to: size, with: coordinator)
    coordinator.animate(alongsideTransition: nil) { [weak self] _ in
      self?.updateVideoConnectionOrientation()
    }
  }

  // MARK: - WKScriptMessageHandler
  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    let body = message.body as? [String: Any] ?? [:]
    switch message.name {
    case "startNativeCamera":
      let camId = body["cameraId"] as? String ?? ""
      let zoom = CGFloat(body["zoomRatio"] as? Double ?? 1.0)
      openNativeCamera(cameraId: camId, zoomRatio: zoom)

    case "stopNativeCamera":
      nativeCamWanted = false
      camQueue.async { [weak self] in
        self?.stopNativeCameraInternal()
      }

    case "pickLutFile":
      presentLutPicker()

    case "saveImageToGallery":
      let dataUrl = body["dataUrl"] as? String ?? ""
      let fileName = body["fileName"] as? String ?? "ViewfinderPro.jpg"
      saveBase64ImageToPhotos(dataUrl: dataUrl, fileName: fileName)

    case "print":
      let jobName = body["jobName"] as? String ?? "Viewfinder Pro"
      presentPrintSheet(jobName: jobName)

    default:
      break
    }
  }

  // MARK: - Device Camera Discovery (0.5x UltraWide, 1x Wide, Telephoto)
  private func hardwareIdentifier() -> String {
    var systemInfo = utsname()
    uname(&systemInfo)
    let machineMirror = Mirror(reflecting: systemInfo.machine)
    let id = machineMirror.children.reduce("") { acc, element in
      guard let value = element.value as? Int8, value != 0 else { return acc }
      return acc + String(UnicodeScalar(UInt8(value)))
    }
    return id.isEmpty ? UIDevice.current.model : id
  }

  private func buildDeviceCameraInfoJson() -> String {
    let deviceTypes: [AVCaptureDevice.DeviceType] = [
      .builtInUltraWideCamera,
      .builtInWideAngleCamera,
      .builtInTelephotoCamera
    ]
    let discovery = AVCaptureDevice.DiscoverySession(
      deviceTypes: deviceTypes,
      mediaType: .video,
      position: .back
    )

    var rawSpecs: [(device: AVCaptureDevice, ffEq: Double, isMain: Bool)] = []
    var mainFf: Double = 24.0
    var maxSingleZoom: CGFloat = 1.0

    for dev in discovery.devices {
      let fovDeg = Double(dev.activeFormat.videoFieldOfView)
      let ffEq = fovDeg > 1.0 ? (18.0 / tan((fovDeg * .pi) / 360.0)) : 24.0
      let isMain = (dev.deviceType == .builtInWideAngleCamera)
      if isMain {
        mainFf = ffEq
        maxSingleZoom = dev.activeFormat.videoMaxZoomFactor
      }
      rawSpecs.append((device: dev, ffEq: ffEq, isMain: isMain))
    }

    rawSpecs.sort { $0.ffEq < $1.ffEq }

    var specs: [LensSpec] = []
    for item in rawSpecs {
      let ratio = item.ffEq / max(1.0, mainFf)
      let label: String
      if item.isMain {
        label = "1x"
      } else if ratio < 1.0 {
        label = String(format: "%.1fx", max(0.4, ratio))
      } else if abs(ratio - round(ratio)) < 0.15 {
        label = "\(Int(round(ratio)))x"
      } else {
        label = String(format: "%.1fx", ratio)
      }

      specs.append(LensSpec(
        cameraId: item.device.uniqueID,
        label: label,
        ffEqMm: (item.ffEq * 100).rounded() / 100,
        physFocalMm: 4.5,
        physW: 6.75,
        physH: 5.06,
        mp: 12.0,
        zoomRatio: 1.0,
        useZoomRatio: false,
        isMain: item.isMain
      ))
    }

    // For single-lens iPads / iPhones without dedicated telephoto hardware, synthesize a 2x digital stop
    if specs.count == 1 && maxSingleZoom >= 2.0 {
      let base = specs[0]
      specs.append(LensSpec(
        cameraId: base.cameraId,
        label: "2x",
        ffEqMm: (base.ffEqMm * 2.0 * 100).rounded() / 100,
        physFocalMm: base.physFocalMm,
        physW: base.physW,
        physH: base.physH,
        mp: base.mp,
        zoomRatio: 2.0,
        useZoomRatio: true,
        isMain: false
      ))
    }

    if specs.isEmpty {
      specs.append(LensSpec(
        cameraId: "",
        label: "1x",
        ffEqMm: 24.0,
        physFocalMm: 4.5,
        physW: 6.75,
        physH: 5.06,
        mp: 12.0,
        zoomRatio: 1.0,
        useZoomRatio: false,
        isMain: true
      ))
    }

    let info = DeviceCameraInfo(deviceModel: hardwareIdentifier(), lenses: specs)
    if let data = try? JSONEncoder().encode(info), let str = String(data: data, encoding: .utf8) {
      return str
    }
    return "{\"deviceModel\":\"iOS Device\",\"lenses\":[]}"
  }

  // MARK: - AVFoundation Live Camera Capture
  private func openNativeCamera(cameraId: String, zoomRatio: CGFloat) {
    nativeCamWanted = true
    let targetZoom = zoomRatio > 0.2 ? zoomRatio : 1.0

    let status = AVCaptureDevice.authorizationStatus(for: .video)
    if status == .notDetermined {
      AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
        if granted {
          self?.openNativeCamera(cameraId: cameraId, zoomRatio: targetZoom)
        } else {
          self?.notifyCameraError("Camera permission denied")
        }
      }
      return
    } else if status != .authorized {
      notifyCameraError("Camera permission denied")
      return
    }

    camQueue.async { [weak self] in
      guard let self = self else { return }

      // Fast zoom-only update if the same camera is already running
      if let session = self.captureSession, session.isRunning,
         let dev = self.activeDevice, !cameraId.isEmpty, dev.uniqueID == cameraId {
        do {
          try dev.lockForConfiguration()
          let clamped = max(dev.minAvailableVideoZoomFactor, min(dev.activeFormat.videoMaxZoomFactor, targetZoom))
          dev.videoZoomFactor = clamped
          dev.unlockForConfiguration()
          self.activeZoomRatio = clamped
          DispatchQueue.main.async {
            self.webView?.evaluateJavaScript(
              "window.onNativeZoomUpdated && window.onNativeZoomUpdated(\(clamped), 0);",
              completionHandler: nil
            )
          }
          return
        } catch {}
      }

      self.stopNativeCameraInternal()

      let chosenDevice: AVCaptureDevice?
      if !cameraId.isEmpty, let byId = AVCaptureDevice(uniqueID: cameraId) {
        chosenDevice = byId
      } else {
        chosenDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
      }

      guard let device = chosenDevice else {
        self.notifyCameraError("No back camera available")
        return
      }

      let session = AVCaptureSession()
      session.beginConfiguration()
      if session.canSetSessionPreset(.hd1280x720) {
        session.sessionPreset = .hd1280x720
      }

      do {
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
          session.commitConfiguration()
          self.notifyCameraError("Cannot add camera input")
          return
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: self.camQueue)

        guard session.canAddOutput(output) else {
          session.commitConfiguration()
          self.notifyCameraError("Cannot add video output")
          return
        }
        session.addOutput(output)
        session.commitConfiguration()

        try device.lockForConfiguration()
        if device.isFocusModeSupported(.continuousAutoFocus) {
          device.focusMode = .continuousAutoFocus
        }
        if device.isExposureModeSupported(.continuousAutoExposure) {
          device.exposureMode = .continuousAutoExposure
        }
        let clampedZoom = max(device.minAvailableVideoZoomFactor, min(device.activeFormat.videoMaxZoomFactor, targetZoom))
        device.videoZoomFactor = clampedZoom
        device.unlockForConfiguration()

        self.captureSession = session
        self.videoOutput = output
        self.activeDevice = device
        self.activeCameraId = device.uniqueID
        self.activeZoomRatio = clampedZoom

        self.updateVideoConnectionOrientation()
        session.startRunning()

        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let w = dims.width > 0 ? Int(dims.width) : 1280
        let h = dims.height > 0 ? Int(dims.height) : 720
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let streamUrl = "http://127.0.0.1:\(self.mjpegPort)/stream.mjpeg?cam=\(device.uniqueID)&t=\(nowMs)"
        let escUrl = self.escapeForJsString(streamUrl)
        let escId = self.escapeForJsString(device.uniqueID)

        DispatchQueue.main.async {
          self.webView?.evaluateJavaScript(
            "window.onNativeCameraReady && window.onNativeCameraReady(\"\(escUrl)\", \"\(escId)\", \(clampedZoom), \(w), \(h), 0);",
            completionHandler: nil
          )
        }
      } catch {
        session.commitConfiguration()
        self.notifyCameraError(error.localizedDescription)
      }
    }
  }

  private func stopNativeCameraInternal() {
    closeAllMjpegClients()
    if let session = captureSession {
      if session.isRunning {
        session.stopRunning()
      }
    }
    captureSession = nil
    videoOutput = nil
    activeDevice = nil
  }

  private func updateVideoConnectionOrientation() {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      let uiOri = self.view.window?.windowScene?.interfaceOrientation ?? .landscapeRight
      let targetOri: AVCaptureVideoOrientation = (uiOri == .landscapeLeft) ? .landscapeLeft : .landscapeRight
      self.camQueue.async {
        if let conn = self.videoOutput?.connection(with: .video), conn.isVideoOrientationSupported {
          conn.videoOrientation = targetOri
        }
      }
    }
  }

  private func notifyCameraError(_ msg: String) {
    let esc = escapeForJsString(msg)
    DispatchQueue.main.async { [weak self] in
      self?.webView?.evaluateJavaScript(
        "window.onNativeCameraError && window.onNativeCameraError(\"\(esc)\");",
        completionHandler: nil
      )
    }
  }

  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    if nowMs - lastFrameTimeMs < 28 { return }
    lastFrameTimeMs = nowMs

    clientsLock.lock()
    let hasClients = !mjpegClients.isEmpty
    clientsLock.unlock()
    if !hasClients { return }

    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let opts: [CIImageRepresentationOption: Any] = [
      kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.80
    ]
    if let jpegData = ciContext.jpegRepresentation(of: ciImage, colorSpace: colorSpace, options: opts) {
      broadcastJpegFrame(jpegData)
    }
  }

  // MARK: - Localhost MJPEG Stream Server (BSD Sockets)
  private func startMjpegServer() {
    if serverFd >= 0 && mjpegPort > 0 { return }

    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return }

    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(0)
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bindRes = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindRes == 0 else {
      close(fd)
      return
    }

    var boundAddr = sockaddr_in()
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getsockname(fd, $0, &boundLen)
      }
    }
    guard nameRes == 0, listen(fd, 8) == 0 else {
      close(fd)
      return
    }

    self.serverFd = fd
    self.mjpegPort = UInt16(bigEndian: boundAddr.sin_port)

    mjpegQueue.async { [weak self] in
      while let self = self, self.serverFd >= 0 {
        var clientAddr = sockaddr_in()
        var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            accept(self.serverFd, $0, &clientLen)
          }
        }
        if clientFd < 0 { break }

        var noSigPipe: Int32 = 1
        setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Drain HTTP request header briefly
        var reqBuf = [UInt8](repeating: 0, count: 1024)
        _ = recv(clientFd, &reqBuf, reqBuf.count, 0)

        let hdr =
          "HTTP/1.1 200 OK\r\n" +
          "Access-Control-Allow-Origin: *\r\n" +
          "Cache-Control: no-store, no-cache, must-revalidate, max-age=0\r\n" +
          "Pragma: no-cache\r\n" +
          "Connection: close\r\n" +
          "Content-Type: multipart/x-mixed-replace; boundary=frame\r\n\r\n"

        if let hdrData = hdr.data(using: .utf8), self.sendAll(fd: clientFd, data: hdrData) {
          self.clientsLock.lock()
          self.mjpegClients.append(clientFd)
          self.clientsLock.unlock()
        } else {
          close(clientFd)
        }
      }
    }
  }

  private func stopMjpegServer() {
    closeAllMjpegClients()
    if serverFd >= 0 {
      close(serverFd)
      serverFd = -1
    }
  }

  private func closeAllMjpegClients() {
    clientsLock.lock()
    let list = mjpegClients
    mjpegClients.removeAll()
    clientsLock.unlock()
    for cfd in list {
      close(cfd)
    }
  }

  private func sendAll(fd: Int32, data: Data) -> Bool {
    return data.withUnsafeBytes { rawBuf -> Bool in
      guard let basePtr = rawBuf.baseAddress else { return false }
      var totalSent = 0
      let count = data.count
      while totalSent < count {
        let sent = Darwin.send(fd, basePtr.advanced(by: totalSent), count - totalSent, 0)
        if sent <= 0 { return false }
        totalSent += sent
      }
      return true
    }
  }

  private func broadcastJpegFrame(_ jpegData: Data) {
    clientsLock.lock()
    let targets = mjpegClients
    clientsLock.unlock()
    if targets.isEmpty { return }

    let headerStr = "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpegData.count)\r\n\r\n"
    guard let headerData = headerStr.data(using: .utf8),
          let footerData = "\r\n".data(using: .utf8) else { return }

    var deadFds: [Int32] = []
    for cfd in targets {
      let ok = sendAll(fd: cfd, data: headerData)
        && sendAll(fd: cfd, data: jpegData)
        && sendAll(fd: cfd, data: footerData)
      if !ok {
        deadFds.append(cfd)
      }
    }

    if !deadFds.isEmpty {
      clientsLock.lock()
      mjpegClients.removeAll { deadFds.contains($0) }
      clientsLock.unlock()
      for dfd in deadFds {
        close(dfd)
      }
    }
  }

  // MARK: - Save Captured Frame to Apple Photos
  private func saveBase64ImageToPhotos(dataUrl: String, fileName: String) {
    var b64 = dataUrl
    if let commaRange = b64.range(of: ",") {
      b64 = String(b64[commaRange.upperBound...])
    }
    guard let imgData = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
          let image = UIImage(data: imgData) else { return }

    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
      guard status == .authorized || status == .limited else { return }
      PHPhotoLibrary.shared().performChanges({
        let req = PHAssetCreationRequest.creationRequestForAsset(from: image)
        req.creationDate = Date()
      }, completionHandler: nil)
    }
  }

  // MARK: - 3D .cube LUT Document Picker
  private func presentLutPicker() {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
      picker.delegate = self
      picker.allowsMultipleSelection = false
      self.present(picker, animated: true, completion: nil)
    }
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let url = urls.first else { return }
    let fileName = url.lastPathComponent
    if let fileData = try? Data(contentsOf: url) {
      let b64 = fileData.base64EncodedString()
      let escName = escapeForJsString(fileName)
      DispatchQueue.main.async { [weak self] in
        self?.webView?.evaluateJavaScript(
          "window.onNativeLutSelected && window.onNativeLutSelected(\"\(escName)\", \"\(b64)\");",
          completionHandler: nil
        )
      }
    }
  }

  // MARK: - Native PDF / AirPrint Sheet
  private func presentPrintSheet(jobName: String) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let wv = self.webView else { return }
      let info = UIPrintInfo(dictionary: nil)
      info.outputType = .general
      info.jobName = jobName.isEmpty ? "Viewfinder Pro" : jobName

      let printer = UIPrintInteractionController.shared
      printer.printInfo = info
      printer.printFormatter = wv.viewPrintFormatter()
      printer.present(animated: true, completionHandler: nil)
    }
  }

  private func escapeForJsString(_ s: String) -> String {
    return s
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: "")
  }
}
