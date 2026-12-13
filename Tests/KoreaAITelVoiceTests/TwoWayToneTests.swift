#if os(iOS) && targetEnvironment(simulator)
import AudioToolbox
import XCTest
@preconcurrency import WebRTC
@testable import KoreaAITelVoice

private func toneSamples(start: Int, count: Int, frequency: Double) -> [Int16] {
    let radiansPerSample: Double = 2.0 * Double.pi * frequency / 48_000.0
    return (start..<(start + count)).map { index -> Int16 in
        let sample: Double = 9_000.0 * sin(radiansPerSample * Double(index))
        return Int16(sample)
    }
}

/// The only input is generated PCM. Both playout sinks are memory buffers, so the test never opens a microphone or speaker.
final class ToneDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
    let deviceInputSampleRate = 48_000.0
    let deviceOutputSampleRate = 48_000.0
    let inputIOBufferDuration = 0.01
    let outputIOBufferDuration = 0.01
    let inputNumberOfChannels = 1
    let outputNumberOfChannels = 1
    let inputLatency = 0.0
    let outputLatency = 0.0

    private let frequency: Double
    private let lock = NSLock()
    private var delegate: RTCAudioDeviceDelegate?
    private var playing = false
    private var recording = false
    private var output = [Int16]()
    private var frameErrors = 0
    private var worker: Thread?

    init(_ frequency: Double) { self.frequency = frequency }

    func makeSession() throws -> WebRTCMediaSession {
        let factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: nil, audioDevice: self)
        return try XCTUnwrap(WebRTCMediaSession(factory: factory, iceServers: [], gatheringTimeout: 2))
    }

    var isInitialized: Bool { lock.withLock { delegate != nil } }
    var isPlayoutInitialized: Bool { isInitialized }
    var isRecordingInitialized: Bool { isInitialized }
    var isPlaying: Bool { lock.withLock { playing } }
    var isRecording: Bool { lock.withLock { recording } }

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        let thread = Thread { [weak self] in self?.pump() }
        lock.withLock {
            self.delegate = delegate
            worker = thread
        }
        thread.start()
        return true
    }

    func initializePlayout() -> Bool { true }
    func initializeRecording() -> Bool { true }
    func startPlayout() -> Bool { lock.withLock { playing = true }; return true }
    func stopPlayout() -> Bool { lock.withLock { playing = false }; return true }
    func startRecording() -> Bool { lock.withLock { recording = true }; return true }
    func stopRecording() -> Bool { lock.withLock { recording = false }; return true }

    func terminateDevice() -> Bool {
        lock.withLock {
            playing = false
            recording = false
            worker?.cancel()
            worker = nil
            delegate = nil
        }
        return true
    }

    func snapshot() -> (samples: [Int16], errors: Int) { lock.withLock { (output, frameErrors) } }

    // WebRTC requires callbacks on a consistent thread. Generate one 10 ms frame per tick.
    private func pump() {
        var start = 0
        var deadline = ProcessInfo.processInfo.systemUptime
        while !Thread.current.isCancelled {
            autoreleasepool {
                lock.lock()
                defer { lock.unlock() }
                guard let delegate else { return }
                var stamp = AudioTimeStamp()
                stamp.mSampleTime = Double(start)
                stamp.mFlags = .sampleTimeValid
                var flags = AudioUnitRenderActionFlags()
                if playing {
                    var pcm = [Int16](repeating: 0, count: 480)
                    let result = pcm.withUnsafeMutableBytes { bytes in
                        var list = Self.buffer(bytes)
                        return delegate.getPlayoutData(&flags, &stamp, 0, 480, &list)
                    }
                    if result != noErr { frameErrors += 1 }
                    output.append(contentsOf: pcm)
                }
                if recording {
                    var pcm = toneSamples(start: start, count: 480, frequency: frequency)
                    flags = []
                    let result = pcm.withUnsafeMutableBytes { bytes in
                        var list = Self.buffer(bytes)
                        return delegate.deliverRecordedData(&flags, &stamp, 1, 480, &list, nil, nil)
                    }
                    if result != noErr { frameErrors += 1 }
                }
                start += 480
            }
            deadline += 0.01
            Thread.sleep(forTimeInterval: max(0, deadline - ProcessInfo.processInfo.systemUptime))
        }
    }

    private static func buffer(_ bytes: UnsafeMutableRawBufferPointer) -> AudioBufferList {
        let data = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        return AudioBufferList(mNumberBuffers: 1, mBuffers: data)
    }
}

final class TwoWayToneTests: XCTestCase {
    // Test each direction separately. Detect the peer's tone, not our own, comfort noise or silence.
    private func detectedWindows(_ samples: [Int16], peer: Double, local: Double) -> Int {
        let size = 4_800
        var detected = 0
        for index in stride(from: 0, through: samples.count - size, by: size) {
            let window = samples[index..<(index + size)]
            let power = window.reduce(0.0) { $0 + Double($1) * Double($1) }
            guard power > Double(size) * 100 * 100 else { continue }
            func fraction(_ hz: Double) -> Double {
                // Goertzel's algorithm for the energy of one frequency bin in this 100 ms frame.
                let coefficient = 2 * cos(2 * .pi * hz / 48_000)
                var x = 0.0, y = 0.0
                for sample in window {
                    let next = Double(sample) + coefficient * x - y
                    y = x
                    x = next
                }
                return 2 * (x*x + y*y - coefficient*x*y) / (Double(size) * power)
            }
            if fraction(peer) > 0.45 && fraction(local) < 0.1 { detected += 1 }
        }
        return detected
    }

    func testDetectorRejectsLocalToneAndSilence() {
        let silence = [Int16](repeating: 0, count: 4_800)
        let tone = toneSamples(start: 0, count: 4_800, frequency: 440.0)
        XCTAssertEqual(detectedWindows(silence, peer: 880, local: 440), 0)
        XCTAssertEqual(detectedWindows(tone, peer: 880, local: 440), 0)
        XCTAssertEqual(detectedWindows(tone, peer: 440, local: 880), 1)
    }

    func testBidirectionalAudioReachesOppositePlayout() async throws {
        RTCInitializeSSL()
        let left = ToneDevice(440), right = ToneDevice(880)
        let a = try left.makeSession(), b = try right.makeSession()
        defer { a.close(); b.close() }
        let offer = try await a.createOffer()
        let answer = try await b.createAnswer(offer: offer)
        try await a.setRemoteAnswer(answer)
        try await Task.sleep(nanoseconds: 3_000_000_000)
        for (session, device, peer, local) in [(a, left, 880.0, 440.0), (b, right, 440.0, 880.0)] {
            let stats = await session.mediaStats()
            let snapshot = device.snapshot()
            let hits = detectedWindows(snapshot.samples, peer: peer, local: local)
            print("Peer \(Int(peer)) Hz: sent \(stats.packetsSent), received \(stats.packetsReceived), matched \(hits)/\(snapshot.samples.count / 4_800) windows")
            XCTAssertEqual(stats.connection, .connected)
            XCTAssertGreaterThan(stats.packetsSent, 20)
            XCTAssertGreaterThan(stats.packetsReceived, 20)
            XCTAssertEqual(snapshot.errors, 0)
            XCTAssertGreaterThanOrEqual(hits, 10, "100 ms 창 10개 이상에서 상대편 음이 들려야 합니다.")
        }
    }
}
#endif
