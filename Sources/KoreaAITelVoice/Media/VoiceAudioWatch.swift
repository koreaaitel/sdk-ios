import Foundation

/// Local counters only. The SDK never sends these events to a server.
public struct VoiceAudioEvent: Sendable {
    public enum Kind: String, Sendable {
        case watchStarted = "watch_started"
        case sample
        case statsTimeout = "stats_timeout"
        case attempt = "recovery_attempt"
        case failed = "recovery_failed"
        case verified = "recovery_verified"
        case exhausted = "recovery_exhausted"
    }
    public let kind: Kind
    public let stats: VoiceAudioStats?
    public let enabled: Bool
    public let attempt: Int
    public let reason: String?
}

/// Exactly one monitor per connected call. It must not keep a released client or call alive.
@MainActor
final class VoiceAudioWatch {
    // A client that opts out of monitoring still uses the shared device.
    private static let webRTCCalls = NSHashTable<Call>.weakObjects()

    static func connected(_ call: Call) { webRTCCalls.add(call) }
    static func disconnected(_ call: Call) { webRTCCalls.remove(call) }
    static func exclusivelyOwnsAudio(_ call: Call) -> Bool {
        webRTCCalls.count == 1 && webRTCCalls.contains(call)
    }

    private weak var call: Call?
    private weak var client: VoiceClient?
    private let engine: VoiceMediaEngine
    private var detector = AudioRecovery()
    private var task: Task<Void, Never>?
    private var stopped = false

    init(call: Call, client: VoiceClient, engine: VoiceMediaEngine) {
        self.call = call
        self.client = client
        self.engine = engine
    }

    deinit { task?.cancel() }

    func start() {
        guard task == nil, !stopped else { return }
        task = Task { [weak self] in
            self?.report(.watchStarted)
            while !Task.isCancelled {
                let before = ProcessInfo.processInfo.systemUptime
                guard await self?.tick() == true else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - before
                try? await Task.sleep(nanoseconds: UInt64(max(0, 1 - elapsed) * 1_000_000_000))
            }
        }
    }

    func stop() {
        stopped = true
        task?.cancel()
        task = nil
    }

    private var live: Bool {
        !stopped && !Task.isCancelled && call?.state == .connected && client?.automaticAudioRecoveryEnabled == true
    }

    private var mayRestart: Bool {
        guard live, call?.isMuted == false else { return false }
        if engine is WebRTCMediaEngine {
            // The device and manual gate are shared across every client in this process.
            guard let call, Self.exclusivelyOwnsAudio(call), VoiceAudioLifecycle.shared.permitsRestart,
                  VoiceAudioLifecycle.hasMicrophonePermission else { return false }
        }
        return true
    }

    @discardableResult
    func tick(at time: TimeInterval? = nil) async -> Bool {
        guard live, let call else { return false }
        let stats = await call.audioStats()
        // The statistics callback or the host's delegate can end the call or mute it.
        guard live else { return false }
        report(stats == nil ? .statsTimeout : .sample, stats)
        guard live else { return false }
        let action = detector.observe(stats, enabled: engine.isAudioEnabled, mayRestart: mayRestart,
                                      now: time ?? ProcessInfo.processInfo.systemUptime)
        switch action {
        case .attempt(let trigger):
            report(.attempt, stats, trigger.rawValue)
            guard mayRestart else {
                detector.requestFailed()
                break
            }
            guard !engine.recoverAudioSession() else { break }
            detector.requestFailed()
            report(.failed, stats, trigger.rawValue)
        case .verified(let progress):
            report(.verified, stats, progress.rawValue)
        case .exhausted(let trigger):
            report(.exhausted, stats, trigger.rawValue)
        case nil:
            break
        }
        return live
    }

    private func report(_ kind: VoiceAudioEvent.Kind, _ stats: VoiceAudioStats? = nil, _ reason: String? = nil) {
        guard live, let client, let call else { return }
        client.delegate?.voiceClient(client, call: call, audioEvent: VoiceAudioEvent(
            kind: kind, stats: stats, enabled: engine.isAudioEnabled, attempt: detector.attempts, reason: reason
        ))
    }
}
