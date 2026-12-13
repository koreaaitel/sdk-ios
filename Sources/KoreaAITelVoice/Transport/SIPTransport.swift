import Foundation

/// SIP 메시지를 주고받는 연결 하나. WSS 하나로 모든 요청을 보낸다(엣지가 아웃바운드 프록시).
protocol SIPTransport: AnyObject, Sendable {
    /// Via 의 전송 토큰(RFC 7118: WS / WSS).
    var viaTransport: String { get }
    /// Contact URI 의 `transport=` 값(RFC 7118: ws).
    var contactTransport: String { get }
    func connect() async throws
    func send(_ text: String) async throws
    /// 받은 메시지(텍스트). 연결이 끊기면 끝난다.
    func incoming() -> AsyncStream<String>
    func close()
}

public enum VoiceTransportError: Error, Equatable {
    case invalidEndpoint
    case notConnected
    case closed
}

/// RFC 7118 SIP over WebSocket. 하위 프로토콜은 `sip`.
final class WebSocketTransport: NSObject, SIPTransport, URLSessionWebSocketDelegate, @unchecked Sendable {
    let viaTransport = "WSS"
    let contactTransport = "ws"

    private let url: URL
    private let keepAliveInterval: TimeInterval
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var continuation: AsyncStream<String>.Continuation?
    private var stream: AsyncStream<String>?
    private var opened: CheckedContinuation<Void, Error>?
    private var keepAlive: Task<Void, Never>?

    init(url: URL, keepAliveInterval: TimeInterval = 25) {
        self.url = url
        self.keepAliveInterval = keepAliveInterval
        super.init()
    }

    /// 비동기 문맥에서 NSLock 을 직접 잡지 않게 동기 함수로 감싼다.
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    func incoming() -> AsyncStream<String> {
        locked {
            if let stream { return stream }
            let (s, c) = AsyncStream<String>.makeStream()
            stream = s
            continuation = c
            return s
        }
    }

    static func isSecureEndpoint(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "wss" && url.host?.isEmpty == false &&
            url.user == nil && url.password == nil && url.fragment == nil
    }

    func connect() async throws {
        guard Self.isSecureEndpoint(url) else { throw VoiceTransportError.invalidEndpoint }
        _ = incoming()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.webSocketTask(with: url, protocols: ["sip"])
        locked {
            self.session = session
            self.task = task
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            locked { opened = c }
            task.resume()
        }
        receive(task)
        startKeepAlive(task)
    }

    func send(_ text: String) async throws {
        let task = locked { self.task }
        guard let task else { throw VoiceTransportError.notConnected }
        try await task.send(.string(text))
    }

    func close() {
        let (task, session, c, ka, o) = locked {
            let out = (self.task, self.session, continuation, keepAlive, opened)
            self.task = nil; self.session = nil; continuation = nil; stream = nil; keepAlive = nil; opened = nil
            return out
        }
        ka?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
        o?.resume(throwing: VoiceTransportError.closed)
        c?.finish()
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(.string(text)):
                self.yield(text)
                self.receive(task)
            case let .success(.data(data)):
                self.yield(String(decoding: data, as: UTF8.self))
                self.receive(task)
            case .success:
                self.receive(task)
            case .failure:
                self.close()
            }
        }
    }

    private func yield(_ text: String) {
        locked { continuation }?.yield(text)
    }

    /// 백그라운드가 아닌 동안 NAT·프록시가 연결을 끊지 않게 WebSocket ping 을 보낸다.
    private func startKeepAlive(_ task: URLSessionWebSocketTask) {
        let interval = keepAliveInterval
        let ka = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                let transport = self
                task.sendPing { error in if error != nil { transport?.close() } }
            }
        }
        locked { keepAlive = ka }
    }

    // Keep the server's authentication scope on the selected WSS endpoint.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        locked { () -> CheckedContinuation<Void, Error>? in defer { opened = nil }; return opened }?.resume()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        close()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        locked { () -> CheckedContinuation<Void, Error>? in defer { opened = nil }; return opened }?
            .resume(throwing: error ?? VoiceTransportError.closed)
        close()
    }
}
