#if DEBUG && os(iOS)
  import CryptoKit
  import Foundation

  /// Debug builds only. Answers locally, sends nothing and registers nothing.
  @available(iOS 16.0, *)
  extension KoreaAITelVerify {
    public static let demoCode = "123456"

    public static func callerNumberDemo() -> KoreaAITelVerify {
      struct DemoKey: SigningKey {
        let key = P256.Signing.PrivateKey()
        var publicKey: Data { key.publicKey.derRepresentation }
        func sign(_ challenge: String) throws -> Data {
          try key.signature(for: Data(challenge.utf8)).derRepresentation
        }
      }
      let session = "VS_" + String(repeating: "0", count: 32)
      let signer = DemoKey()
      var http = try! HTTP(backend: URL(string: "https://demo.invalid")!) { "demo" }
      http.send = { request in
        try await Task.sleep(for: .milliseconds(600))
        let body = request.httpBody.flatMap {
          try? JSONDecoder().decode([String: String].self, from: $0)
        }
        let path = request.url!.path
        let expires = Date().timeIntervalSince1970 + 600
        var status = 200
        var reply: [String: Any] = ["verificationSessionId": session]
        if path.hasSuffix("/start") {
          reply.merge([
            "policyId": "caller_number", "policyVersion": 1, "platform": "ios",
            "challenge": "kat-verify-v1." + String(repeating: "0", count: 43),
            "consentVersion": CallerConsent.version, "expires": expires,
            "challenges": [
              ["type": "identity", "method": "carrier_sms"],
              ["type": "device_binding", "method": "device_signature"],
            ].map { step in
              step.merging(["id": step["type"]!, "provider": "koreaaitel"]) { a, _ in a }
                .reduce(into: ["required": true] as [String: Any]) { $0[$1.key] = $1.value }
            },
          ]) { a, _ in a }
        } else if path.contains("/identity/") {
          reply.merge(["status": "code_sent", "resendAfterSeconds": 30, "expires": expires]) { a, _ in a }
        } else if path.hasSuffix("/complete"), body?["code"] != demoCode {
          status = 422
          reply = ["code": CallerNumberError.codeInvalid.rawValue]
        } else if path.hasSuffix("verification-sessions") {
          status = 201
          reply["sessionToken"] = "vst_" + String(repeating: "0", count: 43)
        } else {
          let verified = path.hasSuffix("/complete")
          reply.merge([
            "policyId": "caller_number", "policyVersion": 1, "platform": "ios",
            "channel": "carrier_sms", "status": verified ? "verified" : "canceled",
            "phoneNumberVerified": verified, "deviceBound": verified,
          ]) { a, _ in a }
          if verified {
            reply["callerProfileId"] = "CP_" + String(repeating: "0", count: 32)
            reply["deviceBindingId"] = "DB_" + String(repeating: "0", count: 32)
          }
        }
        return (
          try JSONSerialization.data(withJSONObject: reply),
          HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        )
      }
      return KoreaAITelVerify(http: http) { _ in signer }
    }
  }
#endif
