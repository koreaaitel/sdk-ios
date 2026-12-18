#if os(iOS)
import AVFoundation
@preconcurrency import WebRTC

/// One incoming call only. Never pass an NSError, a device name, or a route description to telemetry.
/// These delegate calls can occur on WebRTC's worker thread, including while its session lock is held.
public final class VoiceAudioSessionObserver: NSObject, RTCAudioSessionDelegate {
    public enum Event: Sendable {
        case interruption(Bool)
        case routeChanged(Int)
        case mediaReset
        case mediaLost
        case canPlay(Bool)
        case unitStarted
        case unitStopped
        case failed(Int)
        case activationFailed(Int)
    }

    /// WebRTC's last known activation state, independently of its manual audio gate.
    public var sessionActive: Bool { RTCAudioSession.sharedInstance().isActive }

    private let notify: @Sendable (Event) -> Void

    public init(notify: @escaping @Sendable (Event) -> Void) {
        self.notify = notify
        super.init()
        RTCAudioSession.sharedInstance().add(self)
    }

    deinit { RTCAudioSession.sharedInstance().remove(self) }

    public func audioSessionDidBeginInterruption(_ session: RTCAudioSession) { notify(.interruption(true)) }
    public func audioSessionDidEndInterruption(_ session: RTCAudioSession, shouldResumeSession: Bool) { notify(.interruption(false)) }
    public func audioSessionDidChangeRoute(_ session: RTCAudioSession, reason: AVAudioSession.RouteChangeReason,
                                           previousRoute: AVAudioSessionRouteDescription) { notify(.routeChanged(Int(reason.rawValue))) }
    public func audioSessionMediaServerTerminated(_ session: RTCAudioSession) { notify(.mediaLost) }
    public func audioSessionMediaServerReset(_ session: RTCAudioSession) { notify(.mediaReset) }
    public func audioSession(_ session: RTCAudioSession, didChangeCanPlayOrRecord value: Bool) { notify(.canPlay(value)) }
    public func audioSessionDidStartPlayOrRecord(_ session: RTCAudioSession) { notify(.unitStarted) }
    public func audioSessionDidStopPlayOrRecord(_ session: RTCAudioSession) { notify(.unitStopped) }
    public func audioSession(_ session: RTCAudioSession, audioUnitStartFailedWithError error: Error) {
        notify(.failed((error as NSError).code))
    }
    public func audioSession(_ session: RTCAudioSession, failedToSetActive active: Bool, error: Error) {
        if active { notify(.activationFailed((error as NSError).code)) }
    }
}
#endif
