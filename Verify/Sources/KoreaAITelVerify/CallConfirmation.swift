import Foundation
import SwiftUI

#if os(iOS)
  import UIKit
#endif

/// Review preview only. This version cannot start or authorize a phone call.
@available(iOS 16.0, *)
public enum CallReviewResult: String, Decodable, Sendable {
  case canceled, expired, blocked
  case approvalUnproven = "approval_unproven"
}

@available(iOS 16.0, *)
@MainActor final class CallReview: ObservableObject {
  struct Prompt: Decodable {
    let confirmationId, nonce, context, caller, destination: String
    let expiresAt: Int64
  }
  struct Response: Decodable {
    let state: CallReviewResult
    let callAllowed: Bool
  }

  private let client: KoreaAITelVerify
  private let fields: [String: String]
  private let statement: String
  private let now: () -> Int64
  @Published private(set) var prompt: Prompt?
  @Published private(set) var finished = false
  private var started = false
  private var canceled = false

  init(
    client: KoreaAITelVerify, registrationID: String, destination: String, mediaID: UUID,
    now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
  ) {
    self.client = client
    self.now = now
    let request = UUID().uuidString.lowercased()
    let media = mediaID.uuidString.lowercased()
    fields = [
      "registrationId": registrationID, "requestId": request, "mediaId": media,
      "destination": destination,
    ]
    statement = [registrationID, request, media, destination].joined(separator: ".")
  }

  private func post<T: Decodable>(_ path: String, _ values: [String: String]) async throws -> T {
    let url = URL(string: "https://api.koreaaitel.com/sdk/v2/caller-confirmations" + path)!
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(values)
    let (data, response) = try await client.http.send(request)
    guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url else {
      throw VerifyError.stopped
    }
    return try JSONDecoder().decode(T.self, from: data)
  }

  func prepare() async throws {
    guard !started, !finished, !canceled,
      fields["registrationId"]?.wholeMatch(of: /CR_[0-9a-f]{32}/) != nil,
      fields["destination"]?.wholeMatch(of: /[0-9]{8,11}/) != nil
    else { throw VerifyError.invalid }
    started = true
    var body = fields
    body["signature"] = try client.key(false).sign("kat-prepare-v1." + statement)
      .base64EncodedString()
    let p: Prompt = try await post("", body)
    let time = now()
    guard p.destination == fields["destination"],
      p.caller.wholeMatch(of: /010\*{4}[0-9]{4}/) != nil,
      p.confirmationId.wholeMatch(of: /CC_[a-f0-9]{32}/) != nil,
      p.nonce.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil,
      p.context.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil,
      p.expiresAt > time, p.expiresAt <= time + 60000
    else { throw VerifyError.invalid }
    prompt = p
    if canceled || Task.isCancelled { _ = try await finish(confirm: false) }
  }

  func finish(confirm: Bool) async throws -> CallReviewResult {
    if !confirm { canceled = true }
    guard let p = prompt, !finished, !confirm || !canceled else { throw VerifyError.invalid }
    finished = true
    prompt = nil
    guard now() < p.expiresAt else { return .expired }
    let decision = confirm ? "confirm" : "cancel"
    let message = [
      "kat-response-v1", decision, statement, p.confirmationId, p.nonce, p.context, p.caller,
      String(p.expiresAt),
    ].joined(separator: ".")
    var body = fields
    body["confirmationId"] = p.confirmationId
    body["decision"] = decision
    body["signature"] = try client.key(false).sign(message).base64EncodedString()
    let result: Response = try await post("/response", body)
    guard !result.callAllowed else { throw VerifyError.invalid }
    return result.state
  }
}

#if os(iOS)
  @available(iOS 16.0, *)
  @MainActor public struct CallConfirmationView: View {
    @StateObject private var review: CallReview
    @Environment(\.scenePhase) private var phase
    @State private var completed = false
    @State private var submitting = false
    @State private var opened = false
    private let selection: String
    private let onFinish: (CallReviewResult) -> Void

    public init(
      client: KoreaAITelVerify, registrationID: String, destination: String,
      mediaID: UUID, onFinish: @escaping (CallReviewResult) -> Void
    ) {
      selection = [registrationID, destination, mediaID.uuidString].joined(separator: ".")
      _review = StateObject(
        wrappedValue: CallReview(
          client: client, registrationID: registrationID,
          destination: destination, mediaID: mediaID))
      self.onFinish = onFinish
    }

    private func complete(_ result: CallReviewResult) {
      guard !completed else { return }
      completed = true
      onFinish(result)
    }

    private func respond(_ confirm: Bool) {
      guard !completed, !submitting, !review.finished else { return }
      submitting = true
      let allowed = confirm && phase == .active
      Task {
        let outcome = try? await review.finish(confirm: allowed && phase == .active)
        complete(outcome ?? (allowed ? .blocked : .canceled))
      }
    }

    public var body: some View {
      VStack(spacing: 20) {
        Text("통화 확인").font(.headline)
        if completed {
          Text("통화 확인이 종료되었습니다.")
        } else if let p = review.prompt {
          Text("받는 번호")
          Text(verbatim: p.destination).font(.title.monospacedDigit()).privacySensitive()
          Text("보내는 번호 " + p.caller).privacySensitive()
          Text("시험 중입니다. 확인해도 전화는 걸리지 않습니다.").font(.footnote)
          Button("통화 확인") { respond(true) }.buttonStyle(.borderedProminent).disabled(
            phase != .active)
        } else {
          ProgressView()
        }
        if !completed && !submitting { Button("취소", role: .cancel) { respond(false) } }
      }
      .padding()
      .task(id: phase) {
        // A cold launch starts inactive. Only leaving an active review cancels it.
        guard phase == .active, !opened, !completed, !submitting else { return }
        opened = true
        do {
          try await review.prepare()
          if let p = review.prompt {
            try await Task.sleep(
              for: .milliseconds(max(0, p.expiresAt - Int64(Date().timeIntervalSince1970 * 1000))))
            if !review.finished { complete(.expired) }
          }
        } catch { if !Task.isCancelled { complete(.blocked) } }
      }
      .onReceive(
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
      ) { _ in
        if opened { respond(false) }
      }
      .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) {
        _ in
        if opened { respond(false) }
      }
      .onChange(of: selection) { _ in respond(false) }
      .onChange(of: phase) { if opened && $0 != .active { respond(false) } }
      .onDisappear { respond(false) }
    }
  }
#endif
