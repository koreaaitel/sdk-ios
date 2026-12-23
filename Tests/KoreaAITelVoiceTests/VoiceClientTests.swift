import XCTest
@testable import KoreaAITelVoice

@MainActor
final class VoiceClientTests: XCTestCase {
    let push = VoicePushBinding(provider: .apns, param: "TEAM123456.com.example.app.voip", token: String(repeating: "ab", count: 32))

    /// 등록을 끝낸 클라이언트(엣지는 3600 으로 줄이고 +sip.pns 로 답한다).
    func registered() async throws -> (VoiceClient, FakeTransport, FakeMediaEngine, RecordingDelegate) {
        let (client, t, media, d) = makeClient()
        let push = self.push
        let state = Task { try await client.register(push: push) }
        let reg = try await t.next { $0.method == "REGISTER" }
        t.deliver(reply(to: reg, 200, "OK", extra: [
            ("Contact", reg.headers.first("Contact")!.replacingOccurrences(of: "expires=604800", with: "expires=3600")),
            ("Feature-Caps", "*;+sip.pns=\"apns\";+sip.pns=\"fcm\""),
        ]))
        _ = try await state.value
        return (client, t, media, d)
    }

    // MARK: 등록

    func testRegisterCarriesRFC8599ContactAndRetriesDigest() async throws {
        let (client, t, _, _) = makeClient()
        let push = self.push
        let state = Task { try await client.register(push: push) }

        let first = try await t.next { $0.method == "REGISTER" }
        XCTAssertEqual(first.requestURI, "sip:account.sip.example.invalid")
        XCTAssertEqual(first.headers.first("To"), "<sip:mrd_abc123@account.sip.example.invalid>")
        let contact = SIPNameAddr(parsing: first.headers.first("Contact")!)!
        let uri = SIPURI(parsing: contact.uri)!
        XCTAssertTrue(uri.host.hasSuffix(".invalid"), "RFC 7118: WS 단말 Contact 는 .invalid")
        XCTAssertEqual(uri.params.value("transport"), "ws")
        XCTAssertEqual(uri.params.value("pn-provider"), "apns")
        XCTAssertEqual(uri.params.value("pn-param"), push.param)
        XCTAssertEqual(uri.params.value("pn-prid"), push.token)
        XCTAssertEqual(contact.param("+sip.instance"), "<urn:uuid:6f1e1f1c-1a2b-4c3d-8e9f-0a1b2c3d4e5f>")
        XCTAssertEqual(contact.param("reg-id"), "1")
        XCTAssertEqual(contact.param("expires"), "604800")
        XCTAssertTrue(first.headers.first("Via")!.hasPrefix("SIP/2.0/WSS "))

        t.deliver(reply(to: first, 401, "Unauthorized", toTag: nil, extra: [
            ("WWW-Authenticate", "Digest realm=\"account.sip.example.invalid\", nonce=\"n1\", qop=\"auth\""),
        ]))
        let second = try await t.next { $0.method == "REGISTER" }
        XCTAssertEqual(second.callID, first.callID, "등록은 같은 Call-ID 를 이어 쓴다")
        XCTAssertEqual(second.cseq!.number, first.cseq!.number + 1)
        XCTAssertNotEqual(second.topViaBranch, first.topViaBranch)
        let auth = second.headers.first("Authorization")!
        XCTAssertTrue(auth.contains("username=\"mrd_abc123\""))
        XCTAssertTrue(auth.contains("uri=\"sip:account.sip.example.invalid\""))

        t.deliver(reply(to: second, 200, "OK", extra: [
            ("Contact", second.headers.first("Contact")!.replacingOccurrences(of: "expires=604800", with: "expires=3600")),
            ("Feature-Caps", "*;+sip.pns=\"apns\""),
        ]))
        let s = try await state.value
        XCTAssertEqual(s, .registered(expires: 3600, pushSupported: true))
        XCTAssertEqual(client.registrationState, s)
    }

    func testPublicWebSocketUsesAssignedAccountRealmForRegisterAndDigest() async throws {
        var credential = testCredential
        credential.webSocketURL = try XCTUnwrap(URL(string: "wss://sip.koreaaitel.com:5063"))
        credential.realm = "test-account.sip.koreaaitel.com"
        let (client, transport, _, _) = makeClient(credential: credential)
        let push = self.push
        let registration = Task { try await client.register(push: push) }
        let first = try await transport.next { $0.method == "REGISTER" }
        XCTAssertEqual(first.requestURI, "sip:test-account.sip.koreaaitel.com")
        XCTAssertEqual(first.headers.first("To"), "<sip:\(credential.username)@test-account.sip.koreaaitel.com>")
        transport.deliver(reply(to: first, 401, "Unauthorized", toTag: nil, extra: [
            ("WWW-Authenticate", "Digest realm=\"test-account.sip.koreaaitel.com\", nonce=\"n1\", qop=\"auth\"")
        ]))
        let second = try await transport.next { $0.method == "REGISTER" }
        let authorization = try XCTUnwrap(second.headers.first("Authorization"))
        XCTAssertTrue(authorization.contains("realm=\"test-account.sip.koreaaitel.com\""))
        XCTAssertTrue(authorization.contains("uri=\"sip:test-account.sip.koreaaitel.com\""))
        transport.deliver(reply(to: second, 200, "OK"))
        _ = try await registration.value
    }

    func testWrongPasswordFailsInsteadOfLooping() async throws {
        let (client, t, _, _) = makeClient()
        let state = Task { try await client.register(push: nil) }
        for _ in 0..<2 {
            let r = try await t.next { $0.method == "REGISTER" }
            t.deliver(reply(to: r, 401, "Unauthorized", toTag: nil, extra: [("WWW-Authenticate", "Digest realm=\"account.sip.example.invalid\", nonce=\"same\"")]))
        }
        do {
            _ = try await state.value
            XCTFail("401 이 반복되면 실패해야 한다")
        } catch let e as VoiceError {
            XCTAssertEqual(e, .authenticationFailed)
        }
    }

    func testForeignRealmChallengeIsNotAnswered() async throws {
        let (client, t, _, _) = makeClient()
        let state = Task { try await client.register(push: nil) }
        let r = try await t.next { $0.method == "REGISTER" }
        t.deliver(reply(to: r, 401, "Unauthorized", toTag: nil, extra: [("WWW-Authenticate", "Digest realm=\"evil.example\", nonce=\"n1\"")]))
        do {
            _ = try await state.value
            XCTFail("자격의 realm 이 아니면 실패해야 한다")
        } catch let e as VoiceError {
            XCTAssertEqual(e, .authenticationFailed)
        }
        XCTAssertTrue(t.sent.allSatisfy { $0.headers.first("Authorization") == nil }, "Authorization 을 보내면 안 된다")
    }

    func testUnregisterOmitsPnPrid() async throws {
        let (client, t, _, _) = try await registered()
        let done = Task { await client.unregister() }
        let r = try await t.next { $0.method == "REGISTER" }
        let uri = SIPURI(parsing: SIPNameAddr(parsing: r.headers.first("Contact")!)!.uri)!
        XCTAssertNil(uri.params.value("pn-prid"), "해제 REGISTER 에는 pn-prid 를 넣지 않는다(계획서 §3)")
        XCTAssertEqual(uri.params.value("pn-provider"), "apns")
        XCTAssertEqual(SIPNameAddr(parsing: r.headers.first("Contact")!)!.param("expires"), "0")
        t.deliver(reply(to: r, 200, "OK"))
        await done.value
        XCTAssertEqual(client.registrationState, .unregistered)
    }

    // MARK: 착신

    func testPushThenInviteThenAcceptAckBye() async throws {
        let (client, t, media, d) = try await registered()
        let callID = "5b1e0a3c-6f0e-4b8e-9a7b-3c2d1e0f9a8b"

        let invite = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: callID)))
        XCTAssertEqual(invite.uuid, UUID(uuidString: callID))
        XCTAssertEqual(invite.line, "+12025550102")
        // 푸시를 받으면 바로 다시 등록한다 — 엣지는 이 재등록을 보고 보류한 INVITE 를 보낸다.
        let rereg = try await t.next { $0.method == "REGISTER" }
        t.deliver(reply(to: rereg, 200, "OK"))

        // 사용자가 INVITE 보다 먼저 받기를 누른다.
        let accepted = Task { try await invite.accept() }
        let inv = edgeInvite(callID: callID)
        t.deliver(inv)

        let ringing = try await t.next { $0.statusCode == 180 }
        XCTAssertEqual(ringing.headers.values("Via").count, 2, "Via 를 모두 돌려준다")
        XCTAssertEqual(ringing.headers.lines("Record-Route"), inv.headers.lines("Record-Route"))
        let localTag = try XCTUnwrap(ringing.toTag)

        let ok = try await t.next { $0.statusCode == 200 && $0.cseq?.method == "INVITE" }
        XCTAssertEqual(ok.toTag, localTag)
        XCTAssertEqual(ok.headers.first("Content-Type"), "application/sdp")
        XCTAssertEqual(ok.body, "v=0\r\no=- 2 2 IN IP4 0.0.0.0\r\ns=answer\r\n")
        XCTAssertEqual(media.sessions.first?.answeredOffer, inv.body)
        let call = try await accepted.value
        XCTAssertEqual(call.state, .connecting)
        await invite.reject() // 늦게 도착한 거절은 ACK 대기 상태를 지우지 않는다.

        // ACK 전까지 200 을 다시 보낸다(RFC 3261 §13.3.1.4).
        _ = try await t.next { $0.statusCode == 200 && $0.cseq?.method == "INVITE" }
        t.deliver(edgeRequest("ACK", for: inv, localTag: localTag, branch: "z9hG4bKack1", cseq: "102 ACK"))
        let connected = await eventually { call.state == .connected }
        XCTAssertTrue(connected)

        let bye = edgeRequest("BYE", for: inv, localTag: localTag, branch: "z9hG4bKbye1", cseq: "103 BYE")
        t.deliver(bye)
        let byeOK = try await t.next { $0.statusCode == 200 && $0.cseq?.method == "BYE" }
        XCTAssertEqual(byeOK.topViaBranch, "z9hG4bKbye1")
        let ended = await eventually { call.state == .ended(.remoteHangup) }
        XCTAssertTrue(ended)
        XCTAssertTrue(media.sessions.first?.closed ?? false)
        XCTAssertTrue(d.callStates.contains(.connected))
    }

    /// 백그라운드에서 연결이 끊어졌을 수 있어 푸시를 받으면 새 연결에서 재등록한다.
    func testIncomingPushReregistersOnFreshConnection() async throws {
        let (client, t, _, d) = try await registered()
        XCTAssertEqual(t.connects, 1)
        // 앱이 앞으로 나올 때 하던 등록이 멈춘 소켓에 매달려 있다(응답 없음).
        let push = self.push
        let stale = Task { try await client.register(push: push) }
        _ = try await t.next { $0.method == "REGISTER" }

        _ = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: "0b1c2d3e-4f50-4617-8829-3a4b5c6d7e8f")))
        // 새 소켓 하나에서 기존 요청의 재시도와 푸시 재등록이 각각 응답을 기다린다.
        var branches = Set<String>()
        for _ in 0..<2 {
            let rereg = try await t.next { $0.method == "REGISTER" }
            let branch = try XCTUnwrap(rereg.topViaBranch)
            XCTAssertTrue(branches.insert(branch).inserted)
            let contact = try XCTUnwrap(rereg.headers.first("Contact"))
            XCTAssertNotNil(SIPURI(parsing: SIPNameAddr(parsing: contact)!.uri)!.params.value("pn-prid"))
            t.deliver(reply(to: rereg, 200, "OK", extra: [
                ("Contact", contact.replacingOccurrences(of: "expires=604800", with: "expires=3600")),
                ("Feature-Caps", "*;+sip.pns=\"apns\""),
            ]))
        }
        XCTAssertEqual(t.connects, 2, "착신 푸시와 재시도가 새 연결 하나를 공유한다")
        let retried = try await stale.value
        XCTAssertEqual(retried, .registered(expires: 3600, pushSupported: true))
        let registeredAgain = await eventually { client.registrationState == .registered(expires: 3600, pushSupported: true) }
        XCTAssertTrue(registeredAgain)

        XCTAssertEqual(client.registrationState, .registered(expires: 3600, pushSupported: true))
        XCTAssertFalse(d.registrations.contains { if case .failed = $0 { return true } else { return false } })

        // 새 연결로 온 INVITE 를 받을 수 있다.
        t.deliver(edgeInvite(callID: "0b1c2d3e-4f50-4617-8829-3a4b5c6d7e8f"))
        _ = try await t.next { $0.statusCode == 180 }
    }

    /// 앞으로 나오며 하는 등록과 착신 푸시 재등록이 겹쳐도 연결은 하나만 연다(둘이면 INVITE 가 버려진 쪽으로 온다).
    func testConcurrentRegisterDuringPushSharesOneNewConnection() async throws {
        let (client, t, _, _) = try await registered()
        _ = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: "2d3e4f50-6172-4839-8a41-5c6d7e8f9012")))
        let push = self.push
        let foreground = Task { try await client.register(push: push) }
        // 두 등록이 모두 같은 새 연결로 나간다. 버려질 연결로 하나가 먼저 나갈 수도 있어, 온 등록에는 모두 답한다.
        let edge = Task {
            while !Task.isCancelled {
                guard let r = try? await t.next({ $0.method == "REGISTER" }) else { continue }
                t.deliver(reply(to: r, 200, "OK", extra: [
                    ("Contact", r.headers.first("Contact")!.replacingOccurrences(of: "expires=604800", with: "expires=3600")),
                    ("Feature-Caps", "*;+sip.pns=\"apns\""),
                ]))
            }
        }
        defer { edge.cancel() }
        let state = try await foreground.value
        XCTAssertEqual(state, .registered(expires: 3600, pushSupported: true), "겹친 등록도 실패가 아니라 새 연결의 결과를 돌려준다")
        XCTAssertEqual(t.connects, 2, "처음 연결 + 푸시 뒤 새 연결 하나")
    }

    /// 받기 뒤 ICE 수집 중에 초대가 없어지면(CANCEL·거절) 미디어를 닫는다 — 마이크를 잡은 채 남지 않는다.
    func testAcceptFailureAfterAnswerClosesMedia() async throws {
        let (client, t, media, _) = try await registered()
        media.answerDelay = 0.2
        let callID = "3e4f5061-7283-494a-8b52-6d7e8f901234"
        let invite = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: callID)))
        let rereg = try await t.next { $0.method == "REGISTER" }
        t.deliver(reply(to: rereg, 200, "OK"))
        let inv = edgeInvite(callID: callID)
        t.deliver(inv)
        _ = try await t.next { $0.statusCode == 180 }

        let accepted = Task { try await invite.accept() }
        let gathering = await eventually { media.sessions.count == 1 }
        XCTAssertTrue(gathering)
        var h = SIPHeaders()
        h.add("Via", inv.headers.lines("Via").first!)
        h.add("From", inv.headers.first("From")!)
        h.add("To", inv.headers.first("To")!)
        h.add("Call-ID", callID)
        h.add("CSeq", "102 CANCEL")
        t.deliver(SIPMessage(startLine: .request(method: "CANCEL", uri: inv.requestURI!), headers: h))
        _ = try await t.next { $0.statusCode == 487 }

        do {
            _ = try await accepted.value
            XCTFail("초대가 없어졌으니 받기는 실패해야 한다")
        } catch {}
        XCTAssertTrue(media.sessions.first?.closed ?? false, "미디어를 닫는다")
        // 남은 통화가 없으니 다음 착신 푸시는 새 연결로 등록한다.
        _ = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: "4f506172-8394-4a5b-8c63-7e8f90123456")))
        _ = try await t.next { $0.method == "REGISTER" }
        XCTAssertEqual(t.connects, 3)
    }

    /// 백그라운드로 갈 때 쉬는 연결은 닫고, 다음 등록은 새로 연다. 착신이 있으면 닫지 않는다.
    func testDisconnectIfIdle() async throws {
        let (client, t, _, _) = try await registered()
        _ = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: "50617283-94a5-4b4c-8d6e-7f9012345678")))
        let rereg = try await t.next { $0.method == "REGISTER" }
        t.deliver(reply(to: rereg, 200, "OK"))
        XCTAssertEqual(t.connects, 2)
        await client.disconnectIfIdle()
        let push = self.push
        let again = Task { try await client.register(push: push) }
        let r = try await t.next { $0.method == "REGISTER" }
        XCTAssertEqual(t.connects, 2, "울리는 착신이 있으면 연결을 닫지 않는다")
        t.deliver(reply(to: r, 200, "OK"))
        _ = try await again.value

        let (idle, t2, _, _) = try await registered()
        await idle.disconnectIfIdle()
        let reg = Task { try await idle.register(push: push) }
        let r2 = try await t2.next { $0.method == "REGISTER" }
        XCTAssertEqual(t2.connects, 2, "쉬는 연결은 닫고 다음 등록은 새로 연다")
        t2.deliver(reply(to: r2, 200, "OK"))
        _ = try await reg.value
    }

    /// 통화 중에는 연결을 끊지 않는다(그 통화의 다이얼로그가 이 연결에 있다).
    func testIncomingPushDuringCallKeepsConnection() async throws {
        let (client, t, _, _) = try await registered()
        let call = client.connect(to: "2025550101", callerID: "2025550102")
        let inv = try await t.next { $0.method == "INVITE" }
        t.deliver(reply(to: inv, 200, "OK", toTag: "legA", extra: [("Contact", "<sip:a@192.0.2.5>")], body: "v=0\r\n"))
        _ = try await t.next { $0.method == "ACK" }
        let connected = await eventually { call.state == .connected }
        XCTAssertTrue(connected)

        _ = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: "1c2d3e4f-5061-4728-8930-4b5c6d7e8f90")))
        let rereg = try await t.next { $0.method == "REGISTER" }
        XCTAssertEqual(t.connects, 1, "통화 중엔 같은 연결로 재등록")
        t.deliver(reply(to: rereg, 200, "OK"))
        XCTAssertEqual(call.state, .connected)
    }

    func testCancelFromEdgeEndsInviteAsAnsweredElsewhere() async throws {
        let (client, t, _, d) = try await registered()
        let callID = "11111111-2222-4333-8444-555555555555"
        let invite = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: callID)))
        // 엣지는 재등록을 본 뒤에 INVITE 를 보낸다.
        let rereg = try await t.next { $0.method == "REGISTER" }
        t.deliver(reply(to: rereg, 200, "OK"))
        let inv = edgeInvite(callID: callID)
        t.deliver(inv)
        _ = try await t.next { $0.statusCode == 180 }

        var h = SIPHeaders()
        h.add("Via", inv.headers.lines("Via").first!)
        h.add("From", inv.headers.first("From")!)
        h.add("To", inv.headers.first("To")!)
        h.add("Call-ID", callID)
        h.add("CSeq", "102 CANCEL")
        h.add("Reason", "SIP;cause=200;text=\"Call completed elsewhere\"")
        t.deliver(SIPMessage(startLine: .request(method: "CANCEL", uri: inv.requestURI!), headers: h))

        let cancelOK = try await t.next { $0.statusCode == 200 && $0.cseq?.method == "CANCEL" }
        XCTAssertEqual(cancelOK.topViaBranch, inv.topViaBranch)
        let terminated = try await t.next { $0.statusCode == 487 }
        XCTAssertEqual(terminated.cseq?.method, "INVITE")
        let ended = await eventually { d.ended.contains { $0.0 === invite && $0.1 == .answeredElsewhere } }
        XCTAssertTrue(ended)
    }

    func testRejectBeforeInviteArrivesDeclinesWhenItComes() async throws {
        let (client, t, _, d) = try await registered()
        let callID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let invite = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: callID)))
        await invite.reject()
        XCTAssertTrue(d.ended.contains { $0.0 === invite && $0.1 == .declined }, "화면은 바로 닫는다")
        let rereg = try await t.next { $0.method == "REGISTER" }
        t.deliver(reply(to: rereg, 200, "OK"))
        t.deliver(edgeInvite(callID: callID))
        let declined = try await t.next { $0.statusCode == 603 }
        XCTAssertEqual(declined.callID, callID)
    }

    func testColdStartEndsRingingWhenTransportCloses() async throws {
        let (client, t, _, d) = makeClient()
        client.setPushBinding(push)
        let callID = "00000000-aaaa-4ccc-8ddd-eeeeeeeeeeee"
        let invite = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: callID)))
        let reg = try await t.next { $0.method == "REGISTER" }
        let address = try XCTUnwrap(SIPNameAddr(parsing: XCTUnwrap(reg.headers.first("Contact"))))
        let params = try XCTUnwrap(SIPURI(parsing: address.uri)).params
        XCTAssertEqual(params.value("pn-provider"), "apns")
        XCTAssertEqual(params.value("pn-prid"), push.token)
        XCTAssertEqual(params.value("pn-param"), push.param)
        t.deliver(reply(to: reg, 200, "OK"))
        t.deliver(edgeInvite(callID: callID))
        _ = try await t.next { $0.statusCode == 180 }
        t.close()
        let ended = await eventually { d.ended.contains { $0.0 === invite && $0.1 == .failed(.transport("closed")) } }
        XCTAssertTrue(ended)
    }

    func testDeclinedPushEndsOnlyOnceWhenInviteNeverArrives() async throws {
        let (client, t, _, d) = makeClient()
        let invite = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: "bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee")))
        await invite.reject()
        await invite.reject()
        let reg = try await t.next { $0.method == "REGISTER" }
        t.deliver(reply(to: reg, 200, "OK"))
        client.finishInvite(invite, reason: .expired)
        XCTAssertEqual(d.ended.map { $0.1 }, [.declined])
    }

    func testExpiredPushEndsImmediately() async throws {
        let (client, _, _, d) = makeClient()
        let invite = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: "12345678-1234-4234-8234-123456789012", expiresIn: -1)))
        XCTAssertTrue(invite.isExpired)
        XCTAssertEqual(d.ended.first?.1, .expired)
    }

    func testPushWithoutInviteExpiresAfterDeadline() async throws {
        let (client, t, _, d) = try await registered()
        client.inviteGrace = 0
        let invite = try XCTUnwrap(client.handleIncomingPush(pushPayload(callID: "99999999-1234-4234-8234-123456789012", expiresIn: 0.2)))
        let rereg = try await t.next { $0.method == "REGISTER" }
        t.deliver(reply(to: rereg, 200, "OK"))
        let expired = await eventually { d.ended.contains { $0.0 === invite && $0.1 == .expired } }
        XCTAssertTrue(expired)
    }

    // MARK: 발신

    func testOutgoingDigestRingingConnectAndHangup() async throws {
        let (client, t, media, _) = try await registered()
        let call = client.connect(to: "2025550101", callerID: "2025550102")

        let inv1 = try await t.next { $0.method == "INVITE" }
        XCTAssertEqual(inv1.requestURI, "sip:2025550101@account.sip.example.invalid")
        XCTAssertTrue(inv1.headers.first("From")!.hasPrefix("<sip:2025550102@account.sip.example.invalid>"), "From user = 발신번호")
        XCTAssertEqual(inv1.body, "v=0\r\no=- 1 1 IN IP4 0.0.0.0\r\ns=offer\r\n")

        t.deliver(reply(to: inv1, 407, "Proxy Authentication Required", extra: [
            ("Proxy-Authenticate", "Digest realm=\"account.sip.example.invalid\", nonce=\"n2\""),
        ]))
        let ack407 = try await t.next { $0.method == "ACK" }
        XCTAssertEqual(ack407.topViaBranch, inv1.topViaBranch, "non-2xx ACK 는 INVITE 와 같은 branch")
        XCTAssertEqual(ack407.cseq?.number, inv1.cseq?.number)

        let inv2 = try await t.next { $0.method == "INVITE" }
        XCTAssertEqual(inv2.cseq!.number, inv1.cseq!.number + 1)
        XCTAssertEqual(inv2.callID, inv1.callID)
        XCTAssertTrue(inv2.headers.first("Proxy-Authorization")!.contains("username=\"mrd_abc123\""), "digest 사용자는 SIP username")

        t.deliver(reply(to: inv2, 180, "Ringing", toTag: "ast9"))
        let ringing = await eventually { call.state == .ringing }
        XCTAssertTrue(ringing)

        t.deliver(reply(to: inv2, 200, "OK", toTag: "ast9", extra: [
            ("Record-Route", "<sip:192.0.2.3;r2=on;lr>"),
            ("Record-Route", "<sip:192.0.2.3:45063;transport=ws;r2=on;lr>"),
            ("Contact", "<sip:peer@192.0.2.5:5080>"),
            ("Content-Type", "application/sdp"),
        ], body: "v=0\r\ns=answer-from-edge\r\n"))
        let ack = try await t.next { $0.method == "ACK" }
        XCTAssertEqual(ack.requestURI, "sip:peer@192.0.2.5:5080", "2xx ACK 는 상대 Contact 로")
        XCTAssertEqual(ack.headers.values("Route"), ["<sip:192.0.2.3:45063;transport=ws;r2=on;lr>", "<sip:192.0.2.3;r2=on;lr>"], "UAC 경로 = Record-Route 역순")
        XCTAssertEqual(ack.cseq?.number, inv2.cseq?.number)
        XCTAssertNotEqual(ack.topViaBranch, inv2.topViaBranch)
        let connected = await eventually { call.state == .connected }
        XCTAssertTrue(connected)
        XCTAssertEqual(media.sessions.first?.remoteAnswer, "v=0\r\ns=answer-from-edge\r\n")

        let hung = Task { await call.hangup() }
        let bye = try await t.next { $0.method == "BYE" }
        XCTAssertEqual(bye.requestURI, "sip:peer@192.0.2.5:5080")
        XCTAssertEqual(bye.headers.values("Route").count, 2)
        XCTAssertEqual(bye.toTag, "ast9")
        XCTAssertGreaterThan(bye.cseq!.number, inv2.cseq!.number)
        t.deliver(reply(to: bye, 200, "OK", toTag: nil))
        await hung.value
        XCTAssertEqual(call.state, .ended(.localHangup))
    }

    /// 받기 전 소리(RFC 3960): 183 + SDP → pranswer 적용·hasEarlyMedia, 2xx SDP 로 확정.
    func testOutgoingEarlyMediaAppliesProvisionalAnswer() async throws {
        let (client, t, media, d) = try await registered()
        let call = client.connect(to: "2025550101", callerID: "2025550102")
        let inv = try await t.next { $0.method == "INVITE" }
        t.deliver(reply(to: inv, 180, "Ringing", toTag: "x1"))
        let ringing = await eventually { call.state == .ringing }
        XCTAssertTrue(ringing)
        XCTAssertFalse(call.hasEarlyMedia, "180 만이면 소리가 없다 — 앱이 연결음을 낸다")
        t.deliver(reply(to: inv, 183, "Session Progress", toTag: "x1", extra: [("Content-Type", "application/sdp")], body: "v=0\r\ns=early\r\n"))
        let early = await eventually { call.hasEarlyMedia }
        XCTAssertTrue(early)
        XCTAssertEqual(media.sessions.first?.provisional, ["v=0\r\ns=early\r\n"])
        XCTAssertTrue(d.callStates.contains(.ringing))
        // 재전송된 같은 183 은 다시 걸지 않는다.
        t.deliver(reply(to: inv, 183, "Session Progress", toTag: "x1", extra: [("Content-Type", "application/sdp")], body: "v=0\r\ns=early\r\n"))
        t.deliver(reply(to: inv, 200, "OK", toTag: "x1", extra: [("Contact", "<sip:a@192.0.2.5>"), ("Content-Type", "application/sdp")], body: "v=0\r\ns=final\r\n"))
        _ = try await t.next { $0.method == "ACK" }
        let connected = await eventually { call.state == .connected }
        XCTAssertTrue(connected)
        XCTAssertEqual(media.sessions.first?.provisional.count, 1)
        XCTAssertEqual(media.sessions.first?.remoteAnswer, "v=0\r\ns=final\r\n")
    }

    /// 183 과 200 이 붙어 와도 pranswer 가 answer 보다 먼저다(뒤에 걸리면 WebRTC 가 깨진다 — 코드리뷰).
    func testEarly183Then200SameTickKeepsOrder() async throws {
        let (client, t, media, _) = try await registered()
        let call = client.connect(to: "2025550101", callerID: "2025550102")
        let inv = try await t.next { $0.method == "INVITE" }
        t.deliver(reply(to: inv, 183, "Session Progress", toTag: "x1", extra: [("Content-Type", "application/sdp")], body: "v=0\r\ns=early\r\n"))
        t.deliver(reply(to: inv, 200, "OK", toTag: "x1", extra: [("Contact", "<sip:a@192.0.2.5>"), ("Content-Type", "application/sdp")], body: "v=0\r\ns=final\r\n"))
        let connected = await eventually { call.state == .connected }
        XCTAssertTrue(connected)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(media.sessions.first?.sdpOrder, ["pr", "answer"])
        XCTAssertEqual(media.sessions.first?.remoteAnswer, "v=0\r\ns=final\r\n")
    }

    /// SDP 만 주고 소리(RTP)가 없는 받기 전이면 hasEarlyMedia 를 켜지 않는다 — 앱이 연결음을 유지한다. 소리가 오면 켠다.
    func testEarlyMediaWaitsForAudioPackets() async throws {
        let (client, t, media, _) = try await registered()
        let call = client.connect(to: "2025550101", callerID: "2025550102")
        let inv = try await t.next { $0.method == "INVITE" }
        media.sessions.first?.audioPackets = 0
        t.deliver(reply(to: inv, 183, "Session Progress", toTag: "x1", extra: [("Content-Type", "application/sdp")], body: "v=0\r\ns=early\r\n"))
        _ = await eventually { media.sessions.first?.provisional.count == 1 }
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(call.state, .ringing)
        XCTAssertFalse(call.hasEarlyMedia, "소리 없는 받기 전이면 앱 연결음을 끄지 않는다")
        media.sessions.first?.audioPackets = 12
        let early = await eventually(timeout: 2) { call.hasEarlyMedia }
        XCTAssertTrue(early)
    }

    /// 2xx 에 SDP 가 없으면 183 의 SDP 가 최종 answer 다.
    func testOutgoing2xxWithoutSDPUsesEarlyAnswer() async throws {
        let (client, t, media, _) = try await registered()
        let call = client.connect(to: "2025550101", callerID: "2025550102")
        let inv = try await t.next { $0.method == "INVITE" }
        t.deliver(reply(to: inv, 183, "Session Progress", toTag: "x1", extra: [("Content-Type", "application/sdp")], body: "v=0\r\ns=early\r\n"))
        _ = await eventually { call.hasEarlyMedia }
        t.deliver(reply(to: inv, 200, "OK", toTag: "x1", extra: [("Contact", "<sip:a@192.0.2.5>")]))
        _ = try await t.next { $0.method == "ACK" }
        let connected = await eventually { call.state == .connected }
        XCTAssertTrue(connected)
        XCTAssertEqual(media.sessions.first?.remoteAnswer, "v=0\r\ns=early\r\n")
    }

    func testForkedSecond2xxIsAckedAndClosed() async throws {
        let (client, t, _, _) = try await registered()
        let call = client.connect(to: "2025550101", callerID: "2025550102")
        let inv = try await t.next { $0.method == "INVITE" }
        t.deliver(reply(to: inv, 200, "OK", toTag: "legA", extra: [("Contact", "<sip:a@192.0.2.5>")], body: "v=0\r\n"))
        _ = try await t.next { $0.method == "ACK" && $0.toTag == "legA" }
        _ = await eventually { call.state == .connected }

        t.deliver(reply(to: inv, 200, "OK", toTag: "legB", extra: [("Contact", "<sip:b@192.0.2.6>")], body: "v=0\r\n"))
        let ackB = try await t.next { $0.method == "ACK" }
        XCTAssertEqual(ackB.toTag, "legB")
        XCTAssertEqual(ackB.requestURI, "sip:b@192.0.2.6")
        let byeB = try await t.next { $0.method == "BYE" }
        XCTAssertEqual(byeB.toTag, "legB", "두 번째 다이얼로그는 ACK 뒤 BYE 로 닫는다(RFC 3261 §13.2.2.4)")
        XCTAssertEqual(call.state, .connected, "먼저 받은 다이얼로그는 그대로")

        // 첫 다이얼로그의 2xx 재전송에는 ACK 만 다시.
        t.deliver(reply(to: inv, 200, "OK", toTag: "legA", extra: [("Contact", "<sip:a@192.0.2.5>")], body: "v=0\r\n"))
        let reAck = try await t.next { $0.method == "ACK" }
        XCTAssertEqual(reAck.toTag, "legA")
    }

    func testCancelOutgoingBeforeAnswer() async throws {
        let (client, t, _, _) = try await registered()
        let call = client.connect(to: "2025550101", callerID: "2025550102")
        let inv = try await t.next { $0.method == "INVITE" }
        t.deliver(reply(to: inv, 180, "Ringing", toTag: "x1"))
        _ = await eventually { call.state == .ringing }

        let hung = Task { await call.hangup() }
        let cancel = try await t.next { $0.method == "CANCEL" }
        XCTAssertEqual(cancel.topViaBranch, inv.topViaBranch, "CANCEL 은 INVITE 와 같은 branch")
        XCTAssertEqual(cancel.cseq?.number, inv.cseq?.number)
        XCTAssertEqual(cancel.cseq?.method, "CANCEL")
        t.deliver(reply(to: cancel, 200, "OK", toTag: nil))
        t.deliver(reply(to: inv, 487, "Request Terminated", toTag: "x1"))
        let ack = try await t.next { $0.method == "ACK" }
        XCTAssertEqual(ack.topViaBranch, inv.topViaBranch)
        await hung.value
        let ended = await eventually { call.state == .ended(.localHangup) }
        XCTAssertTrue(ended)
    }

    func testOutgoingUsesGivenUUIDAsCallID() async throws {
        let (client, t, _, _) = try await registered()
        let uuid = UUID(uuidString: "0A1B2C3D-4E5F-4061-8293-A4B5C6D7E8F9")!
        let call = client.connect(to: "2025550101", callerID: "+12025550102", uuid: uuid)
        XCTAssertEqual(call.uuid, uuid, "CallKit 발신 UUID 를 그대로 쓴다")
        let inv = try await t.next { $0.method == "INVITE" }
        XCTAssertEqual(inv.callID, uuid.uuidString.lowercased())
        await call.hangup()
    }

    /// 걸자마자 끊으면(INVITE 를 보내기 전) INVITE 가 나가지 않는다 — 상대 전화가 울리면 안 된다.
    func testHangupBeforeInviteSendsNoInvite() async throws {
        let (client, t, _, _) = try await registered()
        let call = client.connect(to: "2025550101", callerID: "2025550102")
        await call.hangup()
        XCTAssertEqual(call.state, .ended(.localHangup))
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(t.sent.contains { $0.method == "INVITE" }, "끊은 발신의 INVITE 가 나갔다")
    }

    /// 연결을 여는 중에 끊어도(등록 전 첫 발신) INVITE 가 나가지 않는다.
    func testHangupWhileConnectingSendsNoInvite() async throws {
        let (client, t, _, _) = makeClient()
        let call = client.connect(to: "2025550101", callerID: "2025550102")
        await call.hangup()
        XCTAssertEqual(call.state, .ended(.localHangup))
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(t.sent.contains { $0.method == "INVITE" }, "끊은 발신의 INVITE 가 나갔다")
    }
}
