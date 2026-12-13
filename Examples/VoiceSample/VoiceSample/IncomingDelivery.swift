import CallKit
import Foundation

/// PushKit token changes may arrive while protected data is unavailable.
struct IncomingDelivery {
    private enum Token {
        case unknown
        case updated(Data?)
    }

    private var token = Token.unknown

    mutating func didUpdateToken(_ value: Data?) {
        token = .updated(value)
    }

    func effectiveToken(saved: Data?) -> Data? {
        switch token {
        case .unknown: return saved
        case .updated(let latest): return latest
        }
    }

    /// CANCEL can arrive before CallKit's asynchronous incoming report has completed.
    /// In that case wait for CallKit to know the UUID and send the original end reason once.
    private enum Report {
        case submitting
        case ended(CXCallEndedReason)
    }
    private var pending: [UUID: Report] = [:]

    mutating func beginReport(_ id: UUID) {
        pending[id] = .submitting
    }

    mutating func deferEndIfPending(_ id: UUID, reason: CXCallEndedReason) -> Bool {
        guard let report = pending[id] else { return false }
        if case .submitting = report { pending[id] = .ended(reason) }
        return true
    }

    mutating func completeReport(_ id: UUID) -> CXCallEndedReason? {
        guard case .ended(let reason) = pending.removeValue(forKey: id) else { return nil }
        return reason
    }
}
