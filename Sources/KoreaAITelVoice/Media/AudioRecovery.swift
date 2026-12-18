import Foundation

/// 통화별로 생성한다. 카운터 자체가 아니라 직전 표본과 비교한 증가량을 본다.
/// 복구 요청의 성공과 실제 미디어의 재개는 서로 다른 사건이다.
public struct AudioRecovery: Sendable {
    public enum Trigger: String, Sendable {
        case disabled
        case capture = "capture_stall"
        case transmit = "tx_stall"
        case playout = "playout_stall"
    }
    public enum Progress: String, Sendable {
        case transmit = "tx_only"
        case packets = "tx_rx"
        case playout = "tx_rx_playout"
    }
    public enum Action: Equatable, Sendable {
        case attempt(Trigger)
        case verified(Progress)
        case exhausted(Trigger)
    }

    public private(set) var attempts = 0
    private var previous: VoiceAudioStats?
    private var lastTick: TimeInterval?
    private var stalledSince: TimeInterval?
    private var trigger: Trigger?
    private struct Pending {
        let needsCapture: Bool
        let needsPlayout: Bool
        let needsDeviceSamples: Bool
    }
    private var pending: Pending?
    private var lastAttempt: TimeInterval?
    private var exhausted = false
    private var healthySince: TimeInterval?

    public init() {}

    /// 요청 자체가 거절되면 이후 자연 회복을 재시작 성공으로 집계하지 않는다.
    /// 요청 간격과 횟수 제한은 실패해도 유지한다.
    public mutating func requestFailed() {
        pending = nil
    }

    /// now는 systemUptime 초. 다른 앱의 인터럽트·권한 거부·사용자 음소거 중에는
    /// 오디오 장치를 재시작하지 않고, 조건이 해제되면 새 표본부터 판정한다.
    public mutating func observe(
        _ stats: VoiceAudioStats?,
        enabled: Bool,
        mayRestart: Bool,
        now: TimeInterval
    ) -> Action? {
        let prior = previous
        let elapsed = lastTick.map { now - $0 }
        defer {
            lastTick = now
            previous = mayRestart && stats?.connected == true ? stats : nil
        }
        guard mayRestart else {
            healthySince = nil
            resetStall()
            pending = nil
            return nil
        }
        // 앱이 일시중단된 동안의 긴 공백과 ICE 재연결은 연속 정체로 계산하지 않는다.
        guard let elapsed, elapsed <= 2.5, stats?.connected != false else {
            healthySince = nil
            resetStall()
            return nil
        }
        // 장치 표본을 한 번이라도 관측한 복구에서는 디코드 증가만으로
        // 장치 회복을 판정하지 않는다. 카운터 소실·초기화 시 새 기준을 기다린다.
        let deviceSamples = prior?.playoutSamples != nil || stats?.playoutSamples != nil
            || pending?.needsDeviceSamples == true
        let rx = Self.growth(prior?.received, stats?.received)
        let output = Self.growth(prior?.playoutSamples, stats?.playoutSamples)
        let played = deviceSamples ? output : Self.growth(prior?.receivedSamples, stats?.receivedSamples)
        let playoutStalled = rx == true && played == false

        var problem: Trigger?
        if !enabled {
            problem = .disabled
        } else if let prior, let stats {
            let tx = Self.growth(prior.sent, stats.sent)
            let input = Self.growth(prior.captureMs, stats.captureMs)
            if tx != true && input == false {
                problem = .capture
            } else if tx == false {
                problem = .transmit
            } else if playoutStalled {
                problem = .playout
            } else if tx == true && input != false {
                resetStall()
                let progress: Progress = rx != true ? .transmit : (output == true ? .playout : .packets)
                // 수신 중단만으로 장치를 재시작하지 않는다. 출력 정체를 복구했다면
                // 수신과 출력(미지원 시 디코드)이 실제로 늘어야 성공으로 본다.
                if let pending {
                    if pending.needsCapture && input != true { return nil }
                    if pending.needsPlayout && !(rx == true && played == true) { return nil }
                    self.pending = nil
                    healthySince = now
                    return .verified(progress)
                }
                if healthySince == nil { healthySince = now }
                if let healthySince, now - healthySince >= 30 {
                    attempts = 0
                    exhausted = false
                }
                return nil
            }
        }

        guard let problem else {
            healthySince = nil
            resetStall()
            return nil
        }
        healthySince = nil
        if trigger != problem {
            trigger = problem
            stalledSince = problem == .disabled ? now : now - elapsed
        }
        guard let stalledSince, now - stalledSince >= 2 else { return nil }
        if let lastAttempt, now - lastAttempt < 3 { return nil }
        guard attempts < 3 else {
            guard !exhausted else { return nil }
            exhausted = true
            return .exhausted(problem)
        }
        attempts += 1
        lastAttempt = now
        pending = Pending(
            needsCapture: stats?.captureMs != nil || prior?.captureMs != nil || pending?.needsCapture == true,
            needsPlayout: playoutStalled || pending?.needsPlayout == true,
            needsDeviceSamples: deviceSamples
        )
        return .attempt(problem)
    }

    private mutating func resetStall() {
        trigger = nil
        stalledSince = nil
    }

    /// 지원하지 않는 값과 카운터 리셋을 정체로 보지 않는다.
    private static func growth(_ before: Int?, _ after: Int?) -> Bool? {
        guard let before, let after, after >= before else { return nil }
        return after > before
    }
}
