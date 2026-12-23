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

@MainActor private final class Server {
  let key = Key()
  let id = "VS_" + String(repeating: "b", count: 32)
  let profile = "CP_" + String(repeating: "c", count: 32)
  let binding = "DB_" + String(repeating: "d", count: 32)
  let challenge = "kat-verify-v1." + String(repeating: "a", count: 43)
  let token = "vst_" + String(repeating: "a", count: 43)
  var requests = [URLRequest]()
  var replies = [(Int, [String: Any])]()

  var ticket: [String: Any] { ["verificationSessionId": id, "sessionToken": token] }
  var start: [String: Any] {
    [
      "verificationSessionId": id, "platform": "ios", "policyId": "caller_number",
      "policyVersion": 1, "consentVersion": CallerConsent.version, "challenge": challenge,
      "expires": Date().timeIntervalSince1970 + 600,
      "challenges": [
        [
          "id": "a", "required": true, "provider": "koreaaitel", "type": "identity",
          "method": "carrier_sms",
        ],
        [
          "id": "b", "required": true, "provider": "koreaaitel", "type": "device_binding",
          "method": "device_signature",
        ],
      ],
    ]
  }
  var sent: [String: Any] {
    [
      "verificationSessionId": id, "status": "code_sent", "resendAfterSeconds": 30,
      "expires": Date().timeIntervalSince1970 + 600,
    ]
  }
  func result(_ status: String) -> [String: Any] {
    let done = status == "verified"
    var value: [String: Any] = [
      "verificationSessionId": id, "platform": "ios", "policyId": "caller_number",
      "policyVersion": 1, "status": status, "channel": "carrier_sms",
      "phoneNumberVerified": done, "deviceBound": done,
    ]
    if done {
      value["deviceBindingId"] = binding
      value["callerProfileId"] = profile
    }
    return value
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
        HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
      )
    }
    return KoreaAITelVerify(http: http) { _ in self.key }
  }
  func begun() async throws -> KoreaAITelVerify {
    let c = try client()
    replies = [(201, ticket), (200, start)]
    try await c.beginCallerNumber("01000000000")
    return c
  }
  func body(_ index: Int) throws -> [String: String] {
    try JSONDecoder().decode([String: String].self, from: requests[index].httpBody!)
  }
}

@MainActor struct CallerNumberTests {
  let applicant = CallerApplicant(
    name: " 홍길동 ", birthDate: "900101", genderDigit: "1", carrier: .ktMVNO)!

  @Test func registersWithoutShowingPersonalDataToTheCustomer() async throws {
    let s = Server()
    let c = try await s.begun()
    s.replies = [(200, s.sent), (200, s.result("verified"))]
    await #expect(throws: CallerNumberError.updateRequired) {
      try await c.sendCallerCode(to: applicant, consentVersion: "2000-01-01")
    }
    _ = try await c.sendCallerCode(to: applicant, consentVersion: CallerConsent.version)
    let value = try await c.completeCallerNumber(code: "123456")
    #expect(value == .init(callerProfileID: s.profile, deviceBindingID: s.binding))
    #expect(c.pendingSessionID == nil)
    #expect(try s.body(0)["policyId"] == "caller_number")
    #expect(
      try s.body(2) == [
        "name": "홍길동", "identityNumber": "9001011", "operator": "KT_MVNO",
        "consentVersion": CallerConsent.version,
      ])
    for request in s.requests where request.url?.host != "api.koreaaitel.com" {
      let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
      #expect(!text.contains("홍길동") && !text.contains("9001011") && !text.contains("123456"))
    }
    #expect(s.requests.dropFirst().allSatisfy { $0.url?.host == "api.koreaaitel.com" })
    let done = try s.body(3)
    let signature = try P256.Signing.ECDSASignature(
      derRepresentation: Data(base64Encoded: done["signature"]!)!)
    #expect(done["code"] == "123456")
    #expect(s.key.key.publicKey.isValidSignature(signature, for: Data(s.challenge.utf8)))
  }

  @Test func wrongCodeKeepsTheSession() async throws {
    let s = Server()
    let c = try await s.begun()
    s.replies = [(422, ["code": "identity_code_invalid"]), (200, s.result("verified"))]
    await #expect(throws: CallerNumberError.codeInvalid) {
      try await c.completeCallerNumber(code: "000000")
    }
    #expect(c.pendingSessionID == s.id)
    _ = try await c.completeCallerNumber(code: "123456")
    let count = s.requests.count
    await #expect(throws: VerifyError.busy) { try await c.completeCallerNumber(code: "123456") }
    #expect(s.requests.count == count)
  }

  @Test func lostAnswersAreRecovered() async throws {
    for (code, body) in [(0, [:]), (401, [:])] as [(Int, [String: Any])] {
      let s = Server()
      let c = try await s.begun()
      s.replies = [(code, body), (200, s.result("verified"))]
      let value = try await c.completeCallerNumber(code: "123456")
      #expect(value.callerProfileID == s.profile)
      #expect(s.requests.last?.httpMethod == "GET")
    }
    let s = Server()
    let c = try await s.begun()
    s.replies = [(0, [:]), (200, s.result("pending"))]
    await #expect(throws: CallerNumberError.unconfirmed) {
      try await c.completeCallerNumber(code: "123456")
    }
    #expect(c.pendingSessionID == s.id)
    s.replies = [(0, [:])]
    await #expect(throws: CallerNumberError.sendUnconfirmed) {
      try await c.sendCallerCode(to: applicant, consentVersion: CallerConsent.version)
    }
    #expect(s.replies.isEmpty)
  }

  @Test func refusalEndsTheSession() async throws {
    for error in [CallerNumberError.refused, .phoneMismatch] {
      let s = Server()
      let c = try await s.begun()
      s.replies = [(403, ["code": error.rawValue])]
      await #expect(throws: error) { try await c.completeCallerNumber(code: "123456") }
      #expect(c.pendingSessionID == nil)
    }
  }

  @Test func rejectsUnexpectedServers() async throws {
    let changes: [(String, Any, any Error)] = [
      ("policyId", "mobile_basic", VerifyError.invalid), ("platform", "android", VerifyError.invalid),
      ("challenge", "other", VerifyError.invalid), ("challenges", [Any](), VerifyError.invalid),
      ("expires", 1.0, VerifyError.invalid),
      ("consentVersion", "2099-01-01", CallerNumberError.updateRequired),
    ]
    for (field, value, expected) in changes {
      let s = Server()
      let c = try s.client()
      var start = s.start
      start[field] = value
      s.replies = [(201, s.ticket), (200, start)]
      do {
        try await c.beginCallerNumber("01000000000")
        Issue.record("accepted \(field)")
      } catch { #expect("\(error)" == "\(expected)") }
      await #expect(throws: VerifyError.busy) { try await c.sendCallerCode(to: applicant, consentVersion: CallerConsent.version) }
    }
    let s = Server()
    let c = try await s.begun()
    var bad = s.result("verified")
    bad["callerProfileId"] = nil
    s.replies = [(200, bad)]
    await #expect(throws: VerifyError.invalid) { try await c.completeCallerNumber(code: "123456") }
  }

  @Test func cancelAllowsAnotherAttempt() async throws {
    let s = Server()
    let c = try await s.begun()
    s.replies = [(200, s.result("canceled")), (201, s.ticket), (200, s.start)]
    try await c.cancelCallerNumber()
    #expect(c.pendingSessionID == nil)
    try await c.beginCallerNumber("01000000000")
  }

  @Test func applicantIsCheckedAndRedacted() {
    #expect(CallerApplicant(name: " ", birthDate: "900101", genderDigit: "1", carrier: .kt) == nil)
    #expect(CallerApplicant(name: "가", birthDate: "9001", genderDigit: "1", carrier: .kt) == nil)
    #expect(CallerApplicant(name: "가", birthDate: "900101", genderDigit: "9", carrier: .kt) == nil)
    var dumped = ""
    dump(applicant, to: &dumped)
    #expect(!("\(applicant)" + dumped).contains("홍길동"))
    #expect(!("\(applicant)" + dumped).contains("900101"))
  }
}
