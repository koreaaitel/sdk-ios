import CryptoKit
import Foundation
import Testing

@testable import KoreaAITelVerify

private struct CallKey: SigningKey {
  let key = P256.Signing.PrivateKey()
  var publicKey: Data { key.publicKey.derRepresentation }
  func sign(_ challenge: String) throws -> Data {
    try key.signature(for: Data(challenge.utf8)).derRepresentation
  }
}

private final class FakeAttest: AppAttesting, @unchecked Sendable {
  var isSupported = true
  var hashes: [Data] = []
  func generateKey() async throws -> String { "kid" }
  func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
    hashes.append(clientDataHash)
    return Data("attestation".utf8)
  }
  func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
    #expect(keyID == "kid")
    hashes.append(clientDataHash)
    return Data("assertion".utf8)
  }
}

@MainActor
struct CallerCallTests {
  let registration = "CR_" + String(repeating: "c", count: 32)
  let confirmation = "CC_" + String(repeating: "d", count: 32)
  let media = UUID(uuidString: "0B2749B6-21A7-4752-A30A-486B00790E4F")!

  private func reply(_ object: [String: Any], _ url: URL) throws -> (Data, URLResponse) {
    (
      try JSONSerialization.data(withJSONObject: object),
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
    )
  }

  @Test func enrollThenConfirmWithoutBiometric() async throws {
    UserDefaults.standard.removeObject(forKey: "KoreaAITelVerify.appKey." + registration)
    var http = try HTTP(backend: URL(string: "https://example.invalid")!) {
      Issue.record("Customer backend credentials must never be requested")
      throw VerifyError.invalid
    }
    var bodies: [(String, [String: String])] = []
    let challenge = "kat-app-key-v1." + String(repeating: "e", count: 64)
    let nonce = String(repeating: "f", count: 64)
    let expires = Int64(Date().timeIntervalSince1970 * 1000) + 30000
    http.send = { request in
      let url = try #require(request.url)
      #expect(url.host == "api.koreaaitel.com")
      #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
      let body = try JSONDecoder().decode([String: String].self, from: request.httpBody!)
      bodies.append((url.path, body))
      switch url.path {
      case "/sdk/v2/caller-confirmations/app-key/challenge":
        return try reply(["nonce": nonce, "challenge": challenge, "expiresAt": 1], url)
      case "/sdk/v2/caller-confirmations/app-key":
        return try reply(["state": "pinned", "callAllowed": false], url)
      case "/sdk/v2/caller-confirmations":
        return try reply(
          [
            "confirmationId": confirmation, "destination": "07012345678", "caller": "010****0000",
            "nonce": String(repeating: "x", count: 43), "context": String(repeating: "y", count: 43),
            "expiresAt": expires,
          ], url)
      default:
        return try reply(["state": "accepted", "callAllowed": true], url)
      }
    }
    let key = CallKey()
    let client = KoreaAITelVerify(http: http) { create in
      #expect(!create)
      return key
    }
    let attest = FakeAttest()
    // No pinned app key yet: no request leaves the device.
    await #expect(throws: VerifyError.key) {
      try await client.confirmCall(
        to: "07012345678", registrationID: registration, mediaID: media, attest: attest)
    }
    #expect(bodies.isEmpty)
    try await client.enrollAppKey(registrationID: registration, attest: attest)
    #expect(attest.hashes == [Data(SHA256.hash(data: Data(challenge.utf8)))])
    #expect(bodies.map(\.0) == [
      "/sdk/v2/caller-confirmations/app-key/challenge", "/sdk/v2/caller-confirmations/app-key",
    ])
    #expect(bodies[1].1["keyId"] == "kid" && bodies[1].1["nonce"] == nonce)
    let result = try await client.confirmCall(
      to: "07012345678", registrationID: registration, mediaID: media, attest: attest)
    #expect(result == CallerCallResult(state: "accepted", callAllowed: true))
    let (path, confirm) = try #require(bodies.last)
    #expect(path == "/sdk/v2/caller-confirmations/response")
    #expect(confirm["decision"] == "confirm" && confirm["confirmationId"] == confirmation)
    #expect(confirm["mediaId"] == "0b2749b6-21a7-4752-a30a-486b00790e4f")
    #expect(confirm["assertion"] == Data("assertion".utf8).base64EncodedString())
    let prepared = try #require(bodies.first { $0.0 == "/sdk/v2/caller-confirmations" }?.1)
    let statement = [registration, prepared["requestId"]!, prepared["mediaId"]!, "07012345678"]
      .joined(separator: ".")
    let message = [
      "kat-response-v1", "confirm", statement, confirmation, String(repeating: "x", count: 43),
      String(repeating: "y", count: 43), "010****0000", String(expires),
    ].joined(separator: ".")
    // The assertion signs the exact device response, followed by its signature.
    let signed = try #require(confirm["signature"])
    #expect(attest.hashes.last == Data(SHA256.hash(data: Data((message + "." + signed).utf8))))
    #expect(
      try P256.Signing.PublicKey(derRepresentation: key.publicKey).isValidSignature(
        P256.Signing.ECDSASignature(derRepresentation: Data(base64Encoded: signed)!),
        for: Data(message.utf8)))
  }
}
