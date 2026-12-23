import CryptoKit
import Foundation
import Testing

@testable import KoreaAITelVerify

private struct Key: SigningKey {
  let key = P256.Signing.PrivateKey()
  var publicKey: Data { key.publicKey.derRepresentation }
  func sign(_ challenge: String) throws -> Data {
    try key.signature(for: Data(challenge.utf8)).derRepresentation
  }
}

private actor Attest: AppAttesting {
  nonisolated let isSupported = true
  private(set) var generated = 0
  private(set) var asserted: [Data] = []
  func generateKey() async throws -> String {
    generated += 1
    return "app-key-\(generated)"
  }
  func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data { Data("att".utf8) }
  func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
    asserted.append(clientDataHash)
    return Data("assert".utf8)
  }
}

@MainActor struct CallerCallTests {
  fileprivate let key = Key()
  fileprivate let attest = Attest()
  let binding = "DB_" + String(repeating: "d", count: 32)
  let defaults = UserDefaults(suiteName: "caller-call-" + UUID().uuidString)!
  let id = UUID()

  @MainActor final class Log {
    var requests = [URLRequest]()
    var replies = [(Int, [String: Any])]()
  }
  let log = Log()

  func client() throws -> KoreaAITelVerify {
    var http = try HTTP(backend: URL(string: "https://customer.invalid")!) { "login" }
    http.send = { [log] request in
      log.requests.append(request)
      let (code, body) = try #require(log.replies.first)
      log.replies.removeFirst()
      if code == 0 { throw URLError(.timedOut) }
      return (
        try JSONSerialization.data(withJSONObject: body),
        HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
      )
    }
    return KoreaAITelVerify(http: http) { [key] _ in key }
  }
  var challenge: [String: Any] {
    [
      "registered": false, "nonce": String(repeating: "a", count: 64),
      "challenge": "kat-caller-key-v1." + String(repeating: "b", count: 64),
    ]
  }
  func access(_ change: (inout [String: Any]) -> Void = { _ in }) -> [String: Any] {
    var sip: [String: Any] = [
      "wsUrl": "wss://sip.claw-ops.com:5063", "realm": "a.sip.claw-ops.com",
      "username": "cncall_" + String(repeating: "c", count: 32), "password": "secret-password",
      "from": "07000000001",
    ]
    change(&sip)
    return [
      "callUuid": id.uuidString.lowercased(), "caller": "010****0001",
      "expiresAt": Date().addingTimeInterval(30).ISO8601Format(.init(includingFractionalSeconds: true)),
      "sip": sip,
      "iceServers": [
        ["urls": "stun:s"], ["urls": ["turn:a", "turn:b"], "username": "u", "credential": "p"],
      ],
    ]
  }
  func call(_ c: KoreaAITelVerify) async throws -> CallerCallAccess {
    try await c.authorizeCall(
      to: "01099990000", deviceBindingID: binding, attest: attest, defaults: defaults, callID: id)
  }

  @Test func attestsOnceThenSignsEveryCall() async throws {
    let c = try client()
    log.replies = [(200, challenge), (200, ["registered": true]), (200, access()), (200, access())]
    let first = try await call(c)
    _ = try await call(c)
    #expect(log.requests.map { $0.url!.lastPathComponent } == ["key-challenge", "key", "calls", "calls"])
    #expect(await attest.generated == 1)
    #expect(log.requests.allSatisfy { $0.url?.host == "api.koreaaitel.com" })
    #expect(log.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
    #expect(first.callID == id && first.maskedCaller == "010****0001")
    #expect(first.iceServers.map(\.urls) == [["stun:s"], ["turn:a", "turn:b"]])
    #expect(!"\(first)".contains("secret-password"))
    let body = try #require(
      JSONSerialization.jsonObject(with: log.requests[2].httpBody!) as? [String: Any])
    let text = [
      "kat-caller-call-v1", binding, id.uuidString.lowercased(), "01099990000",
      String(body["issuedAt"] as! Int64),
    ].joined(separator: ".")
    let signature = body["signature"] as! String
    let ecdsa = try P256.Signing.ECDSASignature(derRepresentation: Data(base64Encoded: signature)!)
    #expect(key.key.publicKey.isValidSignature(ecdsa, for: Data(text.utf8)))
    let expected = Data(SHA256.hash(data: Data((text + "." + signature).utf8)))
    #expect(await attest.asserted.first == expected)
  }

  @Test func aLostKeyReplyKeepsTheKeyAndARefusalDropsIt() async throws {
    let c = try client()
    log.replies = [(200, challenge), (0, [:]), (200, access())]
    await #expect(throws: VerifyError.network) { try await call(c) }
    _ = try await call(c)
    #expect(await attest.generated == 1)
    let other = CallerCallTests()
    let d = try other.client()
    other.log.replies = [(200, challenge), (409, ["code": "caller_unavailable"]), (200, ["registered": true])]
    await #expect(throws: CallerNumberError.registrationInvalid) { try await other.call(d) }
    await #expect(throws: CallerNumberError.registrationInvalid) { try await other.call(d) }
  }

  @Test func refusesAccessItCannotTrust() async throws {
    let changes: [(inout [String: Any]) -> Void] = [
      { $0["wsUrl"] = "ws://sip.claw-ops.com" }, { $0["wsUrl"] = "wss://evil.example" },
      { $0["wsUrl"] = "wss://evilclaw-ops.com" }, { $0["username"] = "ephem_1" }, { $0["from"] = "01000000001" },
    ]
    for change in changes {
      let t = CallerCallTests()
      let c = try t.client()
      t.defaults.set("saved", forKey: "KoreaAITelVerify.callerKey." + t.binding)
      t.log.replies = [(200, t.access(change))]
      await #expect(throws: VerifyError.invalid) { try await t.call(c) }
    }
    let c = try client()
    await #expect(throws: CallerNumberError.destinationNotAllowed) {
      try await c.authorizeCall(
        to: "+15550000", deviceBindingID: binding, attest: attest, defaults: defaults)
    }
    #expect(log.requests.isEmpty)
  }
}
