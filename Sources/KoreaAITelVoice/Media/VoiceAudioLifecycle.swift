import Foundation
#if os(iOS)
import AVFAudio
#endif

/// WebRTC has one process-wide audio device. Changes are synchronous with the
/// CallKit callback, independent of UI lifetimes and optional diagnostic observers.
final class VoiceAudioLifecycle: @unchecked Sendable {
    static let shared = VoiceAudioLifecycle()
    private let lock = NSLock()
    private var interrupted = false
    private var deactivated = false
    private var observer: NSObjectProtocol?

    init(observeInterruptions: Bool = true) {
        #if os(iOS)
        if observeInterruptions {
            observer = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
            ) { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                self?.setInterrupted(type == .began)
            }
        }
        #endif
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// A new CallKit action ends the previous call's deactivation veto.
    /// It does not end a system interruption or turn on the audio device.
    func prepare() {
        lock.lock()
        defer { lock.unlock() }
        deactivated = false
    }

    func activate() {
        lock.lock()
        defer { lock.unlock() }
        interrupted = false
        deactivated = false
    }

    func deactivate() {
        lock.lock()
        defer { lock.unlock() }
        deactivated = true
    }

    func setInterrupted(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        interrupted = value
    }

    var permitsRestart: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !interrupted && !deactivated
    }

    static var hasMicrophonePermission: Bool {
        #if os(iOS)
        if #available(iOS 17.0, *) { return AVAudioApplication.shared.recordPermission == .granted }
        return AVAudioSession.sharedInstance().recordPermission == .granted
        #else
        return false
        #endif
    }
}
