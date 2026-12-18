import Foundation

/// 같은 WebRTC 보고서에서 채취한 누적값. 미지원 값은 0과 구분한다.
/// receivedSamples는 수신 오디오 처리 지표다. 실제 출력 장치 구동의 증거로 쓰지 않는다.
public struct VoiceAudioStats: Sendable, Equatable {
    public let connected: Bool
    public let sent: Int?
    public let received: Int?
    public let captureMs: Int?
    public let receivedSamples: Int?
    public let playoutSamples: Int?

    public init(connected: Bool, sent: Int?, received: Int?, captureMs: Int?, receivedSamples: Int?, playoutSamples: Int?) {
        self.connected = connected
        self.sent = sent
        self.received = received
        self.captureMs = captureMs
        self.receivedSamples = receivedSamples
        self.playoutSamples = playoutSamples
    }
}

/// 통계 응답이 멈춰도 감시 주기, 통화 종료와 오디오 비활성 판정은 기다리지 않는다.
/// 정상 수집은 한 번에 한 요청이다. 콜백이 유실되면 2초, 4초 후 재시도하되
/// 네이티브 요청이 무한히 쌓이지 않도록 미응답은 통화당 최대 세 건으로 제한한다.
@MainActor
final class VoiceAudioSampler {
    private let now: () -> TimeInterval
    private var outstanding: Set<UInt64> = []
    private var generation: UInt64 = 0
    private var reading = false
    private var retryAt: TimeInterval = 0

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    func read(_ media: VoiceMediaSession, timeoutNs: UInt64 = 800_000_000) async -> VoiceAudioStats? {
        guard !reading, !Task.isCancelled, outstanding.count < 3,
              outstanding.isEmpty || now() >= retryAt else { return nil }
        reading = true
        generation &+= 1
        let id = generation
        outstanding.insert(id)
        let (stream, sink) = AsyncStream<VoiceAudioStats>.makeStream()
        let deadline = Task {
            try? await Task.sleep(nanoseconds: timeoutNs)
            sink.finish()
        }
        defer {
            deadline.cancel()
            reading = false
            if outstanding.contains(id) {
                retryAt = now() + (outstanding.count == 1 ? 2 : 4)
            }
        }
        Task.detached { [weak self] in
            media.requestAudioStats { [weak self] stats in
                Task { @MainActor in
                    // 이미 만료된 요청도 자신의 자리만 반납한다. 중복 응답은 버린다.
                    guard let self, self.outstanding.remove(id) != nil,
                          self.generation == id, self.reading else { return }
                    if let stats { sink.yield(stats) }
                    sink.finish()
                }
            }
        }
        for await stats in stream { return stats }
        return nil
    }
}
