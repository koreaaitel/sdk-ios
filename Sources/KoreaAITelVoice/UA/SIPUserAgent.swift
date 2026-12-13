import Foundation

/// UA 가 바깥(공개 API)으로 내보내는 일.
enum UAEvent: Sendable {
    case registration(VoiceRegistrationState)
    /// 새 착신 INVITE. callID 는 푸시의 callUuid 와 같다.
    case incomingInvite(callID: String, from: String?, to: String?)
    /// 받기 전에 끝난 착신(CANCEL 등).
    case inviteEnded(callID: String, reason: VoiceCallEndReason)
    /// 다이얼로그가 성립했다(착신 200 에 ACK, 발신 2xx).
    case callConnected(callID: String)
    case callEnded(callID: String, reason: VoiceCallEndReason)
    case transportClosed
}

struct UAConfig: Sendable {
    var credential: VoiceCredential
    /// RFC 5626 `+sip.instance` — 설치마다 고정. 엣지는 이것과 AoR 로 기기를 본다.
    var instanceID: UUID
    var userAgent: String = "KoreaAITelVoice/\(KoreaAITelVoice.version)"
    /// 요청한 등록 만료(초). 앱이 잠들어 있어도 푸시 바인딩이 살아 있도록 길게 둔다(RFC 8599 §5). 엣지가 줄이면 그 값으로 갱신한다.
    var registerExpires: Int = 604_800
    /// RFC 3261 T1.
    var t1: TimeInterval = 0.5
    var t2: TimeInterval = 4
}

/// SIP UA 코어. 연결 하나(WSS) 위에서 등록·착신(UAS)·발신(UAC)·다이얼로그를 다룬다.
/// WSS 는 신뢰 전송이라 요청 재전송은 없다. 예외는 RFC 3261 §13.3.1.4 의 2xx 재전송(ACK 를 받을 때까지).
actor SIPUserAgent {
    let config: UAConfig
    private let transport: SIPTransport
    private let localHost = SIPIdentifiers.invalidHost()
    private var events: AsyncStream<UAEvent>.Continuation?
    private var readLoop: Task<Void, Never>?

    // 클라이언트 트랜잭션: 맨 위 Via branch → 기다리는 쪽.
    private var pending: [String: PendingRequest] = [:]
    // 성립한 다이얼로그: Call-ID → 다이얼로그.
    private var dialogs: [String: Dialog] = [:]
    // 받기 전 착신: Call-ID → 서버 INVITE.
    private var invites: [String: ServerInvite] = [:]
    // 발신 중(최종 응답 전): Call-ID → 클라이언트 INVITE.
    private var outgoing: [String: ClientInvite] = [:]
    /// INVITE 를 보내기 전에 끊은 발신 Call-ID. 끊기와 INVITE 가 엇갈려도 INVITE 가 나가지 않게 한다.
    private var abandonedOutgoing: Set<String> = []

    // 등록
    private var registerCallID = SIPIdentifiers.callID()
    private var registerCSeq: UInt32 = 0
    private var registerRefresh: Task<Void, Never>?
    private var push: VoicePushBinding?
    private var authCache: (challenge: DigestChallenge, header: String, count: UInt32)?

    init(config: UAConfig, transport: SIPTransport) {
        self.config = config
        self.transport = transport
    }

    func eventStream() -> AsyncStream<UAEvent> {
        let (s, c) = AsyncStream<UAEvent>.makeStream()
        events = c
        return s
    }

    // MARK: 연결

    func start() async throws {
        if readLoop != nil { return }
        let stream = transport.incoming()
        try await transport.connect()
        readLoop = Task { [weak self] in
            for await text in stream {
                await self?.receive(text)
            }
            await self?.transportDidClose()
        }
    }

    func stop() {
        registerRefresh?.cancel()
        readLoop?.cancel()
        readLoop = nil
        // 기다리던 요청은 바로 끝낸다(안 그러면 Timer F·B 까지 매달린다).
        for (_, p) in pending {
            p.timeout?.cancel()
            p.continuation?.resume(throwing: VoiceError.transport("closed"))
        }
        pending.removeAll()
        abandonedOutgoing.removeAll()
        transport.close()
    }

    private func transportDidClose() {
        readLoop = nil
        registerRefresh?.cancel()
        for (_, p) in pending { p.continuation?.resume(throwing: VoiceError.transport("closed")) }
        pending.removeAll()
        events?.yield(.transportClosed)
    }

    // MARK: 받은 메시지

    func receive(_ text: String) async {
        guard let msg = try? SIPMessage(parsing: text) else { return }
        if msg.isRequest {
            await handleRequest(msg)
        } else {
            await handleResponse(msg)
        }
    }

    private func handleResponse(_ r: SIPMessage) async {
        guard let branch = r.topViaBranch, let code = r.statusCode, let method = r.cseq?.method else { return }
        // CANCEL 응답은 INVITE 와 같은 branch 로 온다 — 메서드까지 같아야 짝이다(RFC 3261 §17.1.3).
        let key = Self.txKey(branch, method)
        if let p = pending[key] {
            if code < 200 {
                // INVITE 는 1xx 를 받으면 Timer B 를 멈춘다 — 그 뒤로는 울리는 동안 최종 응답을 기다린다.
                if method == "INVITE" {
                    p.timeout?.cancel()
                    pending[key]?.timeout = nil
                }
                p.onProvisional?(r)
                return
            }
            pending[key] = nil
            p.timeout?.cancel()
            p.continuation?.resume(returning: r)
            return
        }
        // 이미 최종 응답을 넘긴 INVITE 의 늦은 2xx: 재전송이면 ACK 를 다시, 다른 to-tag(포킹)면 ACK 후 BYE(RFC 3261 §13.2.2.4).
        if code >= 200, code < 300, r.cseq?.method == "INVITE", let callID = r.callID {
            await handleLate2xx(r, callID: callID)
        }
    }

    private func handleRequest(_ req: SIPMessage) async {
        guard let method = req.method, let callID = req.callID else { return }
        switch method {
        case "INVITE":
            if req.toTag == nil {
                await handleNewInvite(req, callID: callID)
            } else {
                await handleReInvite(req, callID: callID)
            }
        case "ACK":
            handleAck(req, callID: callID)
        case "CANCEL":
            await handleCancel(req, callID: callID)
        case "BYE":
            await handleBye(req, callID: callID)
        case "OPTIONS", "UPDATE", "INFO", "NOTIFY":
            await respond(req, 200, "OK")
        default:
            await respond(req, 405, "Method Not Allowed", extra: [("Allow", Self.allow)])
        }
    }

    static let allow = "INVITE, ACK, CANCEL, BYE, OPTIONS, UPDATE, INFO, NOTIFY"

    // MARK: 보내기

    private func send(_ m: SIPMessage) async {
        try? await transport.send(m.serialized())
    }

    /// 요청 하나를 보내고 최종 응답을 기다린다(Timer B/F = 64·T1).
    static func txKey(_ branch: String, _ method: String) -> String { "\(branch)|\(method)" }

    private func request(_ m: SIPMessage, onProvisional: (@Sendable (SIPMessage) -> Void)? = nil) async throws -> SIPMessage {
        guard let viaBranch = m.topViaBranch, let method = m.method else { throw VoiceError.invalidState("no branch") }
        let branch = Self.txKey(viaBranch, method)
        let timeout = 64 * config.t1
        return try await withCheckedThrowingContinuation { c in
            let t = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                // 취소(1xx·최종 응답)되면 sleep 이 바로 끝난다 — 그때 만료로 처리하면 안 된다.
                guard !Task.isCancelled else { return }
                await self?.expire(branch)
            }
            pending[branch] = PendingRequest(continuation: c, onProvisional: onProvisional, timeout: t)
            Task { await self.send(m) }
        }
    }

    private func expire(_ branch: String) {
        guard let p = pending.removeValue(forKey: branch) else { return }
        p.continuation?.resume(throwing: VoiceError.timeout)
    }

    private func via(branch: String = SIPIdentifiers.branch()) -> String {
        "SIP/2.0/\(transport.viaTransport) \(localHost);branch=\(branch);rport"
    }

    private var aorURI: String { "sip:\(config.credential.username)@\(config.credential.realm)" }

    private var contactURI: String {
        "sip:\(config.credential.username)@\(localHost);transport=\(transport.contactTransport)"
    }

    /// 요청에 대한 응답(RFC 3261 §8.2.6). Via·From·Call-ID·CSeq 를 복사하고 To 에 tag 를 붙인다.
    private func response(to req: SIPMessage, _ code: Int, _ reason: String, toTag: String?) -> SIPMessage {
        var h = SIPHeaders()
        for v in req.headers.lines("Via") { h.add("Via", v) }
        if let f = req.headers.first("From") { h.add("From", f) }
        if var to = req.headers.first("To").flatMap(SIPNameAddr.init(parsing:)) {
            if let toTag, to.param("tag") == nil { to.params.set("tag", toTag) }
            h.add("To", to.description)
        }
        if let c = req.callID { h.add("Call-ID", c) }
        if let cs = req.headers.first("CSeq") { h.add("CSeq", cs) }
        h.add("User-Agent", config.userAgent)
        return SIPMessage(startLine: .response(code: code, reason: reason), headers: h)
    }

    private func respond(_ req: SIPMessage, _ code: Int, _ reason: String, extra: [(String, String)] = []) async {
        var r = response(to: req, code, reason, toTag: dialogs[req.callID ?? ""]?.localTag ?? SIPIdentifiers.tag())
        for (k, v) in extra { r.headers.add(k, v) }
        await send(r)
    }

    /// 401/407 에 맞춰 Authorization 을 붙인다. 같은 challenge 를 다시 쓰면 nc 를 올린다.
    private func authorize(_ m: inout SIPMessage, from challengeResponse: SIPMessage) -> Bool {
        let header = challengeResponse.statusCode == 407 ? "Proxy-Authenticate" : "WWW-Authenticate"
        let authHeader = challengeResponse.statusCode == 407 ? "Proxy-Authorization" : "Authorization"
        // 인증 헤더 값 안에는 쉼표가 있다 — 줄 단위로 읽는다(values 는 쉼표로 나눈다).
        guard let raw = challengeResponse.headers.lines(header).first(where: { $0.lowercased().hasPrefix("digest") }),
              let ch = DigestChallenge(header: raw), ch.supported,
              // 자격의 realm 이 아닌 challenge 에는 답하지 않는다. SIP 서버는 요청 호스트 = 회선 realm 으로만 묻는다.
              ch.realm.caseInsensitiveCompare(config.credential.realm) == .orderedSame,
              let method = m.method, let uri = m.requestURI
        else { return false }
        let count: UInt32 = (authCache?.challenge.nonce == ch.nonce) ? (authCache!.count + 1) : 1
        let value = DigestAuth.authorization(
            challenge: ch,
            credentials: DigestCredentials(username: config.credential.username, password: config.credential.password),
            method: method, uri: uri, nonceCount: count
        )
        m.headers.set(authHeader, value)
        authCache = (ch, authHeader, count)
        return true
    }

    // MARK: 등록

    /// REGISTER. push 가 있으면 RFC 8599 파라미터를 Contact 에 싣는다. expires=0 이면 pn-prid 없이 등록을 해제한다.
    func register(push: VoicePushBinding?) async throws -> VoiceRegistrationState {
        self.push = push
        events?.yield(.registration(.registering))
        let state = try await sendRegister(expires: config.registerExpires)
        events?.yield(.registration(state))
        return state
    }

    func unregister() async {
        registerRefresh?.cancel()
        _ = try? await sendRegister(expires: 0)
        events?.yield(.registration(.unregistered))
    }

    private func registerContact(expires: Int) -> String {
        var uri = contactURI
        if let push, expires > 0 {
            uri += ";pn-provider=\(push.provider.rawValue);pn-param=\(push.param);pn-prid=\(push.token)"
        } else if let push {
            uri += ";pn-provider=\(push.provider.rawValue);pn-param=\(push.param)"
        }
        return "<\(uri)>;+sip.instance=\"<urn:uuid:\(config.instanceID.uuidString.lowercased())>\";reg-id=1;expires=\(expires)"
    }

    private func buildRegister(expires: Int) -> SIPMessage {
        registerCSeq += 1
        var h = SIPHeaders()
        h.add("Via", via())
        h.add("Max-Forwards", "70")
        h.add("From", "<\(aorURI)>;tag=\(SIPIdentifiers.tag())")
        h.add("To", "<\(aorURI)>")
        h.add("Call-ID", registerCallID)
        h.add("CSeq", "\(registerCSeq) REGISTER")
        h.add("Contact", registerContact(expires: expires))
        h.add("Expires", "\(expires)")
        h.add("Allow", Self.allow)
        h.add("User-Agent", config.userAgent)
        return SIPMessage(startLine: .request(method: "REGISTER", uri: "sip:\(config.credential.realm)"), headers: h)
    }

    private func sendRegister(expires: Int) async throws -> VoiceRegistrationState {
        var req = buildRegister(expires: expires)
        var resp = try await request(req)
        var attempts = 0
        while resp.statusCode == 401 || resp.statusCode == 407 {
            attempts += 1
            // 같은 nonce 로 또 401 이면 비밀번호가 틀린 것이다(stale 은 예외).
            let challenge = resp.headers.lines(resp.statusCode == 407 ? "Proxy-Authenticate" : "WWW-Authenticate").first.flatMap(DigestChallenge.init(header:))
            if attempts > 2 || (attempts > 1 && challenge?.stale != true && challenge?.nonce == authCache?.challenge.nonce) {
                throw VoiceError.authenticationFailed
            }
            req = buildRegister(expires: expires)
            guard authorize(&req, from: resp) else { throw VoiceError.authenticationFailed }
            resp = try await request(req)
        }
        guard let code = resp.statusCode, (200..<300).contains(code) else {
            let code = resp.statusCode ?? 0
            let reason: String = { if case let .response(_, r) = resp.startLine { return r }; return "" }()
            throw VoiceError.rejected(code: code, reason: reason)
        }
        if expires == 0 { return .unregistered }
        let granted = grantedExpires(resp) ?? expires
        let pushOK = resp.headers.values("Feature-Caps").contains { $0.contains("+sip.pns") }
        scheduleRefresh(after: granted)
        return .registered(expires: TimeInterval(granted), pushSupported: pushOK)
    }

    /// 200 OK 의 Contact 중 우리 것의 expires(RFC 3261 §10.2.4), 없으면 Expires 헤더.
    private func grantedExpires(_ resp: SIPMessage) -> Int? {
        for c in resp.headers.values("Contact") {
            guard let na = SIPNameAddr(parsing: c), let uri = SIPURI(parsing: na.uri) else { continue }
            if uri.host.lowercased() == localHost || na.param("+sip.instance")?.contains(config.instanceID.uuidString.lowercased()) == true {
                if let e = na.param("expires").flatMap(Int.init) { return e }
            }
        }
        return resp.headers.first("Expires").flatMap(Int.init)
    }

    /// 연결이 살아 있는 동안 만료 전에 갱신한다(엣지가 줄여 준 값이 있으면 그 값 기준).
    private func scheduleRefresh(after granted: Int) {
        registerRefresh?.cancel()
        let delay = max(30, Double(granted) - min(Double(granted) * 0.15, 300))
        registerRefresh = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            let push = await self.push
            _ = try? await self.register(push: push)
        }
    }

    // MARK: 착신(UAS)

    private func handleNewInvite(_ req: SIPMessage, callID: String) async {
        if let existing = invites[callID] {
            // 같은 INVITE 재전송 — 마지막 응답을 다시 보낸다.
            if let last = existing.lastResponse { await send(last) }
            return
        }
        let inv = ServerInvite(request: req, localTag: SIPIdentifiers.tag())
        invites[callID] = inv
        var ringing = response(to: req, 180, "Ringing", toTag: inv.localTag)
        addDialogHeaders(&ringing, request: req)
        inv.lastResponse = ringing
        await send(ringing)
        let from = req.headers.first("From").flatMap(SIPNameAddr.init(parsing:)).flatMap { SIPURI(parsing: $0.uri)?.user }
        let to = req.headers.first("To").flatMap(SIPNameAddr.init(parsing:)).flatMap { SIPURI(parsing: $0.uri)?.user }
        events?.yield(.incomingInvite(callID: callID, from: from, to: to))
    }

    /// 다이얼로그를 만드는 응답(18x·2xx)에는 Record-Route 를 그대로 돌려주고 Contact 를 싣는다(RFC 3261 §12.1.1).
    private func addDialogHeaders(_ r: inout SIPMessage, request req: SIPMessage) {
        for rr in req.headers.lines("Record-Route") { r.headers.add("Record-Route", rr) }
        r.headers.add("Contact", "<\(contactURI)>")
        r.headers.add("Allow", Self.allow)
    }

    func inviteOffer(callID: String) -> String? { invites[callID]?.request.body }

    func hasInvite(callID: String) -> Bool { invites[callID] != nil }

    /// 받기: answer SDP 로 200 OK. ACK 가 올 때까지 T1 부터 두 배로(T2 상한) 다시 보낸다. 64·T1 안에 안 오면 BYE.
    func acceptInvite(callID: String, answerSDP: String) async throws {
        guard let inv = invites[callID], !inv.answered else { throw VoiceError.invalidState("no pending invite") }
        inv.answered = true
        var ok = response(to: inv.request, 200, "OK", toTag: inv.localTag)
        addDialogHeaders(&ok, request: inv.request)
        ok.headers.add("Content-Type", "application/sdp")
        ok.body = answerSDP
        inv.lastResponse = ok

        let req = inv.request
        let remoteTarget = req.headers.first("Contact").flatMap(SIPNameAddr.init(parsing:))?.uri ?? (req.headers.first("From").flatMap(SIPNameAddr.init(parsing:))?.uri ?? "")
        dialogs[callID] = Dialog(
            callID: callID,
            localTag: inv.localTag,
            remoteTag: req.fromTag ?? "",
            localURI: req.headers.first("To").flatMap(SIPNameAddr.init(parsing:))?.uri ?? aorURI,
            remoteURI: req.headers.first("From").flatMap(SIPNameAddr.init(parsing:))?.uri ?? "",
            remoteTarget: remoteTarget,
            routeSet: req.headers.values("Record-Route"),
            localCSeq: UInt32.random(in: 1...10_000),
            confirmed: false,
            localSDP: answerSDP
        )
        await send(ok)
        inv.retransmit = Task { [weak self, t1 = config.t1, t2 = config.t2] in
            var interval = t1
            var elapsed: TimeInterval = 0
            while elapsed < 64 * t1 {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                elapsed += interval
                interval = min(interval * 2, t2)
                await self?.resend200(callID: callID)
            }
            await self?.ackTimeout(callID: callID)
        }
    }

    private func resend200(callID: String) async {
        guard let inv = invites[callID], let last = inv.lastResponse else { return }
        await send(last)
    }

    private func ackTimeout(callID: String) async {
        guard invites[callID] != nil else { return }
        invites[callID] = nil
        _ = try? await sendBye(callID: callID)
        events?.yield(.callEnded(callID: callID, reason: .failed(.timeout)))
    }

    /// 거절(603 Decline 등). 이 레그만 끝난다 — 다른 기기는 계속 울린다.
    func rejectInvite(callID: String, code: Int = 603, reason: String = "Decline") async {
        guard let inv = invites[callID], !inv.answered else { return }
        invites[callID] = nil // 200 OK 후 ACK 대기 중인 상태를 유지한다.
        let r = response(to: inv.request, code, reason, toTag: inv.localTag)
        await send(r)
        events?.yield(.inviteEnded(callID: callID, reason: .declined))
    }

    private func handleAck(_ req: SIPMessage, callID: String) {
        guard let inv = invites[callID] else { return }
        // non-2xx 의 ACK 는 흡수한다. 2xx 의 ACK 면 다이얼로그 성립.
        inv.retransmit?.cancel()
        invites[callID] = nil
        if inv.answered, dialogs[callID] != nil {
            dialogs[callID]?.confirmed = true
            events?.yield(.callConnected(callID: callID))
        }
    }

    private func handleCancel(_ req: SIPMessage, callID: String) async {
        // CANCEL 은 그 자체로 200, 대상 INVITE 는 487(RFC 3261 §9.2). 이미 받았으면 CANCEL 만 200.
        await send(response(to: req, 200, "OK", toTag: nil))
        guard let inv = invites[callID], inv.request.topViaBranch == req.topViaBranch, !inv.answered else { return }
        invites[callID] = nil
        let r = response(to: inv.request, 487, "Request Terminated", toTag: inv.localTag)
        await send(r)
        events?.yield(.inviteEnded(callID: callID, reason: Self.cancelReason(req)))
    }

    /// RFC 3326 Reason: `SIP;cause=200` = 다른 곳에서 받음.
    static func cancelReason(_ req: SIPMessage) -> VoiceCallEndReason {
        for r in req.headers.values("Reason") {
            let lower = r.lowercased().replacingOccurrences(of: " ", with: "")
            if lower.hasPrefix("sip;") && lower.contains("cause=200") { return .answeredElsewhere }
            if lower.contains("callcompletedelsewhere") { return .answeredElsewhere }
        }
        return .callerCancelled
    }

    private func handleReInvite(_ req: SIPMessage, callID: String) async {
        guard let d = dialogs[callID] else {
            await respond(req, 481, "Call/Transaction Does Not Exist")
            return
        }
        // 미디어 재협상은 아직 하지 않는다 — 지금 SDP 로 답한다(세션 타이머 갱신·hold 해제 등).
        var ok = response(to: req, 200, "OK", toTag: d.localTag)
        addDialogHeaders(&ok, request: req)
        ok.headers.add("Content-Type", "application/sdp")
        ok.body = d.localSDP
        await send(ok)
    }

    private func handleBye(_ req: SIPMessage, callID: String) async {
        guard dialogs[callID] != nil else {
            await respond(req, 481, "Call/Transaction Does Not Exist")
            return
        }
        dialogs[callID] = nil
        invites[callID]?.retransmit?.cancel()
        invites[callID] = nil
        await respond(req, 200, "OK")
        events?.yield(.callEnded(callID: callID, reason: .remoteHangup))
    }

    // MARK: 다이얼로그 안 요청

    private func inDialogRequest(_ method: String, dialog d: inout Dialog) -> SIPMessage {
        d.localCSeq += 1
        var h = SIPHeaders()
        h.add("Via", via())
        h.add("Max-Forwards", "70")
        // 루즈 라우팅만 가정한다(엣지 Record-Route 는 ;lr). Request-URI = 상대 Contact.
        for r in d.routeSet { h.add("Route", r) }
        h.add("From", "<\(d.localURI)>;tag=\(d.localTag)")
        h.add("To", "<\(d.remoteURI)>;tag=\(d.remoteTag)")
        h.add("Call-ID", d.callID)
        h.add("CSeq", "\(d.localCSeq) \(method)")
        h.add("User-Agent", config.userAgent)
        return SIPMessage(startLine: .request(method: method, uri: d.remoteTarget), headers: h)
    }

    @discardableResult
    func sendBye(callID: String) async throws -> SIPMessage? {
        guard var d = dialogs.removeValue(forKey: callID) else { return nil }
        var bye = inDialogRequest("BYE", dialog: &d)
        var resp = try await request(bye)
        if resp.statusCode == 401 || resp.statusCode == 407 {
            if authorize(&bye, from: resp) {
                bye.headers.set("Via", via())
                d.localCSeq += 1
                bye.headers.set("CSeq", "\(d.localCSeq) BYE")
                resp = try await request(bye)
            }
        }
        return resp
    }

    /// 이쪽에서 끊기. 받기 전 착신이면 거절, 발신 중이면 CANCEL, 통화 중이면 BYE.
    func hangup(callID: String) async {
        if let inv = invites[callID], !inv.answered {
            await rejectInvite(callID: callID)
            return
        }
        if outgoing[callID] != nil {
            await cancelOutgoing(callID: callID)
            return
        }
        // 아직 INVITE 를 보내지 않은 발신(오퍼를 만드는 중) — 곧 올 INVITE 를 막는다.
        if dialogs[callID] == nil, invites[callID] == nil { abandonedOutgoing.insert(callID) }
        invites[callID]?.retransmit?.cancel()
        invites[callID] = nil
        _ = try? await sendBye(callID: callID)
        events?.yield(.callEnded(callID: callID, reason: .localHangup))
    }

    // MARK: 발신(UAC)

    /// INVITE 를 보내고 2xx 까지 기다린다. 401/407 은 한 번 인증해 다시 보낸다. 2xx 면 ACK 하고 answer SDP 를 돌려준다.
    /// 발신. 1xx(180 이상)마다 `onProvisional(상태 코드, SDP 본문 또는 nil)` — 183 + SDP 는 받기 전 소리(RFC 3960 early media)다.
    /// 돌려주는 값은 2xx 의 SDP(본문이 없으면 빈 문자열 — 호출부가 받기 전 SDP 를 최종 answer 로 쓴다).
    func invite(to destination: String, callerID: String, offerSDP: String, callID: String, onProvisional: @escaping @Sendable (Int, String?) -> Void) async throws -> String {
        let target = "sip:\(destination)@\(config.credential.realm)"
        let from = "<sip:\(callerID)@\(config.credential.realm)>;tag=\(SIPIdentifiers.tag())"
        var cseq: UInt32 = 1
        func build() -> SIPMessage {
            var h = SIPHeaders()
            h.add("Via", via())
            h.add("Max-Forwards", "70")
            h.add("From", from)
            h.add("To", "<\(target)>")
            h.add("Call-ID", callID)
            h.add("CSeq", "\(cseq) INVITE")
            h.add("Contact", "<\(contactURI)>")
            h.add("Allow", Self.allow)
            h.add("Content-Type", "application/sdp")
            h.add("User-Agent", config.userAgent)
            return SIPMessage(startLine: .request(method: "INVITE", uri: target), headers: h, body: offerSDP)
        }
        if abandonedOutgoing.remove(callID) != nil { throw VoiceError.rejected(code: 487, reason: "Request Terminated") }
        var req = build()
        var authed = false
        while true {
            let ci = ClientInvite(request: req)
            outgoing[callID] = ci
            let resp: SIPMessage
            do {
                resp = try await request(req, onProvisional: { r in
                    let code = r.statusCode ?? 0
                    guard code >= 180 else { return }
                    let isSDP = (r.headers.first("Content-Type") ?? "").lowercased().hasPrefix("application/sdp")
                    onProvisional(code, isSDP && !r.body.isEmpty ? r.body : nil)
                })
            } catch {
                outgoing[callID] = nil
                throw error
            }
            let code = resp.statusCode ?? 0
            if code >= 300 {
                await ackNon2xx(req, resp)
                if (code == 401 || code == 407) && !authed && !ci.cancelled {
                    cseq += 1
                    req = build()
                    guard authorize(&req, from: resp) else { outgoing[callID] = nil; throw VoiceError.authenticationFailed }
                    authed = true
                    continue
                }
                outgoing[callID] = nil
                if ci.cancelled { throw VoiceError.rejected(code: 487, reason: "Request Terminated") }
                let reason: String = { if case let .response(_, r) = resp.startLine { return r }; return "" }()
                throw VoiceError.rejected(code: code, reason: reason)
            }
            // 2xx — 다이얼로그 성립. CANCEL 과 엇갈린 2xx 면 ACK 하고 바로 BYE 로 닫는다(RFC 3261 §9.1).
            outgoing[callID] = nil
            let crossedCancel = ci.cancelled
            let remoteTag = resp.toTag ?? ""
            var d = Dialog(
                callID: callID,
                localTag: req.fromTag ?? "",
                remoteTag: remoteTag,
                localURI: "sip:\(callerID)@\(config.credential.realm)",
                remoteURI: target,
                remoteTarget: resp.headers.first("Contact").flatMap(SIPNameAddr.init(parsing:))?.uri ?? target,
                routeSet: resp.headers.values("Record-Route").reversed(),
                localCSeq: cseq,
                confirmed: true,
                localSDP: offerSDP
            )
            d.ackCSeq = cseq
            dialogs[callID] = d
            await sendAck2xx(d)
            if crossedCancel {
                _ = try? await sendBye(callID: callID)
                throw VoiceError.rejected(code: 487, reason: "Request Terminated")
            }
            events?.yield(.callConnected(callID: callID))
            return resp.body
        }
    }

    /// non-2xx 최종 응답의 ACK 는 INVITE 와 같은 branch, 응답의 To 를 쓴다(RFC 3261 §17.1.1.3).
    private func ackNon2xx(_ inv: SIPMessage, _ resp: SIPMessage) async {
        var h = SIPHeaders()
        if let v = inv.headers.lines("Via").first { h.add("Via", v) }
        h.add("Max-Forwards", "70")
        for r in inv.headers.lines("Route") { h.add("Route", r) }
        if let f = inv.headers.first("From") { h.add("From", f) }
        if let t = resp.headers.first("To") { h.add("To", t) }
        if let c = inv.callID { h.add("Call-ID", c) }
        if let n = inv.cseq?.number { h.add("CSeq", "\(n) ACK") }
        await send(SIPMessage(startLine: .request(method: "ACK", uri: inv.requestURI ?? ""), headers: h))
    }

    /// 2xx 의 ACK 는 새 트랜잭션이고 다이얼로그 경로로 간다(RFC 3261 §13.2.2.4).
    private func sendAck2xx(_ d: Dialog) async {
        var h = SIPHeaders()
        h.add("Via", via())
        h.add("Max-Forwards", "70")
        for r in d.routeSet { h.add("Route", r) }
        h.add("From", "<\(d.localURI)>;tag=\(d.localTag)")
        h.add("To", "<\(d.remoteURI)>;tag=\(d.remoteTag)")
        h.add("Call-ID", d.callID)
        h.add("CSeq", "\(d.ackCSeq) ACK")
        await send(SIPMessage(startLine: .request(method: "ACK", uri: d.remoteTarget), headers: h))
    }

    private func handleLate2xx(_ r: SIPMessage, callID: String) async {
        let tag = r.toTag ?? ""
        if let d = dialogs[callID], d.remoteTag == tag {
            await sendAck2xx(d) // 2xx 재전송
            return
        }
        // 포킹된 두 번째 2xx: 그 다이얼로그를 ACK 하고 바로 BYE 로 닫는다.
        guard let base = dialogs[callID] else { return }
        var extra = base
        extra.remoteTag = tag
        extra.remoteTarget = r.headers.first("Contact").flatMap(SIPNameAddr.init(parsing:))?.uri ?? base.remoteTarget
        extra.routeSet = r.headers.values("Record-Route").reversed()
        extra.ackCSeq = r.cseq?.number ?? base.ackCSeq
        extra.localCSeq = extra.ackCSeq
        await sendAck2xx(extra)
        let bye = inDialogRequest("BYE", dialog: &extra)
        await send(bye)
    }

    /// 발신 취소: 최종 응답 전이면 CANCEL(INVITE 와 같은 branch). INVITE 는 487 로 끝난다.
    func cancelOutgoing(callID: String) async {
        guard let ci = outgoing[callID], !ci.cancelled else { return }
        ci.cancelled = true
        let inv = ci.request
        var h = SIPHeaders()
        if let v = inv.headers.lines("Via").first { h.add("Via", v) }
        h.add("Max-Forwards", "70")
        for r in inv.headers.lines("Route") { h.add("Route", r) }
        if let f = inv.headers.first("From") { h.add("From", f) }
        if let t = inv.headers.first("To") { h.add("To", t) }
        h.add("Call-ID", callID)
        if let n = inv.cseq?.number { h.add("CSeq", "\(n) CANCEL") }
        // CANCEL 의 응답은 같은 branch 로 온다 — INVITE 트랜잭션 짝짓기와 겹치지 않게 응답을 기다리지 않는다.
        await send(SIPMessage(startLine: .request(method: "CANCEL", uri: inv.requestURI ?? ""), headers: h))
    }
}

// MARK: - 상태

struct PendingRequest {
    var continuation: CheckedContinuation<SIPMessage, Error>?
    var onProvisional: (@Sendable (SIPMessage) -> Void)?
    var timeout: Task<Void, Never>?
}

final class ServerInvite: @unchecked Sendable {
    let request: SIPMessage
    let localTag: String
    var answered = false
    var lastResponse: SIPMessage?
    var retransmit: Task<Void, Never>?

    init(request: SIPMessage, localTag: String) {
        self.request = request
        self.localTag = localTag
    }
}

final class ClientInvite: @unchecked Sendable {
    let request: SIPMessage
    var cancelled = false
    init(request: SIPMessage) { self.request = request }
}

struct Dialog: Sendable {
    var callID: String
    var localTag: String
    var remoteTag: String
    var localURI: String
    var remoteURI: String
    var remoteTarget: String
    var routeSet: [String]
    var localCSeq: UInt32
    var confirmed: Bool
    var localSDP: String
    var ackCSeq: UInt32 = 0
}
