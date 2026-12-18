import CryptoKit
// Simulator-only test host. Synthetic data and no remote requests.
import SwiftUI

struct Key: SigningKey {
  let key = P256.Signing.PrivateKey()
  var publicKey: Data { key.publicKey.derRepresentation }
  func sign(_ challenge: String) throws -> Data {
    try key.signature(for: Data(challenge.utf8)).derRepresentation
  }
}
@main struct Demo: App {
  @State private var result = ""
  let client: KoreaAITelVerify
  let media = UUID()
  init() {
    let key = Key()
    var http = try! HTTP(backend: URL(string: "https://example.invalid")!) {
      throw VerifyError.invalid
    }
    http.send = { req in
      let input = try JSONDecoder().decode([String: String].self, from: req.httpBody!)
      let body: [String: Any]
      if let decision = input["decision"] {
        body = [
          "state": decision == "confirm" ? "approval_unproven" : "canceled", "callAllowed": false,
        ]
      } else {
        body = [
          "confirmationId": "CC_" + String(repeating: "a", count: 32),
          "nonce": String(repeating: "b", count: 43), "context": String(repeating: "c", count: 43),
          "caller": "010****0000", "destination": "01000000001",
          "expiresAt": Int64(Date().timeIntervalSince1970 * 1000) + 59000,
        ]
      }
      return (
        try JSONSerialization.data(withJSONObject: body),
        HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      )
    }
    client = KoreaAITelVerify(http: http) { _ in key }
  }
  var body: some Scene {
    WindowGroup {
      if result.isEmpty {
        CallConfirmationView(
          client: client, registrationID: "CR_" + String(repeating: "d", count: 32),
          destination: "01000000001", mediaID: media
        ) { result = $0.rawValue }
      } else {
        Text(result)
      }
    }
  }
}
