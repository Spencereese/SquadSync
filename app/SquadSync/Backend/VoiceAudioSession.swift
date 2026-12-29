import Foundation

/// Speaker / earpiece routing for the group's voice room. Foundation-safe so
/// the Linux harness, mock tests, and builds without AVFoundation all compile.
protocol VoiceAudioRouting: AnyObject {
    /// Join: take the play-and-record session and route to speaker or earpiece.
    func activate(speakerOn: Bool) throws
    /// Flip speaker while already in the room.
    func setSpeaker(_ on: Bool) throws
    /// Leave: give the session back so other audio can resume.
    func deactivate()
}

/// Tests, Linux, and the mock path when no real session should be touched.
final class NoopVoiceAudioRouting: VoiceAudioRouting {
    func activate(speakerOn: Bool) throws {}
    func setSpeaker(_ on: Bool) throws {}
    func deactivate() {}
}

#if canImport(AVFoundation) && os(iOS)
import AVFoundation

/// Configures `AVAudioSession` for an always-open voice room: play and record,
/// voice-chat mode, Bluetooth, and a speaker override. Route and interruption
/// notices re-apply the last speaker choice so a headset unplug doesn't leave
/// the room on the wrong output.
final class AVVoiceAudioSession: VoiceAudioRouting {
    private let session: AVAudioSession
    private var observers: [NSObjectProtocol] = []
    private var active = false
    private var speakerOn = true

    init(session: AVAudioSession = .sharedInstance()) {
        self.session = session
    }

    deinit {
        stopObserving()
    }

    func activate(speakerOn: Bool) throws {
        self.speakerOn = speakerOn
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]
        )
        try session.setActive(true)
        try applySpeaker()
        active = true
        startObserving()
    }

    func setSpeaker(_ on: Bool) throws {
        speakerOn = on
        guard active else { return }
        try applySpeaker()
    }

    func deactivate() {
        stopObserving()
        active = false
        try? session.overrideOutputAudioPort(.none)
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func applySpeaker() throws {
        try session.overrideOutputAudioPort(speakerOn ? .speaker : .none)
    }

    private func startObserving() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            self?.handleRouteChange()
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            self?.handleInterruption(note)
        })
    }

    private func stopObserving() {
        let center = NotificationCenter.default
        for observer in observers { center.removeObserver(observer) }
        observers.removeAll()
    }

    private func handleRouteChange() {
        guard active else { return }
        try? applySpeaker()
    }

    private func handleInterruption(_ note: Notification) {
        guard active else { return }
        let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        guard let raw, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            break
        case .ended:
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            guard options.contains(.shouldResume) else { return }
            try? session.setActive(true)
            try? applySpeaker()
        @unknown default:
            break
        }
    }
}
#endif
