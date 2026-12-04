import Foundation
import AVFoundation

class AudioSessionManager {
    static let shared = AudioSessionManager()

    private init() { setupNotifications() }

    func configureForVoiceChat(preferGlasses: Bool = true) throws {
        let session = AVAudioSession.sharedInstance()
        // Use native recording format and avoid forcing incompatible simultaneous
        // HFP and A2DP modes. The phone-mic mode can preserve A2DP output.
        let options: AVAudioSession.CategoryOptions = preferGlasses
            ? [.allowBluetooth, .defaultToSpeaker]
            : [.allowBluetoothA2DP, .defaultToSpeaker]
        try session.setCategory(.playAndRecord, mode: .default, options: options)
        try session.setActive(true)
        if preferGlasses, let hfp = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
            try session.setPreferredInput(hfp)
        } else if let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            try session.setPreferredInput(mic)
        }
    }

    func configureForPlayback() throws {
        let session = AVAudioSession.sharedInstance()
        // Playback category allows the system-selected Bluetooth media route.
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setActive(true)
    }

    var routeDescription: String {
        let route = AVAudioSession.sharedInstance().currentRoute
        let input = route.inputs.map { $0.portName }.joined(separator: ", ")
        let output = route.outputs.map { $0.portName }.joined(separator: ", ")
        return "Input: \(input.isEmpty ? "None" : input) · Output: \(output.isEmpty ? "None" : output)"
    }

    func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func setupNotifications() {
        NotificationCenter.default.addObserver(self, selector: #selector(handleInterruption), name: AVAudioSession.interruptionNotification, object: nil)
    }

    @objc private func handleInterruption(notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if kind == .began {
            NotificationCenter.default.post(name: .audioInterruptionBegan, object: nil)
        } else {
            // The user/session controller chooses when to resume; never change the
            // audio route underneath a running camera or speech engine.
            NotificationCenter.default.post(name: .audioInterruptionEnded, object: nil)
        }
    }
}

extension Notification.Name {
    static let audioInterruptionBegan = Notification.Name("audioInterruptionBegan")
    static let audioInterruptionEnded = Notification.Name("audioInterruptionEnded")
}
