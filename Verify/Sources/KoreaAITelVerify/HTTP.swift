import Foundation

public enum VerifyError: LocalizedError, Equatable {
  case unavailable, key, invalid, expired, busy, unauthorized, stopped
  case limited(Int?)
  case network, duplicate, invalidPhone
  public var errorDescription: String? {
    switch self {
    case .unavailable: "문자를 보낼 수 있는 iPhone에서 진행해 주세요."
    case .key: "이 기기의 인증 키를 사용할 수 없습니다. 잠금을 해제하고 다시 시도해 주세요."
    case .invalid: "인증 응답을 확인할 수 없습니다."
    case .expired: "인증 시간이 지났습니다. 다시 시작해 주세요."
    case .busy: "진행 중인 인증을 먼저 마쳐 주세요."
    case .unauthorized: "로그인 상태와 인증 이용 권한을 확인해 주세요."
    case .stopped: "현재 인증 서비스를 이용할 수 없습니다."
    case .limited(let seconds):
      seconds.map { "\($0)초 후 다시 시도해 주세요." } ?? "요청이 많습니다. 잠시 후 다시 시도해 주세요."
    case .network: "연결이 끊겼습니다. 인증 상태를 다시 조회해 주세요."
    case .duplicate: "이미 생성된 요청입니다. 인증 상태를 조회해 주세요."
    case .invalidPhone: "010으로 시작하는 숫자 11자리를 입력해 주세요."
    }
  }
}

private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

@available(iOS 16.0, *)
@MainActor struct HTTP {
  let backend: URL
  let accessToken: () async throws -> String
  var send: (URLRequest) async throws -> (Data, URLResponse)
  init(backend: URL, accessToken: @escaping () async throws -> String) throws {
    guard backend.scheme == "https", let host = backend.host, !host.isEmpty,
      backend.user == nil, backend.password == nil, backend.query == nil, backend.fragment == nil
    else { throw VerifyError.invalid }
    self.backend = backend
    self.accessToken = accessToken
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForRequest = 15
    let session = URLSession(configuration: config)
    send = { try await session.data(for: $0, delegate: RedirectBlocker()) }
  }

  func call<T: Decodable>(
    _ method: String, _ path: String, _ body: [String: String]? = nil, sdkToken: String? = nil
  ) async throws -> T {
    let base: URL
    let token: String
    if let sdkToken {
      guard sdkToken.wholeMatch(of: /vst_[A-Za-z0-9_-]{43}/) != nil else {
        throw VerifyError.invalid
      }
      token = sdkToken
      base = URL(string: "https://api.koreaaitel.com/sdk")!
    } else {
      token = try await accessToken()
      guard !token.isEmpty, !token.hasPrefix("sk_"), !token.hasPrefix("vst_"),
        token.utf8.allSatisfy({ $0 > 32 && $0 < 127 })
      else { throw VerifyError.unauthorized }
      base = backend
    }
    var request = URLRequest(url: base.appending(path: "v2/" + path))
    request.httpMethod = method
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    if sdkToken != nil {
      request.setValue("ios", forHTTPHeaderField: "X-Verify-Platform")
      request.setValue("1.0.0", forHTTPHeaderField: "X-Verify-SDK-Version")
    }
    if let body {
      request.httpBody = try JSONEncoder().encode(body)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    return try await execute(request)
  }

  func callerRequest<T: Decodable>(_ body: [String: String], cancel: Bool = false) async throws -> T {
    let path = "https://api.koreaaitel.com/sdk/v2/caller-confirmations"
    var request = URLRequest(url: URL(string: cancel ? path + "/response" : path)!)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(body)
    return try await execute(request)
  }

  /// Customer SDK only (#3710): /sdk/v2/caller-confirmations/<path>, no bearer.
  func callerPost<T: Decodable>(_ path: String, _ body: [String: String]) async throws -> T {
    guard path.wholeMatch(of: /[a-z\-\/]{1,40}/) != nil else { throw VerifyError.invalid }
    var request = URLRequest(
      url: URL(string: "https://api.koreaaitel.com/sdk/v2/caller-confirmations/" + path)!)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(body)
    return try await execute(request)
  }

  private func execute<T: Decodable>(_ request: URLRequest) async throws -> T {
    let data: Data
    let response: URLResponse
    do { (data, response) = try await send(request) } catch { throw VerifyError.network }
    guard let http = response as? HTTPURLResponse else { throw VerifyError.invalid }
    switch http.statusCode {
    case 200, 201: break
    case 401, 403: throw VerifyError.unauthorized
    case 429:
      throw VerifyError.limited(http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init))
    case 503: throw VerifyError.stopped
    case 500...599: throw VerifyError.network
    default: throw VerifyError.invalid
    }
    do { return try JSONDecoder().decode(T.self, from: data) } catch { throw VerifyError.invalid }
  }
}
