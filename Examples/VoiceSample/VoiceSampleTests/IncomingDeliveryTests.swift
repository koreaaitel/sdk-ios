import Foundation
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
}
