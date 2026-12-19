import CryptoKit
import Foundation
import Testing

@testable import KoreaAITelVerify

private struct ReviewKey: SigningKey {
  let key = P256.Signing.PrivateKey()
  var publicKey: Data { key.publicKey.derRepresentation }
  func sign(_ challenge: String) throws -> Data {
    try key.signature(for: Data(challenge.utf8)).derRepresentation
  }
}

@MainActor private final class ReviewFixture {
  let key = ReviewKey()
  var time: Int64 = 1000
  var destination = "01000000001"
  var allow = false
  var actions: [String] = []
  var statement = ""
  let confirmation = "CC_" + String(repeating: "a", count: 32)
  let nonce = String(repeating: "b", count: 43)
  let context = String(repeating: "c", count: 43)
  let caller = "010****0000"
  func make() throws -> CallReview {
    var http = try HTTP(backend: URL(string: "https://example.invalid")!) {
      throw VerifyError.unauthorized
    }
    http.send = { [self] req in
      let url = try #require(req.url)
      #expect(url.host == "api.koreaaitel.com")
      #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
      let body = try JSONDecoder().decode([String: String].self, from: try #require(req.httpBody))
      let sig = try P256.Signing.ECDSASignature(
        derRepresentation: Data(base64Encoded: try #require(body["signature"]))!)
      let text = ["registrationId", "requestId", "mediaId", "destination"].compactMap { body[$0] }
        .joined(separator: ".")
      let response: [String: Any]
      let message: String
      if let decision = body["decision"] {
        #expect(url.path == "/sdk/v2/caller-confirmations/response")
        #expect(text == statement)
        #expect(body["confirmationId"] == confirmation)
        actions.append(decision)
        message = [
          "kat-response-v1", decision, text, confirmation, nonce, context, caller, "61000",
        ].joined(separator: ".")
        response = [
          "state": decision == "confirm" ? "approval_unproven" : "canceled", "callAllowed": allow,
        ]
      } else {
        #expect(url.path == "/sdk/v2/caller-confirmations")
        statement = text
        message = "kat-prepare-v1." + text
        response = [
          "confirmationId": confirmation, "nonce": nonce, "context": context, "caller": caller,
          "destination": destination, "expiresAt": 61000,
        ]
      }
      #expect(key.key.publicKey.isValidSignature(sig, for: Data(message.utf8)))
      return (
        try JSONSerialization.data(withJSONObject: response),
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
      )
    }
    let client = KoreaAITelVerify(http: http) { [key] create in
      #expect(!create)
      return key
    }
    return CallReview(
      client: client, registrationID: "CR_" + String(repeating: "f", count: 32),
      destination: "01000000001", mediaID: UUID(), now: { self.time })
  }
}

@MainActor struct CallConfirmationTests {
  @Test func displayDoesNotSubmitAndOnlyOneResponseIsAllowed() async throws {
    let f = ReviewFixture()
    let review = try f.make()
    try await review.prepare()
    #expect(f.actions.isEmpty)
    #expect(review.prompt?.caller == "010****0000")
    #expect(try await review.finish(confirm: true) == .approvalUnproven)
    await #expect(throws: VerifyError.invalid) { try await review.finish(confirm: true) }
    #expect(f.actions == ["confirm"])
  }
  @Test func changedDestinationIsRejected() async throws {
    let f = ReviewFixture()
    f.destination = "01000000002"
    let review = try f.make()
    await #expect(throws: VerifyError.invalid) { try await review.prepare() }
    #expect(review.prompt == nil)
  }
  @Test func cancelIsTerminal() async throws {
    let f = ReviewFixture()
    let review = try f.make()
    try await review.prepare()
    #expect(try await review.finish(confirm: false) == .canceled)
    await #expect(throws: VerifyError.invalid) { try await review.finish(confirm: true) }
    #expect(f.actions == ["cancel"])
  }
  @Test func noSignatureAfterExpiry() async throws {
    let f = ReviewFixture()
    let review = try f.make()
    try await review.prepare()
    f.time = 61000
    #expect(try await review.finish(confirm: true) == .expired)
    #expect(f.actions.isEmpty)
  }
  @Test func rejectsUnexpectedCallPermission() async throws {
    let f = ReviewFixture()
    f.allow = true
    let review = try f.make()
    try await review.prepare()
    await #expect(throws: VerifyError.invalid) { try await review.finish(confirm: true) }
  }
}

@Test @MainActor func callerManagementUsesOnlyTheAppBackend() async throws {
  let id = "CR_" + String(repeating: "b", count: 32)
  let binding = "DB_" + String(repeating: "a", count: 32)
  var calls: [String] = []
  var http = try HTTP(backend: URL(string: "https://example.invalid")!) { "signed-in-user" }
  http.send = { request in
    let url = try #require(request.url)
    #expect(url.host == "example.invalid")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer signed-in-user")
    calls.append((request.httpMethod ?? "") + " " + url.path)
    if calls.count == 1 {
      let body = try JSONDecoder().decode(
        [String: String].self, from: try #require(request.httpBody))
      #expect(body == ["deviceBindingId": binding])
    } else {
      #expect(request.httpBody == nil)
    }
    let state = ["active", "active", "suspended", "revoked", "active"][calls.count - 1]
    return (
      try JSONSerialization.data(withJSONObject: [
        "registrationId": calls.count == 5 ? "CR_" + String(repeating: "c", count: 32) : id,
        "status": state,
      ]),
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
    )
  }
  let client = KoreaAITelVerify(http: http) { create in
    #expect(!create)
    return ReviewKey()
  }
  await #expect(throws: VerifyError.invalid) { try await client.getCallerRegistration("../calls") }
  await #expect(throws: VerifyError.invalid) {
    try await client.registerCaller(deviceBindingID: id)
  }
  let registered = try await client.registerCaller(deviceBindingID: binding)
  #expect(registered.registrationId == id)
  #expect(try await client.getCallerRegistration(id).status == .active)
  #expect(try await client.suspendCaller(id).status == .suspended)
  #expect(try await client.revokeCaller(id).status == .revoked)
  await #expect(throws: VerifyError.invalid) { try await client.getCallerRegistration(id) }
  let path = "/v2/caller-registrations/" + id
  #expect(
    calls == [
      "POST /v2/caller-registrations", "GET " + path, "POST " + path + "/suspend", "DELETE " + path,
      "GET " + path,
    ])
}
