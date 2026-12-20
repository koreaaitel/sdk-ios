import CryptoKit
import Foundation
import Testing

@testable import KoreaAITelVerify

private struct TestKey: SigningKey {
  let key = P256.Signing.PrivateKey()
  var publicKey: Data { key.publicKey.derRepresentation }
  func sign(_ challenge: String) throws -> Data {
    try key.signature(for: Data(challenge.utf8)).derRepresentation
  }
}

@MainActor private final class Fixture {
  let key = TestKey()
  let suffix = String(repeating: "a", count: 43)
  let id = "VS_" + String(repeating: "b", count: 32)
  let binding = "DB_" + String(repeating: "d", count: 32)
  let cid = "VC_" + String(repeating: "c", count: 32)
  var requests = [URLRequest]()
  var replies = [(Int, [String: Any])]()
  var existing = true
  var ticket: [String: Any] { ["verificationSessionId": id, "sessionToken": "vst_" + suffix] }
  var start: [String: Any] {
    [
      "verificationSessionId": id, "platform": "ios", "policyId": "mobile_basic",
      "policyVersion": 1,
      "expires": Date().timeIntervalSince1970 + 90, "body": "123456", "sendTo": "07000000000",
      "challenge": "kat-verify-v1." + suffix,
      "challenges": [
        [
          "id": "a", "required": true, "provider": "koreaaitel", "type": "device_binding",
          "method": "device_signature",
        ],
        [
          "id": "b", "required": true, "provider": "koreaaitel", "type": "phone_number",
          "method": "sms_inbound",
        ],
      ],
    ]
  }
  func result(_ status: String) -> [String: Any] {
    var value: [String: Any] = [
      "verificationSessionId": id, "platform": "ios", "policyId": "mobile_basic",
      "policyVersion": 1, "status": status, "channel": "sms_inbound",
      "phoneNumberVerified": status == "verified", "deviceBound": status == "verified",
    ]
    if status == "verified" { value["deviceBindingId"] = binding }
    return value
  }
  var proof: [String: Any] {
    [
      "deviceBindingId": binding, "challengeId": cid, "challenge": "kat-binding-v1." + suffix,
      "expiresAt": Date().addingTimeInterval(90).ISO8601Format(
        .init(includingFractionalSeconds: true)),
    ]
  }
  var active: [String: Any] {
    [
      "platform": "ios", "deviceBindingId": binding, "challengeId": cid, "verifiedAt": "now",
      "expiresAt": "later", "bindingVerified": true, "status": "active",
    ]
  }
  func client() throws -> KoreaAITelVerify {
    var http = try HTTP(backend: URL(string: "https://customer.invalid/mobile")!) { "login" }
    http.send = { request in
      self.requests.append(request)
      let (code, body) = try #require(self.replies.first)
      self.replies.removeFirst()
      if code == 0 { throw URLError(.timedOut) }
      return (
        try JSONSerialization.data(withJSONObject: body),
        HTTPURLResponse(
          url: request.url!, statusCode: code, httpVersion: nil, headerFields: ["Retry-After": "30"]
        )!
      )
    }
    return KoreaAITelVerify(http: http) { create in
      guard create || self.existing else { throw VerifyError.key }
      return self.key
    }
  }
  func body(_ index: Int) throws -> [String: String] {
    try JSONDecoder().decode([String: String].self, from: requests[index].httpBody!)
  }
  func checkSignature(_ index: Int, _ prefix: String) throws {
    let value = try body(index)
    #expect(value["challenge"] == prefix + suffix)
    let sig = try P256.Signing.ECDSASignature(
      derRepresentation: Data(base64Encoded: value["signature"]!)!)
    let data = Data((prefix + suffix).utf8)
    #expect(key.key.publicKey.isValidSignature(sig, for: data))
    #expect(!TestKey().key.publicKey.isValidSignature(sig, for: data))
  }
}

@MainActor struct VerifyTests {
  let number = "01000000000"
  @Test func enrollment() async throws {
    let f = Fixture()
    let c = try f.client()
    f.replies = [
      (201, f.ticket), (200, f.start), (200, f.result("pending")), (200, f.result("verified")),
    ]
    _ = try await c.verifyPhoneNumber(number)
    let value = try await c.completeVerification()
    #expect(value.deviceBindingId == f.binding)
    #expect(c.pendingSessionID == nil)
    let create = try f.body(0)
    #expect(create["keyFingerprint"] == f.key.fingerprint)
    #expect(create["externalUserId"] == nil)
    #expect(try f.body(1) == ["publicKey": f.key.publicKey.base64EncodedString()])
    #expect(
      f.requests[0].url?.absoluteString
        == "https://customer.invalid/mobile/v2/verification-sessions")
    #expect(f.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer login")
    for request in f.requests.dropFirst() {
      #expect(request.url?.host == "api.koreaaitel.com")
      #expect(request.url!.path.hasPrefix("/sdk/v2/verification-sessions/" + f.id + "/"))
      #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer vst_" + f.suffix)
      #expect(request.value(forHTTPHeaderField: "X-Verify-Platform") == "ios")
      #expect(request.value(forHTTPHeaderField: "X-Verify-SDK-Version") == "1.0.0")
    }
    try f.checkSignature(2, "kat-verify-v1.")
  }
  @Test func bindingLifecycle() async throws {
    let f = Fixture()
    let c = try f.client()
    var revoked = f.active
    revoked["status"] = "revoked"
    f.replies = [(200, f.active), (201, f.proof), (200, f.active), (200, revoked)]
    let binding = try await c.getBinding(f.binding)
    #expect(binding.status == .active)
    let ok = try await c.verifyBinding(f.binding)
    #expect(ok)
    try f.checkSignature(2, "kat-binding-v1.")
    try await c.unbindDevice(f.binding)
    #expect(f.requests.map(\.httpMethod) == ["GET", "POST", "POST", "DELETE"])
    #expect(f.requests.allSatisfy { $0.url?.host == "customer.invalid" })
  }
  @Test func cancellation() async throws {
    let f = Fixture()
    let c = try f.client()
    f.replies = [(201, f.ticket), (200, f.start), (200, f.result("canceled"))]
    _ = try await c.verifyPhoneNumber(number)
    try await c.cancelVerification(f.id)
    #expect(c.pendingSessionID == nil)
    #expect(f.requests.last?.httpMethod == "DELETE")
    await #expect(throws: VerifyError.busy) { try await c.completeVerification() }
  }
  @Test func recovery() async throws {
    let f = Fixture()
    let c = try f.client()
    f.replies = [(201, f.ticket), (200, f.start), (0, [:]), (200, f.result("verified"))]
    _ = try await c.verifyPhoneNumber(number)
    let result = try await c.completeVerification()
    #expect(result.status == .verified)
    #expect(f.requests.last?.httpMethod == "GET")
  }
  @Test func rejectInvalidStart() async throws {
    for (field, value) in [
      "sendTo": "01000000000", "body": "changed", "policyId": "other", "platform": "android",
      "verificationSessionId": "other", "challenge": "other",
    ] {
      let f = Fixture()
      let c = try f.client()
      var start = f.start
      start[field] = value
      f.replies = [(201, f.ticket), (200, start)]
      await #expect(throws: VerifyError.invalid) { try await c.verifyPhoneNumber(number) }
    }
  }
  @Test func lostKeyAndWrongBinding() async throws {
    let f = Fixture()
    let c = try f.client()
    f.existing = false
    await #expect(throws: VerifyError.key) { try await c.verifyBinding(f.binding) }
    #expect(f.requests.isEmpty)
    f.existing = true
    var proof = f.proof
    proof["deviceBindingId"] = "wrong"
    f.replies = [(201, proof)]
    await #expect(throws: VerifyError.invalid) { try await c.verifyBinding(f.binding) }
    #expect(f.requests.count == 1)
  }
  @Test func failures() async throws {
    let f = Fixture()
    let c = try f.client()
    var bad = f.result("verified")
    bad["deviceBound"] = false
    f.replies = [
      (429, [:]), (503, [:]), (403, [:]), (200, bad), (200, ["verificationSessionId": f.id]),
    ]
    await #expect(throws: VerifyError.limited(30)) { try await c.getVerification(f.id) }
    await #expect(throws: VerifyError.stopped) { try await c.getVerification(f.id) }
    await #expect(throws: VerifyError.unauthorized) { try await c.getVerification(f.id) }
    await #expect(throws: VerifyError.invalid) { try await c.getVerification(f.id) }
    await #expect(throws: VerifyError.duplicate) { try await c.verifyPhoneNumber(number) }
    #expect(f.requests.count == 5)
  }
}

#if os(iOS) && !targetEnvironment(simulator)
  @Test func enclaveRoundTrip() throws {
    let directory = URL.applicationSupportDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = try Installation(directory: directory, create: true)
    let restored = try Installation(directory: directory, create: false)
    #expect(original.fingerprint == restored.fingerprint)
    let challenge = "kat-verify-v1." + String(repeating: "a", count: 43)
    let signature = try P256.Signing.ECDSASignature(derRepresentation: restored.sign(challenge))
    let publicKey = try P256.Signing.PublicKey(derRepresentation: original.publicKey)
    #expect(publicKey.isValidSignature(signature, for: Data(challenge.utf8)))
  }
#endif

@MainActor @Test func rejectUntrustedCredentialsAndPaths() async throws {
  #expect(throws: VerifyError.invalid) {
    try HTTP(backend: URL(string: "http://customer.invalid")!) { "login" }
  }
  let f = Fixture()
  let c = try f.client()
  await #expect(throws: VerifyError.invalid) { try await c.getBinding("../other") }
  await #expect(throws: VerifyError.invalidPhone) { try await c.verifyPhoneNumber("untrusted") }
  #expect(f.requests.isEmpty)
  f.replies = [(201, ["verificationSessionId": f.id, "sessionToken": "invalid"])]
  await #expect(throws: VerifyError.invalid) { try await c.verifyPhoneNumber("01000000000") }
  #expect(f.requests.count == 1)
}

@MainActor
struct CallerApprovalTests {
  let registration = "CR_" + String(repeating: "c", count: 32)
  let destination = "01000000001"
  let confirmation = "CC_" + String(repeating: "b", count: 32)
  let media = UUID(uuidString: "0B2749B6-21A7-4752-A30A-486B00790E4F")!

  @Test func handoffAndMissingApp() async throws {
    for installed in [true, false] {
      var http = try HTTP(backend: URL(string: "https://example.invalid")!) {
        Issue.record("Account credentials must never be requested")
        throw VerifyError.invalid
      }
      var paths: [String] = []
      var opened: [URL] = []
      let key = TestKey()
      http.send = { request in
        let url = try #require(request.url)
        paths.append(url.path)
        #expect(url.host == "api.koreaaitel.com")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try JSONDecoder().decode([String: String].self, from: request.httpBody!)
        #expect(body["destination"] == destination)
        #expect(body["registrationId"] == registration)
        #expect(body["mediaId"] == "0b2749b6-21a7-4752-a30a-486b00790e4f")
        let response: [String: Any]
        if paths.count == 1 {
          #expect(body["decision"] == nil)
          response = fixture()
        } else {
          #expect(body["decision"] == "cancel")
          #expect(body["confirmationId"] == confirmation)
          response = ["state": "canceled", "callAllowed": false]
        }
        return (
          try JSONSerialization.data(withJSONObject: response),
          HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
      }
      let client = KoreaAITelVerify(http: http) { create in
        #expect(!create)
        return key
      }
      do {
        try await client.handOff(destination, registrationID: registration, mediaID: media) { url in
          opened.append(url)
          return installed
        }
        #expect(installed)
      } catch CallerApprovalError.appUnavailable {
        #expect(!installed)
      }
      #expect(
        opened.map(\.absoluteString) == [
          "https://platform.koreaaitel.com/caller/approve#" + confirmation
        ])
      let path = "/sdk/v2/caller-confirmations"
      #expect(paths == (installed ? [path] : [path, path + "/response"]))
    }
  }

  private func fixture() -> [String: Any] {
    [
      "confirmationId": confirmation, "destination": destination, "caller": "010****0000",
      "nonce": String(repeating: "x", count: 43), "context": String(repeating: "y", count: 43),
      "expiresAt": Int64(Date().timeIntervalSince1970 * 1000) + 30000,
    ]
  }

  @Test func rejectInvalidHandoff() async throws {
    for (field, value) in [
      ("confirmationId", "CC_../?"), ("destination", "01000000002"),
      ("caller", "01000000000"), ("expiresAt", "0"), ("nonce", ""),
    ] {
      var http = try HTTP(backend: URL(string: "https://example.invalid")!) { "unused" }
      http.send = { request in
        var response = fixture()
        response[field] = field == "expiresAt" ? 0 : value
        return (
          try JSONSerialization.data(withJSONObject: response),
          HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
      }
      let client = KoreaAITelVerify(http: http) { _ in TestKey() }
      do {
        try await client.handOff(destination, registrationID: registration, mediaID: media) { _ in
          Issue.record("Invalid response opened an app")
          return true
        }
        Issue.record("Invalid response accepted")
      } catch let error as VerifyError {
        #expect(error == (field == "expiresAt" ? .expired : .invalid))
      }
    }
  }
}
