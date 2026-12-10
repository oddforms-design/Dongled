//
//  WebcamStreamer.swift
//  Dongled
//
//  Streams the iPad's built-in camera to the local network while Dongled shows the capture card.
//  HTTP server on port 8081 (advertised over Bonjour as _ipadcam._tcp):
//    /          small HTML page with the live picture
//    /stream    MJPEG (multipart/x-mixed-replace) for browsers, OBS, VLC
//    /raw       length-prefixed JPEG frames (4-byte big-endian size + JPEG) for the Windows virtual camera
//    /snapshot  single JPEG
//

import AVFoundation
import CoreImage
import Network
import UIKit

final class WebcamStreamer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {

    static let port: UInt16 = 8081
    static let bonjourType = "_ipadcam._tcp"

    /// Status messages for the UI (always delivered on the main thread)
    var onStatus: ((String) -> Void)?

    private(set) var wantsRunning = false
    private(set) var position: AVCaptureDevice.Position = .front

    /// On iPad the capture card owner hosts the camera in its multi-camera session
    weak var host: CaptureManager? {
        didSet {
            host?.onWebcamSession = { [weak self] session, reason in
                self?.sessionQueue.async { self?.hostDidUpdate(session, reason: reason) }
            }
        }
    }

    private let sessionQueue = DispatchQueue(label: "com.Dongled.webcam.session")
    private let videoQueue = DispatchQueue(label: "com.Dongled.webcam.video")
    private let netQueue = DispatchQueue(label: "com.Dongled.webcam.net")

    /// The session currently delivering camera frames (ours or the host's)
    private var session: AVCaptureSession?
    private var ownsSession = false
    private var hosted = false
    private var camera: AVCaptureDevice?
    private var output: AVCaptureVideoDataOutput?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var listener: NWListener?
    private let ciContext = CIContext()
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    private enum ClientKind { case mjpeg, raw }
    private final class Client {
        let connection: NWConnection
        let kind: ClientKind
        var sending = false
        init(connection: NWConnection, kind: ClientKind) { self.connection = connection; self.kind = kind }
    }
    /// Accessed only on netQueue
    private var clients: [ObjectIdentifier: Client] = [:]
    private var lastJPEG: Data?
    /// Read on videoQueue without locking; a stale value only costs one frame
    private var hasClients = false

    // MARK: - Public

    func start() {
        wantsRunning = true
        startListener()
        sessionQueue.async { self.startSession() }
    }

    func stop() {
        wantsRunning = false
        sessionQueue.async { self.stopSession() }
        netQueue.async {
            self.clients.values.forEach { $0.connection.cancel() }
            self.clients.removeAll()
            self.hasClients = false
            self.listener?.cancel()
            self.listener = nil
        }
        status("Webcam off")
    }

    func switchCamera() {
        position = (position == .front) ? .back : .front
        guard wantsRunning else { return }
        sessionQueue.async {
            self.stopSession()
            self.startSession()
        }
    }

    /// Camera is suspended by iPadOS in the background; call this when the app is active again.
    func resumeIfNeeded() {
        guard wantsRunning else { return }
        startListener()
        sessionQueue.async {
            if self.hosted {
                /// The host restarts its own session; only retry if it gave up
                if self.session == nil {
                    self.stopSession()
                    self.startSession()
                }
            } else if self.session?.isRunning != true {
                self.stopSession()
                self.startSession()
            }
        }
    }

    static func localIPAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let iface = ptr.pointee
            guard let sa = iface.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: iface.ifa_name)
            guard name == "en0" || (address == nil && name.hasPrefix("en")) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            address = String(cString: host)
            if name == "en0" { break }
        }
        return address
    }

    // MARK: - Capture

    private func makeOutput() -> AVCaptureVideoDataOutput {
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: videoQueue)
        return output
    }

    private func startSession() {
        guard wantsRunning, session == nil, !hosted else { return }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            status("Camera not found")
            return
        }
        let output = makeOutput()
        camera = device
        self.output = output

        if let host, host.canHostWebcam {
            /// Share one multi-camera session with the capture card
            hosted = true
            status("Starting webcam…")
            host.setWebcam(camera: device, output: output)
            return
        }

        let session = AVCaptureSession()
        session.beginConfiguration()
        if session.isMultitaskingCameraAccessSupported {
            session.isMultitaskingCameraAccessEnabled = true
        }
        if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        } else if session.canSetSessionPreset(.hd1280x720) {
            session.sessionPreset = .hd1280x720
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                status("Unable to use the camera")
                session.commitConfiguration()
                return
            }
            session.addInput(input)
        } catch {
            status("Camera error: \(error.localizedDescription)")
            session.commitConfiguration()
            return
        }
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()

        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            device.unlockForConfiguration()
        } catch {}

        ownsSession = true
        adopt(session)
        session.startRunning()
        announceOn()
    }

    /// The host built (or rebuilt) a session carrying our output, or could not.
    private func hostDidUpdate(_ newSession: AVCaptureSession?, reason: String) {
        guard hosted, wantsRunning else { return }
        if let old = session { NotificationCenter.default.removeObserver(self, name: nil, object: old) }
        session = nil
        guard let newSession else {
            if reason != "off" { status("Webcam unavailable: \(reason)") }
            return
        }
        adopt(newSession)
        announceOn()
    }

    private func adopt(_ session: AVCaptureSession) {
        self.session = session
        if let camera, let output { setUpRotation(camera: camera, output: output) }
        NotificationCenter.default.addObserver(self, selector: #selector(sessionInterrupted(_:)), name: AVCaptureSession.wasInterruptedNotification, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionInterruptionEnded(_:)), name: AVCaptureSession.interruptionEndedNotification, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionRuntimeError(_:)), name: AVCaptureSession.runtimeErrorNotification, object: session)
    }

    // Keep the picture upright whatever way the iPad is held
    private func setUpRotation(camera: AVCaptureDevice, output: AVCaptureVideoDataOutput) {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil)
        rotationCoordinator = coordinator
        let applyRotation: () -> Void = { [weak output, weak coordinator] in
            guard let connection = output?.connection(with: .video), let coordinator else { return }
            let angle = coordinator.videoRotationAngleForHorizonLevelCapture
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        }
        applyRotation()
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] _, _ in
            self?.sessionQueue.async { applyRotation() }
        }
    }

    private func announceOn() {
        let cam = position == .front ? "front" : "back"
        let mode = (session is AVCaptureMultiCamSession) ? " + capture" : ""
        status("Webcam on (\(cam)\(mode)) • \(Self.localIPAddress() ?? "iPad"):\(Self.port)")
    }

    private func stopSession() {
        if let session { NotificationCenter.default.removeObserver(self, name: nil, object: session) }
        rotationObservation = nil
        rotationCoordinator = nil
        if hosted {
            hosted = false
            host?.setWebcam(camera: nil, output: nil)
        } else if ownsSession, let session {
            session.stopRunning()
            session.inputs.forEach { session.removeInput($0) }
            session.outputs.forEach { session.removeOutput($0) }
        }
        ownsSession = false
        session = nil
        camera = nil
        output = nil
    }

    @objc private func sessionInterrupted(_ note: Notification) {
        var reason = "unknown"
        if let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int,
           let r = AVCaptureSession.InterruptionReason(rawValue: raw) {
            switch r {
            case .videoDeviceNotAvailableInBackground: reason = "app in background"
            case .videoDeviceInUseByAnotherClient: reason = "camera in use by another app/session"
            case .videoDeviceNotAvailableWithMultipleForegroundApps: reason = "multiple apps on screen"
            case .videoDeviceNotAvailableDueToSystemPressure: reason = "system pressure"
            case .audioDeviceInUseByAnotherClient: reason = "audio in use"
            default: reason = "code \(raw)"
            }
        }
        status("Webcam interrupted: \(reason)")
    }

    @objc private func sessionInterruptionEnded(_ note: Notification) {
        status("Webcam resumed • \(Self.localIPAddress() ?? "iPad"):\(Self.port)")
    }

    @objc private func sessionRuntimeError(_ note: Notification) {
        let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
        status("Webcam error: \(err?.localizedDescription ?? "?")")
        sessionQueue.asyncAfter(deadline: .now() + 1) {
            self.stopSession()
            self.startSession()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard hasClients, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let options = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.75]
        guard let jpeg = ciContext.jpegRepresentation(of: image, colorSpace: colorSpace, options: options) else { return }
        netQueue.async { self.broadcast(jpeg) }
    }

    // MARK: - Network

    private func startListener() {
        netQueue.async {
            guard self.listener == nil else { return }
            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
                listener.service = NWListener.Service(name: UIDevice.current.name, type: Self.bonjourType)
                listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
                listener.stateUpdateHandler = { [weak self] state in
                    if case .failed(let error) = state {
                        self?.status("Network error: \(error.localizedDescription)")
                        self?.netQueue.async {
                            self?.listener?.cancel()
                            self?.listener = nil
                        }
                    }
                }
                listener.start(queue: self.netQueue)
                self.listener = listener
            } catch {
                self.status("Network error: \(error.localizedDescription)")
            }
        }
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: netQueue)
        readRequest(conn, buffer: Data())
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                let path = header.split(separator: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                self.route(conn, path: path)
            } else if error != nil || isComplete || buf.count > 16_384 {
                conn.cancel()
            } else {
                self.readRequest(conn, buffer: buf)
            }
        }
    }

    private func route(_ conn: NWConnection, path: String) {
        let clean = path.split(separator: "?").first.map(String.init) ?? path
        switch clean {
        case "/stream":
            let head = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nCache-Control: no-cache\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\n\r\n"
            addClient(conn, kind: .mjpeg, head: head)
        case "/raw":
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
            addClient(conn, kind: .raw, head: head)
        case "/snapshot", "/snapshot.jpg":
            if let jpeg = lastJPEG {
                var resp = Data("HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\nConnection: close\r\n\r\n".utf8)
                resp.append(jpeg)
                conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
            } else {
                respond(conn, "503 Service Unavailable", "text/plain", "No frame yet")
            }
        case "/":
            let html = """
            <!DOCTYPE html><html><head><meta charset="utf-8"><title>iPad Webcam</title>
            <style>html,body{margin:0;height:100%;background:#000}img{width:100vw;height:100vh;object-fit:contain;display:block}</style>
            </head><body><img src="/stream"></body></html>
            """
            respond(conn, "200 OK", "text/html; charset=utf-8", html)
        default:
            respond(conn, "404 Not Found", "text/plain", "not found")
        }
    }

    private func respond(_ conn: NWConnection, _ code: String, _ type: String, _ body: String) {
        let bytes = Data(body.utf8)
        var resp = Data("HTTP/1.1 \(code)\r\nContent-Type: \(type)\r\nContent-Length: \(bytes.count)\r\nConnection: close\r\n\r\n".utf8)
        resp.append(bytes)
        conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func addClient(_ conn: NWConnection, kind: ClientKind, head: String) {
        let client = Client(connection: conn, kind: kind)
        let id = ObjectIdentifier(conn)
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.removeClient(id)
            default: break
            }
        }
        conn.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil { self?.removeClient(id) }
        })
        clients[id] = client
        hasClients = true
        status("Computer connected (\(clients.count))")
    }

    private func removeClient(_ id: ObjectIdentifier) {
        netQueue.async {
            guard let c = self.clients.removeValue(forKey: id) else { return }
            c.connection.cancel()
            self.hasClients = !self.clients.isEmpty
        }
    }

    private func broadcast(_ jpeg: Data) {
        lastJPEG = jpeg
        for (id, client) in clients where !client.sending {
            var packet = Data()
            switch client.kind {
            case .mjpeg:
                packet.append(Data("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8))
                packet.append(jpeg)
                packet.append(Data("\r\n".utf8))
            case .raw:
                var size = UInt32(jpeg.count).bigEndian
                packet.append(Data(bytes: &size, count: 4))
                packet.append(jpeg)
            }
            client.sending = true
            client.connection.send(content: packet, completion: .contentProcessed { [weak self, weak client] error in
                guard let self else { return }
                self.netQueue.async {
                    client?.sending = false
                    if error != nil { self.removeClient(id) }
                }
            })
        }
    }

    private func status(_ text: String) {
        print("Webcam: \(text)")
        DispatchQueue.main.async { self.onStatus?(text) }
    }
}
