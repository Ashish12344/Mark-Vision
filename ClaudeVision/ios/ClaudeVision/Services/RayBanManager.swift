import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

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
    private var streamSession: StreamSession?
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

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.9, highResolution: Bool = true) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
        self.preferHighResolution = highResolution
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
        guard startTask == nil else { return }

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

                let config = StreamSessionConfig(videoCodec: .raw, resolution: self.preferHighResolution ? .high : .medium, frameRate: 15)
                let session = StreamSession(streamSessionConfig: config, deviceSelector: selector)
                self.streamSession = session

                self.stateToken = session.statePublisher.listen { [weak self] (state: StreamSessionState) in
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
                            self.latestFrame = nil
                            self.latestImage = nil
                            if self.sawStartTransition || self.lastStreamError != nil {
                                self.connectionStatus = .error(self.lastStreamError ?? "Stream stopped. Tap Retry Camera Stream.")
                            }
                        case .waitingForDevice, .starting, .stopping:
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
                self.errorToken = session.errorPublisher.listen { [weak self] (error: StreamSessionError) in
                    Task { @MainActor [weak self] in
                        guard let self, self.attemptID == id else { return }
                        let message = self.formatError(error)
                        self.lastStreamError = message
                        self.isRunning = false
                        self.latestFrame = nil
                        self.connectionStatus = .error(message)
                        print("[RayBan] Error: \(error)")
                    }
                }
                await session.start()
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
                    await session.stop()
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
        oldStart?.cancel()
        startTask = nil
        stateToken = nil
        frameToken = nil
        errorToken = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        streamSession = nil
        deviceSelector = nil
        isRunning = false
        latestFrame = nil
        latestImage = nil
        lastCaptureTime = .distantPast
        actualResolution = "No frame"
        stopTask = Task {
            await oldStop?.value
            await oldStart?.value
            await oldSession?.stop()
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

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }

    // MARK: - Error Formatting

    private func formatError(_ error: StreamSessionError) -> String {
        switch error {
        case .deviceNotFound: return "Glasses not found. Power on and open hinges."
        case .deviceNotConnected: return "Glasses disconnected. Check Bluetooth."
        case .permissionDenied: return "Camera permission denied. Grant in Meta AI app Settings."
        case .hingesClosed: return "Open the glasses hinges to stream."
        case .thermalCritical: return "Glasses overheating. Streaming paused."
        case .timeout: return "Connection timed out. Try again."
        case .videoStreamingError: return "Video stream failed. Restart app."
        case .internalError: return "Internal SDK error. Restart app."
        @unknown default: return "Unknown glasses error."
        }
    }
}
