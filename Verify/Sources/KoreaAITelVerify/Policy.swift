import Foundation

/// Metadata only. The server evaluates proofs. Unknown mandatory steps block this SDK version.
public struct VerificationChallenge: Codable, Equatable, Sendable {
  public let id: String
  public let type: String
  public let method: String
  public let provider: String
  public let required: Bool
}

@available(iOS 16.0, *)
extension VerificationRequest {
  public var hasSupportedPolicy: Bool {
    guard policyId == "mobile_basic", policyVersion == 1, platform == "ios",
      challenges.count == 2, Set(challenges.map(\.id)).count == 2,
      challenges.allSatisfy({ $0.required && $0.provider == "koreaaitel" && !$0.id.isEmpty })
    else { return false }
    return challenges.contains { $0.type == "phone_number" && $0.method == "sms_inbound" }
      && challenges.contains { $0.type == "device_binding" && $0.method == "device_signature" }
  }
}

@available(iOS 16.0, *)
public struct VerificationRequest: Codable, Equatable, Sendable {
  public let verificationSessionId: String
  public let policyId: String
  public let policyVersion: Int
  public let platform: String
  public let challenges: [VerificationChallenge]
  public let challenge: String
  public let sendTo: String
  let body: String
  public let expires: Double

  public func valid(at now: Double = Date().timeIntervalSince1970) -> Bool {
    hasSupportedPolicy && !verificationSessionId.isEmpty && expires > now && expires <= now + 330
      && challenge.wholeMatch(of: /kat-verify-v1\.[A-Za-z0-9_-]{43}/) != nil
      && sendTo.wholeMatch(of: /070[0-9]{8}|1[568][0-9]{6}/) != nil
      && body.wholeMatch(of: /[0-9]{6}/) != nil
  }
}
