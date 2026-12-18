#if os(iOS)
  import MessageUI
  import SwiftUI
  @available(iOS 16.0, *)
  public struct SMSComposer: UIViewControllerRepresentable {
    public init(request: VerificationRequest, finish: @escaping (MessageComposeResult) -> Void) {
      self.request = request
      self.finish = finish
    }
    let request: VerificationRequest
    let finish: (MessageComposeResult) -> Void

    @MainActor
    public final class Coordinator: NSObject, @preconcurrency MFMessageComposeViewControllerDelegate
    {
      let parent: SMSComposer
      init(_ parent: SMSComposer) { self.parent = parent }
      public func messageComposeViewController(
        _ controller: MFMessageComposeViewController, didFinishWith result: MessageComposeResult
      ) {
        parent.finish(result)
      }
    }
    public func makeCoordinator() -> Coordinator { Coordinator(self) }
    public func makeUIViewController(context: Context) -> MFMessageComposeViewController {
      let controller = MFMessageComposeViewController()
      controller.messageComposeDelegate = context.coordinator
      guard request.valid() else { return controller }
      controller.recipients = [request.sendTo]
      controller.body = request.body
      return controller
    }
    public func updateUIViewController(
      _ controller: MFMessageComposeViewController, context: Context
    ) {}
  }
#endif
