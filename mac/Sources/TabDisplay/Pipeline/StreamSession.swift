import Foundation
import CoreGraphics
import CoreVideo

struct SessionConfig {
    var mode: DisplayMode
    var streamScale: StreamScale
    var refresh: Int          // 120 or 60
    var bitrate: Int          // bits per second
    var codecPreference: CodecPreference
    var frameCapBytes: Int    // largest single frame; sized to transmit in ≤ 2 ms
    var idleRefinement: Bool
    var allowTouch: Bool = true   // touch from the tablet; the pen is always allowed
}

/// What the tablet told us about itself in HELLO.
struct Peer {
    var name = "Tablet"
    var panel = (w: 2560, h: 1600)
    var sizeMm = (w: 0, h: 0)
    var refresh = 60.0
    var codecMask: UInt8 = CodecMask.hevc | CodecMask.h264
    var appVersion = ""
    var protocolVersion: UInt32 = Proto.version
}

/// One connected tablet: virtual display → capture → encode → transport, plus input and stats.
///
/// Threads: capture callbacks (capture queue), encoder output (VideoToolbox), transport writer
/// and reader. Frames never queue: while the encoder or link is busy, only the newest captured
/// frame is kept (mailbox) and older ones are dropped before encoding, so the reference chain
/// stays intact.
final class StreamSession {
    let transport: Transport
    private(set) var config: SessionConfig
#if DEBUG
    let stats = Stats()
    let clock = ClockSync()
#endif
    let injector = InputInjector()
    var onEnded: ((String) -> Void)?
    let sessionID = UInt32.random(in: .min ... .max)
    var onScaleRejected: (@MainActor (StreamScale, StreamScale?) -> Void)?
    var onPanelChange: (@MainActor () -> Void)?
    var onPeer: ((String) -> Void)?

    private var display: VirtualDisplay?
    private let capture = Capture()
    private(set) var encoder: Encoder?
    private var pingTimer: DispatchSourceTimer?
    private var ended = false

    // Pipeline state, guarded by `lock`.
    private let lock = NSLock()
    private var inFlight = 0  // frames submitted to VideoToolbox, not yet output
    /// VideoToolbox waits on the capture's GPU fence before encoding; two frames in flight let
    /// that wait overlap the previous encode so the pipeline sustains 120 fps.
    private let maxInFlight = Int(debugEnvironment["TD_INFLIGHT"] ?? "") ?? 2
    /// Frames in the encoder plus video still queued or being written count against the same
    /// budget, so an encode can overlap the previous frame's transfer (e.g. a large refinement
    /// frame when motion resumes) while a slow link still never builds a queue.
    private var pipelineFull: Bool { inFlight + transport.videoQueued >= maxInFlight }
    private var mailbox: CapturedFrame?
    private var lastFrame: CapturedFrame?
    private var encoderGeneration = 0
    /// Virtual display refresh: the user's choice, capped at the tablet's (at least 60 Hz).
    private var displayRate: Double { min(Double(config.refresh), max(60, peer.refresh.rounded())) }
    private var captureSize = (w: 0, h: 0)
    private var forceKeyframe = true
    private var refinementsLeft = 0
    private var refineGeneration = 0
    private var videoSeq: UInt32 = 0
    private var ctrlSeq: UInt32 = 0
    private var displayID: CGDirectDisplayID = 0

    init(transport: Transport, config: SessionConfig) {
        self.transport = transport
        self.config = config
        injector.setTouchEnabled(config.allowTouch)
    }

    var displayBounds: CGRect { displayID == 0 ? .zero : CGDisplayBounds(displayID) }

    private var helloContinuation: CheckedContinuation<Void, Never>?
    private var peerSeen = false
    private let peerLock = NSLock()
    private var peerSeenOnce = false  // reader thread
    private var lastHelloReply: Int64 = 0  // reader thread
    private var _peer = Peer()
    var peer: Peer { peerLock.withLock { _peer } }

    @MainActor
    func start() async throws {
        transport.onMessage = { [weak self] in self?.handle($0) }
        transport.onVideoWritten = { [weak self] in self?.pump() }
        transport.onClose = { [weak self] reason in
            DispatchQueue.main.async { self?.stop(reason: reason, sendBye: false) }
        }
        transport.start()
        sendHello()  // the tablet answers with HELLO, and we send CONFIG then

        // Only bring up the virtual display once the tablet app is actually there, so retries
        // against a closed app don't make a display flicker in and out.
        // A cancelled task group would still wait for a suspended continuation.
        let timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            self?.helloContinuation?.resume()
            self?.helloContinuation = nil
        }
        if !peerSeen && !ended {
            await withCheckedContinuation { helloContinuation = $0 }
        }
        timeout.cancel()
        if !peerSeen && !ended {
            throw NSError(domain: "Session", code: 2, userInfo: [NSLocalizedDescriptionKey: "tablet app not responding"])
        }
        if ended { throw NSError(domain: "Session", code: 3, userInfo: [NSLocalizedDescriptionKey: "connection closed"]) }
#if DEBUG
        if let mb = debugEnvironment["TD_THROUGHPUT_MB"].flatMap(Int.init) { await throughputTest(mb) }

#endif
        let p = peer
        guard let vd = VirtualDisplay(name: p.name, panel: p.panel, sizeMm: p.sizeMm, mode: config.mode, refresh: displayRate) else {
            throw NSError(domain: "Session", code: 1, userInfo: [NSLocalizedDescriptionKey: "could not create the virtual display"])
        }
        display = vd
        displayID = vd.displayID
        let size = config.streamScale.size(for: p.panel)
        try installEncoder(for: size)

        let id = vd.displayID
        injector.displayBounds = { CGDisplayBounds(id) }
#if DEBUG
        injector.toLocalNs = { [clock] t in clock.valid ? t - clock.offset : nil }
#endif

        capture.onFrame = { [weak self] in self?.captured($0) }
        capture.onIdle = { [weak self] in self?.idle() }
        capture.onStop = { [weak self] err in DispatchQueue.main.async { self?.stop(reason: "capture stopped: \(err.localizedDescription)", sendBye: true) } }
        try await capture.start(displayID: vd.displayID, width: size.w, height: size.h, fps: config.refresh,
                                preservesAspectRatio: config.streamScale.preservesAspectRatio)
        guard !ended else { capture.stop(); return }
        startPings()
        streamReady = true
        applyPendingStreamChanges()
    }

    /// Replaces the encoder (start-up, resize or codec switch). Output from a replaced encoder is ignored.
    @MainActor
    private func installEncoder(for panel: (w: Int, h: Int)) throws {
        let codec = config.codecPreference.resolve(for: peer)
        let enc = try Encoder(codec: codec, width: panel.w, height: panel.h, fps: config.refresh, bitrate: config.bitrate,
                              lowLatencyRC: codec == .h264 && debugEnvironment["TD_LLRC"] != "0")
        enc.setFrameCap(config.frameCapBytes)
        let old: Encoder? = lock.withLock {
            encoderGeneration += 1
            let gen = encoderGeneration
            enc.onOutput = { [weak self] in self?.encoded($0, generation: gen) }
            let old = encoder
            encoder = enc
            captureSize = panel
            inFlight = 0
            mailbox = nil
            lastFrame = nil
            forceKeyframe = true
            return old
        }
        old?.invalidate()
    }

    private var pendingResize: (w: Int, h: Int, mm: (w: Int, h: Int))?
    private var reconfiguring = false

    private var streamReady = false
    private var pendingRefresh: Int?
    private var pendingScale: StreamScale?
    private var pendingCodec: CodecPreference?

    @MainActor
    func updateCodec(_ preference: CodecPreference) {
        pendingCodec = preference
        applyPendingStreamChanges()
    }

    @MainActor
    func updateStreamScale(_ scale: StreamScale) {
        pendingScale = scale
        applyPendingStreamChanges()
    }

    @MainActor
    private func applyPendingStreamChanges() {
        guard streamReady, !reconfiguring, !ended, pendingResize != nil || pendingScale != nil || pendingCodec != nil || pendingRefresh != nil else { return }
        Task { @MainActor in
            guard !reconfiguring, !ended, let display else { return }
            let p = peer
            let panel = pendingResize.map { (w: $0.w & ~1, h: $0.h & ~1) } ?? p.panel
            let mm = pendingResize?.mm ?? p.sizeMm
            let scale = pendingScale ?? config.streamScale
            let preference = pendingCodec ?? config.codecPreference
            let refresh = pendingRefresh ?? config.refresh
            let rateChanged = refresh != config.refresh
            pendingRefresh = nil
            pendingCodec = nil
            pendingResize = nil
            pendingScale = nil
            let codecChanged = preference.resolve(for: p) != config.codecPreference.resolve(for: p)
            let sizeChanged = panel != p.panel || scale != config.streamScale
            peerLock.withLock {
                _peer.panel = panel
                _peer.sizeMm = mm
                config.refresh = refresh
                config.streamScale = scale
                config.codecPreference = preference
            }
            guard sizeChanged || codecChanged || rateChanged else { return }
            reconfiguring = true
            defer {
                reconfiguring = false
                applyPendingStreamChanges()
            }
            let size = scale.size(for: panel)
            capture.stop()
            do {
                try installEncoder(for: size)
                if panel != p.panel {
                    Log.info("tablet video area changed to \(panel.w)×\(panel.h)")
                    onPanelChange?()
                    display.reshape(panel: panel, mode: config.mode, refresh: displayRate)
                } else if rateChanged {
                    display.apply(mode: config.mode, refresh: displayRate)
                }
                sendConfig()
                try await capture.start(displayID: display.displayID, width: size.w, height: size.h, fps: config.refresh,
                                        preservesAspectRatio: scale.preservesAspectRatio)
                if ended { capture.stop() }
            } catch {
                stop(reason: "stream change failed: \(error.localizedDescription)")
            }
        }
    }

#if DEBUG
    /// Link probe: pushes `mb` × 1 MiB NOP messages and logs the sustained link rate.
    @MainActor
    private func throughputTest(_ mb: Int) async {
        let chunk = Wire.message(type: MsgType.nop, seq: 0, payload: Data(count: 1 << 20))
        try? await Task.sleep(nanoseconds: 500_000_000)
        let b0 = transport.bytesWritten, t0 = nowNs()
        for _ in 0..<mb { transport.send(chunk) }
        while transport.bytesWritten - b0 < UInt64(mb) * UInt64(chunk.count) && nowNs() - t0 < 20_000_000_000 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let secs = Double(nowNs() - t0) / 1e9
        Log.info(String(format: "throughput: %d MiB in %.2f s = %.0f MB/s (%.0f Mbps)", mb, secs, Double(transport.bytesWritten - b0) / secs / 1e6, Double(transport.bytesWritten - b0) * 8 / secs / 1e6))
    }

#endif
    @MainActor
    func stop(reason: String, sendBye: Bool = true) {
        guard !ended else { return }
        ended = true
        Log.info("session ending: \(reason)")
        helloContinuation?.resume()
        helloContinuation = nil
        pingTimer?.cancel()
        capture.stop()
        lock.lock()
        mailbox = nil
        lastFrame = nil
        lock.unlock()
        encoder?.invalidate()
        if sendBye {
            var w = Writer(); w.u32(UInt32(ByeReason.normal))
            transport.close(finalMessage: control(MsgType.bye, w.data))
        } else {
            transport.close()
        }
        display = nil  // removes the virtual display
        displayID = 0
        onEnded?(reason)
    }

    @MainActor
    func update(mode: DisplayMode, refresh: Int) {
        if mode != config.mode {
            config.mode = mode
            display?.apply(mode: mode, refresh: displayRate)
        }
        if refresh != (pendingRefresh ?? config.refresh) {
            pendingRefresh = refresh
            applyPendingStreamChanges()
        }
    }

    func updateIdleRefinement(_ enabled: Bool) {
        lock.withLock { config.idleRefinement = enabled }
    }

    func updateAllowTouch(_ enabled: Bool) {
        lock.withLock { config.allowTouch = enabled }
        injector.setTouchEnabled(enabled)
    }

    func updateBitrate(_ bps: Int) {
        config.bitrate = bps
        encoder?.setBitrate(bps)
    }

    // MARK: control messages

    private func control(_ type: UInt8, _ payload: Data, flags: UInt8 = 0) -> Data {
        lock.lock(); let s = ctrlSeq; ctrlSeq &+= 1; lock.unlock()
        return Wire.message(type: type, flags: flags, seq: s, payload: payload)
    }

    private func sendHello(reply: Bool = false) {
        var w = Writer()
        w.u32(Proto.version); w.u32(0); w.u32(0); w.f32(peerLock.withLock { Float(config.refresh) })
        w.u32(UInt32(CodecMask.hevc | CodecMask.h264)); w.u32(0)
        let name = Data((Host.current().localizedName ?? "Mac").utf8.prefix(200))
        w.u16(UInt16(name.count)); w.bytes(name)
        w.u32(0); w.u32(0)  // physical size: n/a for the Mac
        let version = Data(AppInfo.version.utf8)
        w.u16(UInt16(version.count)); w.bytes(version)
        transport.send(control(MsgType.hello, w.data, flags: reply ? HelloMsgFlag.reply : 0))
    }

    private func sendConfig() {
        var w = Writer()
        let (size, codec, refresh) = peerLock.withLock {
            (config.streamScale.size(for: _peer.panel), config.codecPreference.resolve(for: _peer), config.refresh)
        }
        w.u32(UInt32(codec.rawValue)); w.u32(UInt32(size.w)); w.u32(UInt32(size.h))
        w.u32(UInt32(refresh)); w.u32(Capture.fullRange ? 1 : 0); w.u32(sessionID)
        transport.send(control(MsgType.config, w.data))
    }

    private func startPings() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        var quick = 8
        t.setEventHandler { [weak self] in
            guard let self else { return }
            var w = Writer(); let t1 = nowNs(); w.i64(t1)
            self.transport.send(self.control(MsgType.ping, w.data))
            if quick > 0 { quick -= 1; if quick == 0 { t.schedule(deadline: .now() + 2, repeating: 2) } }
        }
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.resume()
        pingTimer = t
    }

    func handle(_ m: Message) {
        switch m.type {
        case MsgType.pen:
            injector.handlePen(m.payload)
        case MsgType.touch:
            injector.handleTouch(m.payload)
#if DEBUG
        case MsgType.frameStats:
            var r = Reader(m.payload)
            let seq = r.u32(), recv = r.i64(), decoded = r.i64(), rendered = r.i64()
            stats.frameStats(seq: seq, recv: recv, decoded: decoded, rendered: rendered, offset: clock.valid ? clock.offset : nil)
#endif
        case MsgType.ping:
            var r = Reader(m.payload)
            var w = Writer(); w.i64(r.i64()); w.i64(m.recvNs); w.i64(nowNs())
            transport.send(control(MsgType.pong, w.data))
#if DEBUG
        case MsgType.pong:
            var r = Reader(m.payload)
            clock.add(t1: r.i64(), t2: r.i64(), t3: r.i64(), t4: m.recvNs)
        case MsgType.decoderStatus:
            let status = String(decoding: m.payload.prefix(512), as: UTF8.self)
            Log.info("tablet decoder: \(status.components(separatedBy: .newlines).joined(separator: " "))")
#endif
        case MsgType.configRejected:
            guard m.payload.count == 16 else { return }
            var r = Reader(m.payload)
            let codec = r.u32(), width = Int(r.u32()), height = Int(r.u32())
            guard r.u32() == sessionID else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.ended, self.pendingResize == nil, self.pendingScale == nil,
                      self.pendingCodec == nil, self.pendingRefresh == nil else { return }
                let peer = self.peer
                let scale = self.config.streamScale
                guard scale.size(for: peer.panel) == (width, height),
                      UInt32(self.config.codecPreference.resolve(for: peer).rawValue) == codec else { return }
                self.onScaleRejected?(scale, scale.fallback(for: peer.panel))
            }
        case MsgType.keyframeRequest:
            var r = Reader(m.payload)
            Log.info("keyframe requested by tablet (reason \(r.u32()))")
            requestKeyframe()
        case MsgType.hello:
            var r = Reader(m.payload)
            let version = r.u32(), w = r.u32(), h = r.u32(), hz = r.f32(), codecs = r.u32(), flags = r.u32()
            let name = String(decoding: r.bytes(Int(r.u16())), as: UTF8.self)
            let mm = r.remaining >= 8 ? (w: Int(r.u32()), h: Int(r.u32())) : (w: 0, h: 0)
            let appVersion = r.remaining >= 2 ? String(decoding: r.bytes(Int(r.u16())), as: UTF8.self) : ""
            Log.info("tablet HELLO: \(name) protocol \(version) app \(appVersion.isEmpty ? "?" : appVersion) \(w)x\(h)@\(Int(hz)) \(mm.w)x\(mm.h) mm codecs=\(codecs) flags=\(flags)")
            if version != Proto.version {
                // Different wire protocol: don't try to stream; tell the user which side to update.
                peerLock.withLock { _peer.name = name; _peer.appVersion = appVersion; _peer.protocolVersion = version }
                DispatchQueue.main.async { self.stop(reason: version > Proto.version ? "incompatible: update Tab Display on this Mac" : "incompatible: update Tab Display on the tablet") }
                return
            }
            if !peerSeenOnce && w >= 320 && h >= 200 {
                // Even dimensions for 4:2:0; cap at what hardware encoders/decoders commonly handle.
                let scale = min(1, 4096 / Double(max(w, h)))
                let pw = Int(Double(w) * scale) & ~1, ph = Int(Double(h) * scale) & ~1
                peerLock.withLock { _peer = Peer(name: name.isEmpty ? "Tablet" : name, panel: (pw, ph), sizeMm: mm, refresh: Double(hz), codecMask: UInt8(truncatingIfNeeded: codecs), appVersion: appVersion) }
            }
            onPeer?(name)
            // Answer a HELLO that isn't itself a reply (e.g. the tablet app restarted mid-session),
            // so the tablet knows a Mac is here. At most once a second: a 1.0.0 tablet app answers
            // every HELLO, replies included.
            if m.flags & HelloMsgFlag.reply == 0 && peerSeenOnce && nowNs() - lastHelloReply > 1_000_000_000 {
                lastHelloReply = nowNs()
                sendHello(reply: true)
            }
            peerSeenOnce = true
            DispatchQueue.main.async {
                self.peerSeen = true
                self.helloContinuation?.resume()
                self.helloContinuation = nil
            }
            sendConfig()
            requestKeyframe()
        case MsgType.displaySize:
            var r = Reader(m.payload)
            let w = Int(r.u32()), h = Int(r.u32()), mm = (w: Int(r.u32()), h: Int(r.u32()))
            guard (200...4096).contains(w), (200...4096).contains(h) else { return }
            DispatchQueue.main.async {
                self.pendingResize = (w, h, mm)
                self.applyPendingStreamChanges()
            }
        case MsgType.bye:
            DispatchQueue.main.async { self.stop(reason: "tablet said goodbye", sendBye: false) }
        default:
            break
        }
    }

    // MARK: video pipeline

    /// Counters for the stats log: frames delivered by ScreenCaptureKit / replaced in the mailbox.
    private(set) var capturedCount = 0, supersededCount = 0, refinedCount = 0

    private func captured(_ f: CapturedFrame) {
        lock.lock()
        // Frames from the stream being replaced during a resize.
        if CVPixelBufferGetWidth(f.pixelBuffer) != captureSize.w || CVPixelBufferGetHeight(f.pixelBuffer) != captureSize.h {
            lock.unlock()
            return
        }
        capturedCount += 1
        if mailbox != nil { supersededCount += 1 }
        refineGeneration += 1
        refinementsLeft = config.idleRefinement ? 2 : 0
        if pipelineFull {
            mailbox = f
            lock.unlock()
            return
        }
        startEncodeLocked(f, refinement: false)
    }

    /// Must hold `lock`; releases it.
    private func startEncodeLocked(_ f: CapturedFrame, refinement: Bool) {
        inFlight += 1
        lastFrame = f
        let key = forceKeyframe
        forceKeyframe = false
        let enc = encoder
        lock.unlock()
        if !refinement {
            enc?.setFrameCap(config.frameCapBytes)
            enc?.setMaxQP(nil)
        }
        enc?.encode(f.pixelBuffer, displayNs: f.displayNs, callbackNs: f.callbackNs, keyframe: key, refinement: refinement)
    }

    /// Starts the next encode if the encoder and link are free.
    private func pump() {
        lock.lock()
        guard !pipelineFull, let f = mailbox else { lock.unlock(); return }
        mailbox = nil
        startEncodeLocked(f, refinement: false)
    }

    private func requestKeyframe() {
        lock.lock()
        forceKeyframe = true
        // On a static desktop no new frame may arrive; re-encode the last one now.
        if inFlight == 0 && mailbox == nil, let f = lastFrame {
            let now = nowNs()
            startEncodeLocked(CapturedFrame(pixelBuffer: f.pixelBuffer, displayNs: now, callbackNs: now, dirtyFraction: 1), refinement: false)
            return
        }
        lock.unlock()
    }

    private func encoded(_ f: EncodedFrame, generation: Int) {
        // Enqueue before a replacement encoder can publish its CONFIG.
        lock.lock()
        guard generation == encoderGeneration else { lock.unlock(); return }
        if !f.annexB.isEmpty {
            let seq = videoSeq
            videoSeq &+= 1
            var flags: UInt8 = 0
            if f.keyframe { flags |= VideoFlag.keyframe }
            if f.refinement { flags |= VideoFlag.refinement }
            var msg = Wire.header(type: MsgType.video, flags: flags, seq: seq, timestamp: f.displayNs, length: f.annexB.count + Proto.videoTrailerSize)
            msg.append(f.annexB)
            var w = Writer(capacity: 16); w.i64(f.callbackNs); w.i64(f.encodedNs)
            msg.append(w.data)
#if DEBUG
            stats.sent(seq: seq, frame: f, bytes: msg.count)
#endif
            transport.send(msg, isVideo: true)
        } else {
            forceKeyframe = true
        }
        inFlight -= 1
        lock.unlock()
        pump()
        scheduleRefinement()
    }

    // MARK: idle refinement

    /// ScreenCaptureKit reports an idle frame when nothing changed at a composite: motion has
    /// stopped, so refine now.
    private func idle() {
        lock.lock()
        let gen = refineGeneration
        // Idle samples also arrive between composites (capture polls faster than a 60 Hz
        // virtual display composites), so require a real gap since the last change.
        let quiet = lastFrame.map { nowNs() - $0.callbackNs > 20_000_000 } ?? false
        lock.unlock()
        if quiet { refine(generation: gen) }
    }

    /// Fallback if no idle frame arrives: refine once no new frame came for 40 ms.
    private func scheduleRefinement() {
        lock.lock()
        guard config.idleRefinement, refinementsLeft > 0 else { lock.unlock(); return }
        let gen = refineGeneration
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
            self?.refine(generation: gen)
        }
    }

    /// Re-encodes the last frame with a bigger size cap so text converges to near-lossless,
    /// at most twice per motion burst, then goes quiet.
    private func refine(generation gen: Int) {
        lock.lock()
        guard config.idleRefinement, gen == refineGeneration, inFlight == 0, mailbox == nil, refinementsLeft > 0, let f = lastFrame else {
            lock.unlock(); return
        }
        refinementsLeft -= 1
        refinedCount += 1
        let now = nowNs()
        encoder?.setFrameCap(config.frameCapBytes * 3)
        // First pass brings text close to the source, second nearly lossless.
        encoder?.setMaxQP(refinementsLeft == 1 ? Int(debugEnvironment["TD_REFINE_QP1"] ?? "") ?? 24 : Int(debugEnvironment["TD_REFINE_QP2"] ?? "") ?? 16)
        startEncodeLocked(CapturedFrame(pixelBuffer: f.pixelBuffer, displayNs: now, callbackNs: now, dirtyFraction: 0), refinement: true)
    }
}
