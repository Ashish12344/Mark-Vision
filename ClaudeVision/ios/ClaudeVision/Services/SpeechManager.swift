import Foundation
import Speech
import AVFoundation

// MARK: - ElevenLabs Voice Directory

struct ElevenLabsVoice: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let description: String
    let gender: String

    var icon: String {
        gender == "female" ? "person.crop.circle.fill" : "person.crop.circle"
    }

    static let allVoices: [ElevenLabsVoice] = [
        ElevenLabsVoice(id: "21m00Tcm4TlvDq8ikWAM", name: "Rachel", description: "Calm & warm", gender: "female"),
        ElevenLabsVoice(id: "29vD33N1CtxCmqQRPOHJ", name: "Drew", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "2EiwWnXFnvU5JabPnv8n", name: "Clyde", description: "Deep & strong", gender: "male"),
        ElevenLabsVoice(id: "5Q0t7uMcjvnagumLfvZi", name: "Paul", description: "Ground news", gender: "male"),
        ElevenLabsVoice(id: "AZnzlk1XvdvUeBnXmlld", name: "Domi", description: "Assertive", gender: "female"),
        ElevenLabsVoice(id: "CYw3kZ02Hs0563khs1Fj", name: "Dave", description: "British conversational", gender: "male"),
        ElevenLabsVoice(id: "D38z5RcWu1voky8WS1ja", name: "Fin", description: "Irish", gender: "male"),
        ElevenLabsVoice(id: "EXAVITQu4vr4xnSDxMaL", name: "Sarah", description: "Soft & young", gender: "female"),
        ElevenLabsVoice(id: "ErXwobaYiN019PkySvjV", name: "Antoni", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "MF3mGyEYCl7XYWbV9V6O", name: "Elli", description: "Young & emotional", gender: "female"),
    ]

    static func voice(for id: String) -> ElevenLabsVoice {
        allVoices.first { $0.id == id } ?? allVoices[0]
    }
}

// MARK: - ElevenLabs REST TTS Client (no package dependency)

class ElevenLabsTTSClient {
    private let apiKey: String
    private let session = URLSession.shared

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    /// Synthesize with optimized latency settings
    func synthesize(text: String, voiceId: String) async throws -> Data {
        // Use streaming endpoint for lower time-to-first-byte
        let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)/stream")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 15

        let body: [String: Any] = [
            "text": text,
            // Flash model — ~75% faster than multilingual_v2, still high quality
            "model_id": "eleven_flash_v2_5",
            "voice_settings": [
                "stability": 0.5,
                "similarity_boost": 0.75,
                "style": 0.0,
                "use_speaker_boost": true
            ],
            // Optimize for low latency
            "optimize_streaming_latency": 3
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let errorBody = String(data: data, encoding: .utf8) ?? "unknown"
            throw NSError(domain: "ElevenLabs", code: statusCode,
                         userInfo: [NSLocalizedDescriptionKey: "ElevenLabs API error \(statusCode): \(errorBody)"])
        }

        return data
    }
}

// MARK: - Audio Player for MP3 data

class AudioDataPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = AudioDataPlayer()
    private var player: AVAudioPlayer?
    private var completion: (() -> Void)?

    func play(data: Data, completion: @escaping () -> Void) {
        self.completion = completion

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try session.setActive(true)

            player = try AVAudioPlayer(data: data)
            player?.delegate = self
            player?.play()
        } catch {
            print("[AudioPlayer] Error: \(error)")
            completion()
        }
    }

    func stop() {
        player?.stop()
        player = nil
        completion?()
        completion = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.completion?()
            self.completion = nil
        }
    }
}

// MARK: - Speech Manager

@MainActor
class SpeechManager: NSObject, ObservableObject {
    // STT state
    @Published var transcribedText: String = ""
    @Published var isListening: Bool = false
    @Published var isSpeaking: Bool = false

    // STT
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioEngine: AVAudioEngine?
    private var tapInstalled = false
    private var usingDATMic = false
    private var listeningID = UUID()
    private var activeUtterance: AVSpeechUtterance?
    private var playbackWatchdog: Task<Void, Never>?
    @Published private(set) var routeStatus = "Audio idle"
    var onAudioError: ((String) -> Void)?

    // TTS — ElevenLabs (direct REST, no package)
    private var elevenLabsClient: ElevenLabsTTSClient?
    private var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel default

    // Fallback TTS — Apple (if no ElevenLabs key)
    private let appleSynthesizer = AVSpeechSynthesizer()

    // Pause detection
    private var silenceTimer: Timer?
    private var pauseThreshold: TimeInterval = 1.5
    var onSpeechPause: ((String) -> Void)?
    var onSpeechFinished: (() -> Void)?

    override init() {
        super.init()
        appleSynthesizer.delegate = self
        appleSynthesizer.usesApplicationAudioSession = true
    }

    // MARK: - Configuration

    func configureElevenLabs(apiKey: String, voiceId: String? = nil) {
        if !apiKey.isEmpty {
            elevenLabsClient = ElevenLabsTTSClient(apiKey: apiKey)
            if let voiceId { elevenLabsVoiceId = voiceId }
            let voice = ElevenLabsVoice.voice(for: elevenLabsVoiceId)
            print("[Speech] ElevenLabs TTS configured (voice: \(voice.name))")
        } else {
            elevenLabsClient = nil
            print("[Speech] No ElevenLabs key — using Apple TTS fallback")
        }
    }

    func setVoice(_ voiceId: String) {
        elevenLabsVoiceId = voiceId
        let voice = ElevenLabsVoice.voice(for: voiceId)
        print("[Speech] Voice changed to: \(voice.name)")
    }

    // MARK: - Authorization

    func requestAuthorization() async -> Bool {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        return status == .authorized
    }

    // MARK: - STT (Apple Speech — on-device)

    func startListening(preferGlasses: Bool = true) async throws {
        if isSpeaking { stopSpeaking() }
        stopListening()
        let id = UUID()
        listeningID = id
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw NSError(domain: "MarkSpeech", code: 1, userInfo: [NSLocalizedDescriptionKey: "Allow Speech Recognition in iPhone Settings."])
        }
        let permitted = await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        guard permitted else {
            throw NSError(domain: "MarkSpeech", code: 2, userInfo: [NSLocalizedDescriptionKey: "Allow Microphone access in iPhone Settings."])
        }
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            throw NSError(domain: "MarkSpeech", code: 3, userInfo: [NSLocalizedDescriptionKey: "Speech recognizer is unavailable."])
        }

        var lastError: Error?
        let attempts = preferGlasses ? [true, false] : [false]
        for glassesMic in attempts {
            try Task.checkCancellation()
            guard listeningID == id else { throw CancellationError() }
            tearDownRecognition()
            do {
                AudioSessionManager.shared.deactivate()
                try AudioSessionManager.shared.configureForVoiceChat(preferGlasses: glassesMic)
                // Bluetooth route and its sample rate can change after activation.
                try await Task.sleep(nanoseconds: 650_000_000)
                guard listeningID == id, !Task.isCancelled else { throw CancellationError() }

                let engine = AVAudioEngine()
                audioEngine = engine
                let node = engine.inputNode
                let format = node.outputFormat(forBus: 0)
                guard format.channelCount > 0, format.sampleRate > 0 else {
                    throw NSError(domain: "MarkSpeech", code: 4, userInfo: [NSLocalizedDescriptionKey: "Audio input route is not ready."])
                }
                let request = SFSpeechAudioBufferRecognitionRequest()
                request.shouldReportPartialResults = true
                request.addsPunctuation = true
                if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
                recognitionRequest = request
                // Let the input node supply its own format, rather than reusing an
                // old Bluetooth/phone sample rate after the route changes.
                node.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                    request.append(buffer)
                }
                tapInstalled = true
                engine.prepare()
                try engine.start()
                transcribedText = ""
                isListening = true
                routeStatus = AudioSessionManager.shared.routeDescription
                if preferGlasses && !glassesMic { routeStatus += " (phone mic fallback)" }
                recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                    Task { @MainActor [weak self] in
                        guard let self, self.listeningID == id, self.isListening else { return }
                        if let result {
                            self.transcribedText = result.bestTranscription.formattedString
                            self.resetSilenceTimer()
                            if result.isFinal { self.handleFinalResult(); return }
                        }
                        if let error {
                            let partial = self.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !partial.isEmpty { self.handleSpeechPause(); return }
                            self.stopListening()
                            self.onAudioError?("Speech recognition: \(error.localizedDescription)")
                        }
                    }
                }
                return
            } catch is CancellationError {
                if listeningID == id { tearDownRecognition() }
                throw CancellationError()
            } catch {
                lastError = error
                tearDownRecognition()
                routeStatus = "Audio setup failed: \(error.localizedDescription)"
            }
        }
        AudioSessionManager.shared.deactivate()
        throw lastError ?? NSError(domain: "MarkSpeech", code: 5)
    }

    // Use synchronized PCM from DAT instead of starting Bluetooth HFP.
    // Frames are only appended during an explicitly active listening turn.
    func startDATListening() throws {
        if isSpeaking { stopSpeaking() }
        stopListening()
        let id = UUID()
        listeningID = id
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = speechRecognizer, recognizer.isAvailable else {
            throw NSError(domain: "MarkSpeech", code: 6, userInfo: [NSLocalizedDescriptionKey: "Speech recognition is unavailable or not authorized."])
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        recognitionRequest = request
        transcribedText = ""
        usingDATMic = true
        isListening = true
        routeStatus = "Input: DAT camera-stream microphone"
        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.listeningID == id, self.isListening else { return }
                if let result {
                    self.transcribedText = result.bestTranscription.formattedString
                    self.resetSilenceTimer()
                    if result.isFinal { self.handleFinalResult(); return }
                }
                if let error {
                    if !self.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.handleSpeechPause(); return
                    }
                    self.stopListening()
                    self.onAudioError?("DAT speech: \(error.localizedDescription)")
                }
            }
        }
    }

    func acceptDATFrame(_ buffer: AVAudioPCMBuffer) {
        guard isListening, usingDATMic, buffer.frameLength > 0 else { return }
        recognitionRequest?.append(buffer)
    }

    private func tearDownRecognition() {
        usingDATMic = false
        silenceTimer?.invalidate()
        silenceTimer = nil
        audioEngine?.stop()
        if tapInstalled { audioEngine?.inputNode.removeTap(onBus: 0) }
        tapInstalled = false
        audioEngine = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isListening = false
    }

    func stopListening() {
        listeningID = UUID()
        tearDownRecognition()
    }

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: pauseThreshold, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.handleSpeechPause() }
        }
    }

    private func handleSpeechPause() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stopListening()
        onSpeechPause?(text)
    }

    private func handleFinalResult() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stopListening()
        onSpeechPause?(text)
    }

    // MARK: - TTS

    func speak(_ text: String) {
        stopListening()
        stopSpeaking()
        AudioSessionManager.shared.deactivate()
        do {
            try AudioSessionManager.shared.configureForPlayback()
            routeStatus = AudioSessionManager.shared.routeDescription
            isSpeaking = true
            speakWithApple(text)
        } catch {
            isSpeaking = false
            onAudioError?("Playback: \(error.localizedDescription)")
        }
    }

    func stopSpeaking() {
        playbackWatchdog?.cancel()
        playbackWatchdog = nil
        activeUtterance = nil
        AudioDataPlayer.shared.stop()
        appleSynthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
    }

    /// Play TTS audio from a remote URL (used in channel mode where server generates TTS)
    func playRemoteAudio(url: URL, completion: @escaping () -> Void) {
        isSpeaking = true
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    print("[Speech] Remote audio fetch failed")
                    await MainActor.run { self.isSpeaking = false }
                    completion()
                    return
                }
                print("[Speech] Playing remote audio: \(data.count) bytes from \(url.lastPathComponent)")
                AudioDataPlayer.shared.play(data: data) { [weak self] in
                    Task { @MainActor in
                        self?.isSpeaking = false
                        print("[Speech] Remote audio playback finished")
                    }
                    completion()
                }
            } catch {
                print("[Speech] Remote audio error: \(error)")
                await MainActor.run { self.isSpeaking = false }
                completion()
            }
        }
    }

    private func speakWithElevenLabs(_ client: ElevenLabsTTSClient, text: String) {
        Task {
            do {
                let voiceName = ElevenLabsVoice.voice(for: elevenLabsVoiceId).name
                print("[Speech] ElevenLabs: synthesizing (voice: \(voiceName))...")
                let audioData = try await client.synthesize(text: text, voiceId: elevenLabsVoiceId)
                print("[Speech] ElevenLabs: received \(audioData.count) bytes, playing...")

                AudioDataPlayer.shared.play(data: audioData) { [weak self] in
                    Task { @MainActor in
                        self?.isSpeaking = false
                        self?.onSpeechFinished?()
                        print("[Speech] ElevenLabs playback finished")
                    }
                }
            } catch {
                print("[Speech] ElevenLabs error: \(error.localizedDescription)")
                print("[Speech] Falling back to Apple TTS...")
                speakWithApple(text)
            }
        }
    }

    private func speakWithApple(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate

        if let premiumVoice = AVSpeechSynthesisVoice.speechVoices().first(where: {
            $0.language == "en-US" && $0.quality == .enhanced
        }) {
            utterance.voice = premiumVoice
        }

        utterance.volume = 1
        activeUtterance = utterance
        appleSynthesizer.speak(utterance)
        playbackWatchdog?.cancel()
        playbackWatchdog = Task { @MainActor [weak self] in
            let seconds = UInt64(max(20, min(120, text.count / 10 + 15)))
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.activeUtterance === utterance else { return }
            self.stopSpeaking()
            self.onAudioError?("Playback timed out. Check the iPhone audio route and media volume.")
        }
    }

    func setPauseThreshold(_ threshold: TimeInterval) {
        pauseThreshold = threshold
    }
}

// MARK: - AVSpeechSynthesizerDelegate (Apple TTS fallback)

extension SpeechManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            self.playbackWatchdog?.cancel()
            self.playbackWatchdog = nil
            self.isSpeaking = false
            self.onSpeechFinished?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            self.playbackWatchdog?.cancel()
            self.playbackWatchdog = nil
            self.isSpeaking = false
            self.onAudioError?("Playback was interrupted.")
        }
    }
}
