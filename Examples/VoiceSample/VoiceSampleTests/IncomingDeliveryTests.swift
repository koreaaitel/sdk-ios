import CallKit
import XCTest

final class IncomingDeliveryTests: XCTestCase {
    func testColdStartUsesSavedTokenUntilPushKitRotatesIt() {
        var delivery = IncomingDelivery()
        let saved = Data(repeating: 1, count: 32)
        let next = Data(repeating: 2, count: 32)
        XCTAssertEqual(delivery.effectiveToken(saved: saved), saved)
        delivery.didUpdateToken(next)
        XCTAssertEqual(delivery.effectiveToken(saved: nil), next)
        XCTAssertEqual(delivery.effectiveToken(saved: saved), next)
    }

    func testTokenInvalidatedBeforeUnlockDoesNotRestoreStaleBinding() {
        var delivery = IncomingDelivery()
        delivery.didUpdateToken(nil)
        XCTAssertNil(delivery.effectiveToken(saved: Data(repeating: 1, count: 32)))
    }

    func testCancelBeforeReportCompletionPreservesOriginalReasonOnce() {
        let id = UUID()
        var delivery = IncomingDelivery()
        delivery.beginReport(id)
        XCTAssertTrue(delivery.deferEndIfPending(id, reason: .answeredElsewhere))
        XCTAssertTrue(delivery.deferEndIfPending(id, reason: .remoteEnded))
        XCTAssertEqual(delivery.completeReport(id), .answeredElsewhere)
        XCTAssertNil(delivery.completeReport(id))
    }

    func testPendingReportDoesNotSwallowEndForAnotherCall() {
        let a = UUID(), b = UUID()
        var delivery = IncomingDelivery()
        delivery.beginReport(a)
        delivery.beginReport(b)
        XCTAssertTrue(delivery.deferEndIfPending(a, reason: .remoteEnded))
        XCTAssertNil(delivery.completeReport(b))
        XCTAssertFalse(delivery.deferEndIfPending(b, reason: .unanswered))
        XCTAssertEqual(delivery.completeReport(a), .remoteEnded)
    }
}
