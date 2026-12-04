import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera
import AVFoundation

@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0
    @Published private(set) var actualResolution = "No frame"
    private var preferHighResolution = true

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false

    // DAT SDK
    private var streamSession: MWDATCamera.Stream?
    private var deviceSession: DeviceSession?
    private var cameraCapability: Camera?
    private var deviceErrorToken: AnyListenerToken?
    private var audioToken: AnyListenerToken?
    private var audioRequested = false
    @Published private(set) var nativeAudioStatus = "Off"
    @Published private(set) var detailPhotoStatus = "Ready"
    @Published private(set) var capturingDetailPhoto = false
    private var photoStateToken: AnyListenerToken?
    private var photoDataToken: AnyListenerToken?
    private var photoErrorToken: AnyListenerToken?
    private var photoState: PhotoState = .stopped
    private var capturedPhotoData: Data?
    private var photoFailure: String?
    private var lastAudioAt = Date.distantPast
    private var audioPackets = 0
    var onAudioFrame: ((AVAudioPCMBuffer) -> Void)?
    var hasNativeAudio: Bool {
        audioRequested && Date().timeIntervalSince(lastAudioAt) < 2.0
    }
    private var deviceSelector: AutoDeviceSelector?
    private var stateToken: AnyListenerToken?
    private var frameToken: AnyListenerToken?
    private var errorToken: AnyListenerToken?
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var attemptID = UUID()
    private var wantsStream = false
    private var registrationRequested = false
    private var lastStreamError: String?
    private var sawStartTransition = false

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.9, highResolution: Bool = true, nativeAudio: Bool = false) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
        self.preferHighResolution = highResolution
        self.audioRequested = nativeAudio
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                switch state {
                case .registered:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    self.registrationRequested = false
                    print("[RayBan] Registration complete")
                    if self.wantsStream {
                        try? self.start()
                    }
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .available, .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
                @unknown default:
                    break
                }
            }
        }

        // Check current state
        let currentState = wearables.registrationState
        switch currentState {
        case .registered:
            isRegistered = true
            registrationState = "registered"
        case .registering:
            registrationState = "registering"
        case .available, .unavailable:
            registrationState = "unregistered"
        @unknown default:
            break
        }
    }

    func register() async {
        guard !registrationRequested else { return }
        if Wearables.shared.registrationState == .registered {
            isRegistered = true
            registrationState = "registered"
        }
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            registrationRequested = true
            try await Wearables.shared.startRegistration()
        } catch {
            registrationRequested = false
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        wantsStream = true
        guard startTask == nil, !capturingDetailPhoto else { return }

        // A stopped or failed session must not block a new start.
        if let oldSession = streamSession {
            let failed: Bool
            if case .error = connectionStatus { failed = true } else { failed = false }
            guard oldSession.state == .stopped || failed else { return }
            releaseStream()
        }

        let wearables = Wearables.shared
        guard wearables.registrationState == .registered else {
            isRegistered = false
            connectionStatus = .connecting
            if wearables.registrationState != .registering {
                Task { await register() }
            }
            return
        }
        isRegistered = true
        registrationState = "registered"
        connectionStatus = .connecting
        lastStreamError = nil
        sawStartTransition = false
        let id = UUID()
        attemptID = id
        let pendingStop = stopTask

        startTask = Task { @MainActor [weak self] in
            await pendingStop?.value
            guard let self, self.attemptID == id, self.wantsStream, !Task.isCancelled else { return }
            defer { if self.attemptID == id { self.startTask = nil } }
            do {
                let status = try await wearables.checkPermissionStatus(.camera)
                guard self.attemptID == id, self.wantsStream, !Task.isCancelled else { return }
                if status != .granted {
                    let result = try await wearables.requestPermission(.camera)
                    guard self.attemptID == id, self.wantsStream, !Task.isCancelled else { return }
                    guard result == .granted else {
                        self.connectionStatus = .error("Camera permission denied. Grant access in Meta AI.")
                        return
                    }
                }
                var enableAudio = self.audioRequested
                if enableAudio {
                    self.nativeAudioStatus = "Checking Meta microphone permission"
                    do {
                        let permission = try await wearables.checkPermissionStatus(.microphone)
                        guard self.attemptID == id, self.wantsStream, !Task.isCancelled else { return }
                        if permission != .granted {
                            enableAudio = try await wearables.requestPermission(.microphone) == .granted
                        }
                    } catch {
                        enableAudio = false
                        self.nativeAudioStatus = "Meta mic unavailable: \(error.localizedDescription)"
                    }
                    guard self.attemptID == id, self.wantsStream, !Task.isCancelled else { return }
                    if !enableAudio { self.nativeAudioStatus = "Meta microphone denied/unavailable; video only" }
                } else {
                    self.nativeAudioStatus = "Off"
                }
                self.deviceMonitorTask?.cancel()
                let selector = AutoDeviceSelector(wearables: wearables)
                self.deviceSelector = selector
                self.deviceMonitorTask = Task { @MainActor [weak self] in
                    for await device in selector.activeDeviceStream() {
                        guard let self, self.attemptID == id, !Task.isCancelled else { return }
                        self.hasActiveDevice = device != nil
                        self.glassesName = device != nil ? "Ray-Ban Meta" : "No Device"
                    }
                }
                // Allow the SDK to finish device discovery before opening its stream.
                for _ in 0..<75 {
                    if selector.activeDevice != nil { break }
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
                guard self.attemptID == id, self.wantsStream, !Task.isCancelled else { return }
                guard selector.activeDevice != nil else {
                    self.connectionStatus = .error("No available glasses. Check power, Bluetooth and Developer Mode, then retry.")
                    return
                }
                try await Task.sleep(nanoseconds: 2_000_000_000)
                guard self.attemptID == id, self.wantsStream, !Task.isCancelled else { return }
                guard selector.activeDevice != nil else {
                    self.connectionStatus = .error("Glasses became unavailable. Reconnect and retry.")
                    return
                }

                // DAT 1.1: start the device session before attaching Camera.
                let parent = try wearables.createSession(deviceSelector: selector)
                self.deviceSession = parent
                self.deviceErrorToken = parent.errorPublisher.listen { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self, self.attemptID == id else { return }
                        self.lastStreamError = error.localizedDescription
                        self.connectionStatus = .error(error.localizedDescription)
                    }
                }
                try parent.start()
                for _ in 0..<100 {
                    if parent.state == .started { break }
                    if parent.state == .stopped || self.lastStreamError != nil { break }
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
                guard self.attemptID == id, self.wantsStream, !Task.isCancelled else { return }
                guard parent.state == .started else {
                    let reason = self.lastStreamError ?? "Device session did not start: \(parent.state)"
                    self.connectionStatus = .error(reason)
                    parent.stop()
                    return
                }
                let config = StreamConfiguration(
                    videoCodec: .raw,
                    audioCodec: enableAudio ? .pcm(sampleRate: .rate16000, numberOfChannels: 1) : nil,
                    resolution: self.preferHighResolution ? .high : .medium,
                    frameRate: 15
                )
                guard let camera = try parent.addCamera(config: config) else {
                    self.connectionStatus = .error("DAT did not attach a camera.")
                    parent.stop()
                    return
                }
                self.cameraCapability = camera
                let session = camera.stream
                self.streamSession = session
                self.lastAudioAt = .distantPast
                self.audioPackets = 0
                if enableAudio {
                    self.nativeAudioStatus = "Waiting for DAT audio packets"
                    self.audioToken = session.audioFramePublisher.listen { [weak self] frame in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptID == id, self.audioRequested else { return }
                            self.lastAudioAt = Date()
                            self.audioPackets += 1
                            if self.audioPackets == 1 || self.audioPackets % 25 == 0 {
                                self.nativeAudioStatus = "DAT mic: \(self.audioPackets) packets received"
                            }
                            self.onAudioFrame?(frame.pcmBuffer)
                        }
                    }
                }
                self.stateToken = session.statePublisher.listen { [weak self] (state: StreamState) in
                    Task { @MainActor [weak self] in
                        guard let self, self.attemptID == id else { return }
                        print("[RayBan] State: \(state)")
                        switch state {
                        case .streaming:
                            self.sawStartTransition = true
                            self.lastStreamError = nil
                            self.isRunning = true
                            self.connectionStatus = .connected
                        case .stopped:
                            self.isRunning = false
                            if self.capturingDetailPhoto { return }
                            self.latestFrame = nil
                            self.latestImage = nil
                            if self.sawStartTransition || self.lastStreamError != nil {
                                self.connectionStatus = .error(self.lastStreamError ?? "Stream stopped. Tap Retry Camera Stream.")
                            }
                        case .waitingForDevice, .starting, .stopping:
                            if self.capturingDetailPhoto { return }
                            self.sawStartTransition = true
                            self.isRunning = false
                            self.latestFrame = nil
                            if self.lastStreamError == nil { self.connectionStatus = .connecting }
                        case .paused:
                            self.sawStartTransition = true
                            self.isRunning = false
                            self.latestFrame = nil
                            self.connectionStatus = .error("Stream paused. Wear glasses and tap the side touchpad to resume.")
                        @unknown default:
                            break
                        }
                    }
                }
                self.frameToken = session.videoFramePublisher.listen { [weak self] (frame: VideoFrame) in
                    Task { @MainActor [weak self] in
                        guard let self, self.attemptID == id, self.isRunning else { return }
                        guard let image = frame.makeUIImage() else { return }
                        self.latestImage = image
                        self.frameCount += 1
                        if let cg = image.cgImage {
                            let size = "\(cg.width) × \(cg.height)"
                            if self.actualResolution != size { self.actualResolution = size }
                        }
                        let now = Date()
                        if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval,
                           let jpeg = image.jpegData(compressionQuality: self.jpegQuality) {
                            self.lastCaptureTime = now
                            self.latestFrame = jpeg
                        }
                    }
                }
                self.errorToken = session.errorPublisher.listen { [weak self] (error: StreamError) in
                    Task { @MainActor [weak self] in
                        guard let self, self.attemptID == id else { return }
                        let message = self.formatError(error)
                        if error == .audioStreamingError {
                            self.nativeAudioStatus = "DAT audio failed: " + message
                            self.lastAudioAt = .distantPast
                        }
                        if self.capturingDetailPhoto { self.photoFailure = message; return }
                        self.lastStreamError = message
                        self.isRunning = false
                        self.latestFrame = nil
                        self.connectionStatus = .error(message)
                        print("[RayBan] Error: \(error)")
                    }
                }
                session.start()
                guard self.attemptID == id, self.wantsStream, !Task.isCancelled else { return }
                for _ in 0..<120 {
                    if self.isRunning || self.lastStreamError != nil { return }
                    if session.state == .stopped && self.sawStartTransition { break }
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
                guard self.attemptID == id, self.wantsStream, !Task.isCancelled else { return }
                if !self.isRunning {
                    let message = self.lastStreamError ?? "Camera did not start (SDK state: \(session.state)). Retry Camera Stream."
                    self.lastStreamError = message
                    self.connectionStatus = .error(message)
                    session.stop()
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.attemptID == id, self.wantsStream else { return }
                self.connectionStatus = .error("Camera setup failed: \(String(describing: error))")
            }
        }
    }

    private func releaseStream() {
        // Invalidate old callbacks before releasing the SDK session.
        attemptID = UUID()
        let oldStart = startTask
        let oldStop = stopTask
        let oldSession = streamSession
        let oldCamera = cameraCapability
        let oldParent = deviceSession
        oldStart?.cancel()
        startTask = nil
        stateToken = nil
        frameToken = nil
        errorToken = nil
        audioToken = nil
        deviceErrorToken = nil
        photoStateToken = nil
        photoDataToken = nil
        photoErrorToken = nil
        capturingDetailPhoto = false
        capturedPhotoData = nil
        lastAudioAt = .distantPast
        nativeAudioStatus = "Off"
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        streamSession = nil
        cameraCapability = nil
        deviceSession = nil
        deviceSelector = nil
        isRunning = false
        latestFrame = nil
        latestImage = nil
        lastCaptureTime = .distantPast
        actualResolution = "No frame"
        stopTask = Task {
            await oldStop?.value
            await oldStart?.value
            oldSession?.stop()
            oldCamera?.stop()
            oldParent?.stop()
            // DAT device teardown is asynchronous internally.
            for _ in 0..<50 {
                if oldParent == nil || oldParent?.state == .stopped { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    func stop() {
        wantsStream = false
        releaseStream()
        connectionStatus = .disconnected
        glassesName = "Not Connected"
        hasActiveDevice = false
    }

    func retry() {
        wantsStream = true
        releaseStream()
        try? start()
    }

    func consumeFrame() -> Data? {
        guard isRunning, Date().timeIntervalSince(lastCaptureTime) <= max(3.0, frameInterval * 3) else { return nil }
        // Encode at the current slider setting, including changes made mid-stream.
        return latestImage?.jpegData(compressionQuality: jpegQuality) ?? latestFrame
    }

    // Opt-in high detail still. Retain the same device session, suspend the
    // stream for the photo, then resume it. Never save the image to disk.
    func captureDetailPhoto() async -> Data? {
        guard isRunning, !capturingDetailPhoto, let camera = cameraCapability,
              let stream = streamSession else { return nil }
        let id = attemptID
        let photo = camera.photo
        capturingDetailPhoto = true
        capturedPhotoData = nil
        photoFailure = nil
        photoState = .stopped
        detailPhotoStatus = "Pausing preview for detailed photo"
        connectionStatus = .connecting
        isRunning = false
        stream.stop()
        defer {
            if attemptID == id {
                photoStateToken = nil
                photoDataToken = nil
                photoErrorToken = nil
                photo.stop()
                capturedPhotoData = nil
                capturingDetailPhoto = false
                if wantsStream {
                    stream.start()
                    connectionStatus = .connecting
                }
            }
        }
        do {
            for _ in 0..<50 {
                if stream.state == .stopped { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard attemptID == id, wantsStream, stream.state == .stopped else {
                detailPhotoStatus = "Could not stop preview"; return nil
            }
            photoStateToken = photo.statePublisher.listen { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.attemptID == id, self.capturingDetailPhoto else { return }
                    self.photoState = state
                }
            }
            photoDataToken = photo.photoDataPublisher.listen { [weak self] data in
                Task { @MainActor [weak self] in
                    guard let self, self.attemptID == id, self.capturingDetailPhoto else { return }
                    self.capturedPhotoData = data.imageData
                }
            }
            photoErrorToken = photo.errorPublisher.listen { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.attemptID == id, self.capturingDetailPhoto else { return }
                    self.photoFailure = error.localizedDescription
                }
            }
            photo.start()
            for _ in 0..<80 {
                if photoState == .started || photoFailure != nil { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard attemptID == id, wantsStream, photoState == .started, photoFailure == nil else {
                detailPhotoStatus = photoFailure ?? "Photo capability did not start"; return nil
            }
            detailPhotoStatus = "Capturing full-resolution photo"
            photo.capturePhoto(resolution: .full, quality: .high)
            for _ in 0..<250 {
                if capturedPhotoData != nil || photoFailure != nil { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard attemptID == id, wantsStream, let data = capturedPhotoData,
                  let image = UIImage(data: data), photoFailure == nil else {
                detailPhotoStatus = photoFailure ?? "Detail photo timed out"; return nil
            }
            // The gateway accepts a base64 JPEG of at most 3 MB. Preserve
            // original pixels when possible, reducing size only as needed.
            let limit = 2_150_000
            let width = image.cgImage?.width ?? Int(image.size.width)
            let height = image.cgImage?.height ?? Int(image.size.height)
            var candidate = image
            for _ in 0..<4 {
                for quality in [CGFloat(0.92), CGFloat(0.8), CGFloat(0.65)] {
                    if let jpeg = candidate.jpegData(compressionQuality: quality), jpeg.count <= limit {
                        let sentWidth = candidate.cgImage?.width ?? Int(candidate.size.width)
                        let sentHeight = candidate.cgImage?.height ?? Int(candidate.size.height)
                        detailPhotoStatus = "Photo \(width)x\(height); sent \(sentWidth)x\(sentHeight)"
                        photo.stop()
                        for _ in 0..<50 {
                            if photoState == .stopped { break }
                            try await Task.sleep(nanoseconds: 100_000_000)
                        }
                        return jpeg
                    }
                }
                let size = CGSize(width: max(1, candidate.size.width * 0.75), height: max(1, candidate.size.height * 0.75))
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                candidate = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    candidate.draw(in: CGRect(origin: .zero, size: size))
                }
            }
            detailPhotoStatus = "Detail photo exceeded gateway image limit"
            return nil
        } catch {
            detailPhotoStatus = "Photo interrupted"
            return nil
        }
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }

    // MARK: - Error Formatting

    private func formatError(_ error: StreamError) -> String {
        error.localizedDescription
    }
}
