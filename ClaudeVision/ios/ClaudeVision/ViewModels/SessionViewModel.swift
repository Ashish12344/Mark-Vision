import Foundation
import Combine
import UIKit

enum SessionState: String {
    case disconnected = "Disconnected"
    case idle = "Ready"
    case listening = "Listening"
    case thinking = "Thinking"
    case speaking = "Speaking"
}

@MainActor
class SessionViewModel: ObservableObject {
    @Published var state: SessionState = .disconnected
    @Published var transcript: [TranscriptMessage] = []
    @Published var currentTranscription: String = ""
    @Published var isConnected: Bool = false
    @Published var errorMessage: String?
    @Published var isProcessing: Bool = false
    @Published var connectionMode: ClaudeBridge.ConnectionMode = .gateway

    @Published var config: ClaudeConfig {
        didSet {
            bridge.updateConfig(config)
            speechManager.configureElevenLabs(
                apiKey: config.elevenLabsAPIKey,
                voiceId: config.elevenLabsVoiceId
            )
            speechManager.setVoice(config.elevenLabsVoiceId)
            speechManager.setPauseThreshold(config.speechPauseThreshold)
            cameraManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
            rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality, highResolution: config.preferHighResolution ?? true, nativeAudio: (config.useDATMicrophone ?? false) && !(config.usePhoneMicrophone ?? false))
            config.save()
        }
    }

    // Frame sources
    @Published var activeFrameSource: FrameSourceType = .iPhone {
        didSet { switchFrameSource() }
    }
    @Published var frameSourceStatus: FrameSourceStatus = .disconnected
    @Published var rayBanFrame: UIImage?

    // Mode system
    @Published var modeManager = ModeManager()

    // QR/Barcode toast
    @Published var codeToastMessage: String?
    @Published var codeToastDetectedCode: DetectedCode?

    let bridge: ClaudeBridge
    let speechManager = SpeechManager()
    let cameraManager = CameraManager()
    let rayBanManager = RayBanManager()
    private var cancellables = Set<AnyCancellable>()
    private var voiceStartTask: Task<Void, Never>?
    private var continuousVoice = false
    private var speechCompletion: AnyCancellable?

    init(config: ClaudeConfig = ClaudeConfig.load()) {
        self.config = config
        self.bridge = ClaudeBridge(config: config)
        setupBindings()
        setupBridgeCallbacks()
        setupCodeDetection()
        rayBanManager.startMonitoringRegistration()
        rayBanManager.onAudioFrame = { [weak self] buffer in
            self?.speechManager.acceptDATFrame(buffer)
        }
        speechManager.configureElevenLabs(
            apiKey: config.elevenLabsAPIKey,
            voiceId: config.elevenLabsVoiceId
        )

        // Forward Ray-Ban frames for SwiftUI reactivity
        rayBanManager.$latestImage
            .receive(on: RunLoop.main)
            .assign(to: &$rayBanFrame)

        // Forward Ray-Ban connection status
        rayBanManager.$connectionStatus
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, self.activeFrameSource == .rayBan else { return }
                self.frameSourceStatus = status
            }
            .store(in: &cancellables)

        // Forward bridge connection state
        bridge.$isConnected
            .receive(on: RunLoop.main)
            .assign(to: &$isConnected)

        bridge.$mode
            .receive(on: RunLoop.main)
            .assign(to: &$connectionMode)
    }

    // MARK: - Bridge Callbacks

    private func setupBridgeCallbacks() {
        // When Claude replies via the channel
        bridge.onReply = { [weak self] text, audioUrl in
            Task { @MainActor [weak self] in
                guard let self else { return }

                self.transcript.append(TranscriptMessage(role: .assistant, text: text))
                self.isProcessing = false

                if let audioUrl, let url = URL(string: audioUrl) {
                    // Play TTS audio from channel server
                    self.state = .speaking
                    self.speechManager.playRemoteAudio(url: url) { [weak self] in
                        Task { @MainActor in
                            guard let self, self.isConnected, self.state == .speaking else { return }
                            self.startListening()
                        }
                    }
                } else {
                    // Fallback to local TTS
                    self.state = .speaking
                    self.speechManager.speak(text)
                    self.observeSpeechCompletion()
                }
            }
        }

        bridge.onStatus = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if status == "connected" {
                    self.state = .idle
                    self.errorMessage = nil
                    try? AudioSessionManager.shared.configureForVoiceChat()
                    self.startActiveFrameSource()
                }
            }
        }

        bridge.onDisconnect = { [weak self] in
            Task { @MainActor in
                self?.state = .disconnected
            }
        }
    }

    // MARK: - QR/Barcode Detection

    private func setupCodeDetection() {
        cameraManager.$lastDetectedCode
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] code in
                guard let self else { return }
                self.handleDetectedCode(code)
            }
            .store(in: &cancellables)
    }

    private func handleDetectedCode(_ code: DetectedCode) {
        if modeManager.activeMode.id == "qr_scanner" {
            // In QR Scanner mode: automatically send to Claude
            let message = "I scanned a \(code.type) code: \(code.value). What is this?"
            Task { await self.sendText(message) }
        } else {
            // In other modes: show a toast notification
            codeToastDetectedCode = code
            codeToastMessage = "\(code.type): \(code.value)"
            // Auto-dismiss toast after 5 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                if self?.codeToastDetectedCode?.timestamp == code.timestamp {
                    self?.codeToastMessage = nil
                    self?.codeToastDetectedCode = nil
                }
            }
        }
    }

    func sendCodeToChat(_ code: DetectedCode) {
        codeToastMessage = nil
        codeToastDetectedCode = nil
        let message = "I scanned a \(code.type) code: \(code.value). What is this?"
        Task { await self.sendText(message) }
    }

    func copyCodeToClipboard(_ code: DetectedCode) {
        UIPasteboard.general.string = code.value
        codeToastMessage = "Copied!"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.codeToastMessage = nil
            self?.codeToastDetectedCode = nil
        }
    }

    // MARK: - Connection

    func connect() async {
        errorMessage = nil
        bridge.mode = .gateway
        guard !config.channelToken.isEmpty else {
            errorMessage = "Enter the Mark gateway token in Settings."
            return
        }
        do {
            let health = try await bridge.checkHealth()
            guard health.status == "ok" else { throw ClaudeBridgeError.invalidResponse }
            bridge.isConnected = true
            state = .idle
            startActiveFrameSource()
        } catch {
            bridge.isConnected = false
            state = .disconnected
            errorMessage = error.localizedDescription
        }
    }

    func disconnect() {
        continuousVoice = false
        voiceStartTask?.cancel()
        voiceStartTask = nil
        speechCompletion?.cancel()
        speechManager.stopListening()
        speechManager.stopSpeaking()
        cameraManager.stop()
        rayBanManager.stop()
        bridge.disconnect()
        frameSourceStatus = .disconnected
        state = .disconnected
    }

    func connectGlasses() async {
        if activeFrameSource != .rayBan {
            activeFrameSource = .rayBan
            return
        }
        if rayBanManager.isRegistered {
            continuousVoice = false
            voiceStartTask?.cancel()
            voiceStartTask = nil
            speechCompletion?.cancel()
            rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality, highResolution: config.preferHighResolution ?? true, nativeAudio: (config.useDATMicrophone ?? false) && !(config.usePhoneMicrophone ?? false))
            if speechManager.isListening { speechManager.stopListening() }
            if speechManager.isSpeaking { speechManager.stopSpeaking() }
            AudioSessionManager.shared.deactivate()
            if isConnected { state = .idle }
            rayBanManager.retry()
        } else {
            await rayBanManager.register()
        }
    }

    // MARK: - Frame Source

    private func switchFrameSource() {
        continuousVoice = false
        voiceStartTask?.cancel()
        voiceStartTask = nil
        speechCompletion?.cancel()
        if speechManager.isListening { speechManager.stopListening() }
        if speechManager.isSpeaking { speechManager.stopSpeaking() }
        AudioSessionManager.shared.deactivate()
        cameraManager.stop()
        rayBanManager.stop()
        if isConnected { state = .idle }
        startActiveFrameSource()
    }

    private func startActiveFrameSource() {
        do {
            switch activeFrameSource {
            case .iPhone:
                cameraManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try cameraManager.start()
                frameSourceStatus = .connected
            case .rayBan:
                rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality, highResolution: config.preferHighResolution ?? true, nativeAudio: (config.useDATMicrophone ?? false) && !(config.usePhoneMicrophone ?? false))
                try rayBanManager.start()
            }
            errorMessage = nil
        } catch {
            frameSourceStatus = .error(error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Interrupt

    func interruptSpeaking() {
        speechCompletion?.cancel()
        speechManager.stopSpeaking()
        state = .idle
        if continuousVoice { startListening() }
    }

    // MARK: - Voice

    func toggleListening() {
        if speechManager.isListening || voiceStartTask != nil {
            continuousVoice = false
            voiceStartTask?.cancel()
            voiceStartTask = nil
            speechManager.stopListening()
            AudioSessionManager.shared.deactivate()
            state = .idle
        } else {
            continuousVoice = true
            startListening()
        }
    }

    func startListening() {
        guard isConnected, !isProcessing, voiceStartTask == nil else { return }
        guard activeFrameSource != .rayBan || rayBanManager.isRunning else {
            errorMessage = "Start the glasses camera stream before enabling the microphone."
            state = .idle
            return
        }
        speechCompletion?.cancel()
        if speechManager.isSpeaking { speechManager.stopSpeaking() }
        let preferGlasses = activeFrameSource == .rayBan && !(config.usePhoneMicrophone ?? false)
        state = .idle
        errorMessage = nil
        voiceStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if preferGlasses && (self.config.useDATMicrophone ?? false) {
                    // No HFP session changes while DAT supplies microphone PCM.
                    if self.rayBanManager.hasNativeAudio {
                        try self.speechManager.startDATListening()
                    } else {
                        // Avoid requesting HFP when DAT audio is unavailable.
                        try await self.speechManager.startListening(preferGlasses: false)
                    }
                } else {
                    try await self.speechManager.startListening(preferGlasses: preferGlasses)
                }
                guard !Task.isCancelled else { return }
                self.state = .listening
                self.errorMessage = nil
            } catch is CancellationError {
                return
            } catch {
                self.continuousVoice = false
                self.state = .idle
                self.errorMessage = "Mic: \(error.localizedDescription)"
            }
            self.voiceStartTask = nil
        }
    }

    private func setupBindings() {
        speechManager.$transcribedText
            .receive(on: RunLoop.main)
            .assign(to: &$currentTranscription)

        speechManager.onSpeechPause = { [weak self] text in
            Task { @MainActor in
                await self?.handleUserSpeech(text)
            }
        }

        speechManager.setPauseThreshold(config.speechPauseThreshold)
        speechManager.onAudioError = { [weak self] message in
            guard let self else { return }
            self.continuousVoice = false
            self.speechCompletion?.cancel()
            self.errorMessage = message
            self.state = self.isConnected ? .idle : .disconnected
        }

        NotificationCenter.default.publisher(for: .audioInterruptionBegan)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.continuousVoice = false
                self?.voiceStartTask?.cancel()
                self?.voiceStartTask = nil
                self?.speechCompletion?.cancel()
                self?.speechManager.stopListening()
                self?.speechManager.stopSpeaking()
                self?.state = .idle
            }
            .store(in: &cancellables)
    }

    // MARK: - Send Message

    func sendText(_ text: String) async {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        await handleUserSpeech(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func handleUserSpeech(_ text: String) async {
        guard isConnected, !isProcessing else { return }
        voiceStartTask?.cancel()
        voiceStartTask = nil
        speechCompletion?.cancel()
        speechManager.stopListening()
        if speechManager.isSpeaking { speechManager.stopSpeaking() }
        isProcessing = true

        transcript.append(TranscriptMessage(role: .user, text: text))
        currentTranscription = ""
        state = .thinking
        errorMessage = nil

        // Prepend mode system prompt as context
        let modeContext = modeManager.activeMode.systemPrompt
        let fullText = "[Mode: \(modeManager.activeMode.name)] \(modeContext)\n\nUser: \(text)"

        // Grab latest frame
        var image: Data?
        let source: String
        switch activeFrameSource {
        case .iPhone:
            image = cameraManager.consumeFrame()
            source = "iphone"
        case .rayBan:
            image = rayBanManager.consumeFrame()
            source = "rayban"
            if config.detailPhotoNextQuestion == true {
                config.detailPhotoNextQuestion = false
                if let detailed = await rayBanManager.captureDetailPhoto() {
                    image = detailed
                } else {
                    // Do not silently claim a fresh full-resolution image.
                    errorMessage = "Detail photo failed. Using the earlier live frame if available."
                }
                guard isConnected, activeFrameSource == .rayBan else {
                    isProcessing = false
                    state = isConnected ? .idle : .disconnected
                    return
                }
            }
        }

        if activeFrameSource == .rayBan && image == nil {
            errorMessage = "No glasses camera frame yet. Check connection and camera permission."
            state = .idle
            isProcessing = false
            return
        }

        if bridge.mode == .channel {
            // Channel mode: send via WebSocket or HTTP upload
            if let imageData = image, imageData.count > 100_000 {
                // Large images: use HTTP multipart (avoids base64 bloat)
                do {
                    try await bridge.uploadImage(text: fullText, image: imageData, source: source)
                } catch {
                    print("[Session] Upload error, falling back to WS: \(error)")
                    bridge.sendMessage(text: fullText, image: imageData, source: source)
                }
            } else {
                // Small images or text-only: send via WebSocket
                bridge.sendMessage(text: fullText, image: image, source: source)
            }
            print("[Session] Sent to channel: \"\(text)\" with \(image != nil ? "image" : "no image") [mode: \(modeManager.activeMode.name)]")
            // Reply comes back via onReply callback — don't set isProcessing = false here

        } else {
            // Gateway mode: REST fallback
            do {
                let response = try await bridge.chatREST(text: fullText, images: image.map { [$0] } ?? [])
                guard isConnected else { isProcessing = false; return }
                transcript.append(TranscriptMessage(
                    role: .assistant,
                    text: response.text,
                    toolCalls: response.tool_calls
                ))
                state = .speaking
                speechManager.speak(response.text)
                if speechManager.isSpeaking { observeSpeechCompletion() }
                else { state = .idle }
            } catch {
                errorMessage = error.localizedDescription
                state = .idle
            }
            isProcessing = false
        }
    }

    private func observeSpeechCompletion() {
        speechCompletion?.cancel()
        speechCompletion = speechManager.$isSpeaking
            .filter { !$0 }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isConnected, self.state == .speaking else { return }
                self.state = .idle
                if self.continuousVoice { self.startListening() }
            }
    }

    func resetConversation() async {
        transcript.removeAll()
        bridge.resetConversation()
        errorMessage = nil
    }
}
