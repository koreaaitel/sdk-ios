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
}
