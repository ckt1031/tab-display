import XCTest
@testable import TabDisplay

private final class SilentTransport: Transport {
    override func start() {}
}

final class SessionTests: XCTestCase {
    private func session() -> StreamSession {
        StreamSession(transport: SilentTransport(name: "test"),
                      config: SessionConfig(mode: .sharpest, streamScale: .native, refresh: 60,
                                            bitrate: 80_000_000, codecPreference: .h264,
                                            frameCapBytes: 160_000, idleRefinement: true, allowTouch: true))
    }

    func testFallback() throws {
        let panel = (w: 2560, h: 1600)
        var scale: StreamScale? = .native
        for expected in [(2560, 1600), (2560, 1440), (2304, 1440), (2048, 1280),
                         (1920, 1200), (1600, 1000), (1280, 800)] {
            let current = try XCTUnwrap(scale)
            XCTAssertTrue(current.size(for: panel) == expected)
            scale = scale?.fallback(for: panel)
        }
        XCTAssertNil(scale)
        XCTAssertNil(StreamScale.native.fallback(for: (2, 2)))
    }

    @MainActor
    func testDecoderRejection() async {
        let stream = session()
        var replies = 0
        stream.onScaleRejected = { scale, next in
            XCTAssertEqual(scale, .native)
            XCTAssertEqual(next, .heightOnly)
            replies += 1
        }
        func reject(_ id: UInt32, codec: UInt32 = 1, height: UInt32 = 1600) {
            var payload = Writer()
            payload.u32(codec)
            payload.u32(2560)
            payload.u32(height)
            payload.u32(id)
            stream.handle(Message(type: MsgType.configRejected, flags: 0, seq: 0, timestamp: 0,
                                  payload: payload.data, recvNs: 0))
        }
        reject(stream.sessionID &+ 1)
        reject(stream.sessionID, codec: 0)
        reject(stream.sessionID, height: 1440)
        reject(stream.sessionID)
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        XCTAssertEqual(replies, 1)
        stream.updateStreamScale(.eighty)
        reject(stream.sessionID)
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        XCTAssertEqual(replies, 1)
    }

    func testAllowTouchToggle() {
        let stream = session()
        XCTAssertTrue(stream.config.allowTouch)
        stream.updateAllowTouch(false)
        XCTAssertFalse(stream.config.allowTouch)
        stream.updateAllowTouch(true)
        XCTAssertTrue(stream.config.allowTouch)
    }

    @MainActor
    func testUnresponsiveTablet() async {
        let stream = session()
        defer { stream.stop(reason: "test finished") }
        do {
            try await stream.start()
            XCTFail("Started without a tablet")
        } catch {
            XCTAssertEqual(error.localizedDescription, "tablet app not responding")
        }
    }
}
