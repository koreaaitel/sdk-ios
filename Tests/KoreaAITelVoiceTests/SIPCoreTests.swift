import XCTest
@testable import KoreaAITelVoice

final class SIPCoreTests: XCTestCase {
    func testParsesCompactFoldedHeadersAndBodyByContentLength() throws {
        let text = "SIP/2.0 200 OK\r\n"
            + "v: SIP/2.0/WSS a.invalid;branch=z9hG4bKx;rport\r\n"
            + "f: <sip:a@r>;tag=1\r\n"
            + "t: <sip:b@r>\r\n"
            + " ;tag=2\r\n"
            + "i: abc\r\n"
            + "CSeq: 7 INVITE\r\n"
            + "Record-Route: <sip:p1;lr>, <sip:p2;lr>\r\n"
            + "l: 4\r\n\r\n"
            + "body-extra"
        let m = try SIPMessage(parsing: text)
        XCTAssertEqual(m.statusCode, 200)
        XCTAssertEqual(m.topViaBranch, "z9hG4bKx")
        XCTAssertEqual(m.callID, "abc")
        XCTAssertEqual(m.toTag, "2")
        XCTAssertEqual(m.cseq?.number, 7)
        XCTAssertEqual(m.cseq?.method, "INVITE")
        XCTAssertEqual(m.headers.values("Record-Route"), ["<sip:p1;lr>", "<sip:p2;lr>"])
        XCTAssertEqual(m.body, "body")
    }

    func testRejectsNegativeOrNonNumericContentLength() {
        for bad in ["-1", "abc", "9999999999999999999999"] {
            XCTAssertThrowsError(try SIPMessage(parsing: "SIP/2.0 200 OK\r\nContent-Length: \(bad)\r\n\r\nx"), bad)
        }
    }

    func testSerializeRoundTripSetsContentLength() throws {
        var h = SIPHeaders()
        h.add("Via", "SIP/2.0/WSS x.invalid;branch=z9hG4bK1")
        h.add("Content-Length", "999")
        let m = SIPMessage(startLine: .request(method: "OPTIONS", uri: "sip:r"), headers: h, body: "한글")
        let text = m.serialized()
        XCTAssertTrue(text.contains("Content-Length: 6\r\n"))
        XCTAssertFalse(text.contains("999"))
        XCTAssertEqual(try SIPMessage(parsing: text).body, "한글")
    }

    func testNameAddrAndURIParams() {
        let na = SIPNameAddr(parsing: "\"Kim\" <sip:mrd_1@h.invalid;transport=ws;pn-prid=ab>;+sip.instance=\"<urn:uuid:1>\";expires=3600")!
        XCTAssertEqual(na.displayName, "Kim")
        XCTAssertEqual(na.param("expires"), "3600")
        XCTAssertEqual(na.param("+sip.instance"), "<urn:uuid:1>")
        let uri = SIPURI(parsing: na.uri)!
        XCTAssertEqual(uri.user, "mrd_1")
        XCTAssertEqual(uri.host, "h.invalid")
        XCTAssertEqual(uri.params.value("pn-prid"), "ab")
        XCTAssertEqual(SIPURI(parsing: "sip:192.0.2.3:5063;lr")?.port, 5063)
        // <> 없는 addr-spec 은 ; 뒤가 헤더 파라미터다.
        XCTAssertEqual(SIPNameAddr(parsing: "sip:a@b;tag=9")?.param("tag"), "9")
    }

    /// RFC 2617 §3.5 예시 값.
    func testDigestMatchesRFC2617Example() {
        let ch = DigestChallenge(header: "Digest realm=\"testrealm@host.com\", qop=\"auth,auth-int\", nonce=\"dcd98b7102dd2f0e8b11d0f600bfb0c093\", opaque=\"5ccc069c403ebaf9f0171e9517f40e41\"")!
        let v = DigestAuth.authorization(
            challenge: ch,
            credentials: DigestCredentials(username: "Mufasa", password: "Circle Of Life"),
            method: "GET", uri: "/dir/index.html", nonceCount: 1, cnonce: "0a4f113b"
        )
        XCTAssertTrue(v.contains("response=\"6629fae49393a05397450978507c4ef1\""), v)
        XCTAssertTrue(v.contains("nc=00000001"))
        XCTAssertTrue(v.contains("opaque=\"5ccc069c403ebaf9f0171e9517f40e41\""))
    }

    func testCancelReasonAnsweredElsewhere() {
        var h = SIPHeaders()
        h.add("Reason", "SIP;cause=200;text=\"Call completed elsewhere\"")
        XCTAssertEqual(SIPUserAgent.cancelReason(SIPMessage(startLine: .request(method: "CANCEL", uri: "sip:x"), headers: h)), .answeredElsewhere)
        XCTAssertEqual(SIPUserAgent.cancelReason(SIPMessage(startLine: .request(method: "CANCEL", uri: "sip:x"))), .callerCancelled)
    }

    func testPushPayloadMatchesServerShape() {
        let p = VoicePushPayload(["type": "incoming_call", "callUuid": "5b1e0a3c-6f0e-4b8e-9a7b-3c2d1e0f9a8b", "line": "+12025550102", "from": "", "expiresAt": "1795060000000"])
        XCTAssertNotNil(p)
        XCTAssertNil(p?.from) // 표시제한은 빈 문자열로 온다
        XCTAssertEqual(p?.expiresAt.timeIntervalSince1970, 1_795_060_000)
        XCTAssertNil(VoicePushPayload(["type": "missed_call", "callUuid": "x"]))
        for invalid in ["NaN", "Infinity", "1e50"] {
            var data = pushPayload(callID: "5b1e0a3c-6f0e-4b8e-9a7b-3c2d1e0f9a8b")
            data["expiresAt"] = invalid
            XCTAssertNil(VoicePushPayload(data))
        }
    }
}
