import Foundation

#if os(iOS)
  import UIKit
#endif

private struct PendingApproval: Decodable {
  let confirmationId, destination, caller, nonce, context: String
  let expiresAt: Int64
}

private struct CancelResult: Decodable {
  let state: String
  let callAllowed: Bool
}

public enum CallerApprovalError: Error {
  case appUnavailable
}

@available(iOS 16.0, *)
extension KoreaAITelVerify {
  #if os(iOS)
    /// Preview. Completion means only that iOS opened the approval app.
    /// Never infer consent, call progress or billing from this return value.
    /// `mediaID` is the live call's SIP Call-ID (the KoreaAITelVoice call UUID).
    /// The server only accepts a request bound to that exact voice session.
    @available(iOSApplicationExtension, unavailable)
    public func presentCallConfirmation(
      to destination: String, registrationID: String, mediaID: UUID
    ) async throws {
      try await handOff(destination, registrationID: registrationID, mediaID: mediaID) { url in
        guard UIApplication.shared.applicationState == .active else { return false }
        return await UIApplication.shared.open(url, options: [.universalLinksOnly: true])
      }
    }
  #endif

  func handOff(
    _ destination: String, registrationID: String, mediaID: UUID, open: (URL) async -> Bool
  ) async throws {
    guard !busy, pendingSessionID == nil else { throw VerifyError.busy }
    guard registrationID.wholeMatch(of: /CR_[a-f0-9]{32}/) != nil,
      destination.wholeMatch(of: /[0-9]{8,11}/) != nil
    else { throw VerifyError.invalid }
    busy = true
    defer { busy = false }
    try Task.checkCancellation()
    let signer = try key(false)
    let request = UUID().uuidString.lowercased()
    let media = mediaID.uuidString.lowercased()
    let statement = [registrationID, request, media, destination].joined(separator: ".")
    var body = [
      "registrationId": registrationID, "requestId": request, "mediaId": media,
      "destination": destination,
      "signature": try signer.sign("kat-prepare-v1." + statement).base64EncodedString(),
    ]
    let pending: PendingApproval = try await http.callerRequest(body)
    guard pending.destination == destination,
      pending.confirmationId.wholeMatch(of: /CC_[a-f0-9]{32}/) != nil,
      pending.caller.wholeMatch(of: /010\*{4}[0-9]{4}/) != nil,
      pending.nonce.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil,
      pending.context.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil
    else { throw VerifyError.invalid }
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    guard pending.expiresAt > now, pending.expiresAt <= now + 60_000 else {
      throw VerifyError.expired
    }
    // The fragment is a lookup reference only. No phone number, bearer or signature.
    let url = URL(
      string: "https://platform.koreaaitel.com/caller/approve#" + pending.confirmationId)!
    if !Task.isCancelled, await open(url) { return }

    // Never fall back to a browser, dialer or custom scheme. The server also expires pending requests.
    let message = [
      "kat-response-v1", "cancel", statement, pending.confirmationId, pending.nonce,
      pending.context, pending.caller, String(pending.expiresAt),
    ].joined(separator: ".")
    body["decision"] = "cancel"
    body["confirmationId"] = pending.confirmationId
    body["signature"] = try signer.sign(message).base64EncodedString()
    try Task.checkCancellation()
    let result: CancelResult = try await http.callerRequest(body, cancel: true)
    guard !result.callAllowed, ["canceled", "expired"].contains(result.state) else {
      throw VerifyError.invalid
    }
    throw CallerApprovalError.appUnavailable
  }
}
