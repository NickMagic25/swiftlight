import Foundation
import CoreVideo
import Testing
import MoonlightAppleVideo
import MAVFakeEngine
@testable import MoonlightAppleDecoder

/// Decoder corpus rows 1-14 (issue19 design §7, as amended by Addendum A) over the
/// production engine source with a portable fake backend. The fake backend is
/// process-global, so the suite is serialized.
@Suite(.serialized)
struct DecoderFacadeTests {
    init() { mav_fake_reset_state(); BusyDestroy.active = false }

    @Test("1: synchronous rejection consumes nothing and produces no completion")
    func synchronousRejection() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        weak var weakToken: Token?
        do {
            let token = Token(1)
            weakToken = token
            #expect(throws: DecoderError(.needRandomAccess, operation: .submit)) {
                try decoder.submit(AccessUnit(AV1.inter, frameID: 1), context: token)
            }
            #expect(throws: DecoderError(.invalidArgument, operation: .submit)) {
                try decoder.submit(AccessUnit(spans: [], frameID: 2), context: token)
            }
        }
        #expect(weakToken == nil)
        #expect(recorder.completions.isEmpty)
        #expect(decoder.metrics()?.accepted == 0)
        try decoder.close()
    }

    @Test("2: submit returns wouldBlock on capacity and on a concurrent operation")
    func wouldBlock() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        mav_fake_set_mode(Int32(MAV_FAKE_DELAYED))
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        #expect(try decoder.submit(AccessUnit(AV1.inter, frameID: 2)) == .accepted)
        #expect(try decoder.submit(AccessUnit(AV1.inter, frameID: 3)) == .wouldBlock)
        #expect(try decoder.waitForCapacity(timeout: .zero) == false)
        mav_fake_finish(1)
        #expect(try decoder.waitForCapacity(timeout: .seconds(1)))
        #expect(recorder.completions.count == 2)
        // A concurrent operation also yields wouldBlock, consuming nothing.
        mav_fake_set_mode(Int32(MAV_FAKE_INLINE))
        mav_fake_hold_submit(1)
        let done = DispatchSemaphore(value: 0)
        let background = DecoderBox(); background.decoder = decoder
        DispatchQueue.global().async {
            _ = try? background.decoder?.submit(AccessUnit(AV1.inter, frameID: 4)); done.signal()
        }
        #expect(eventually { mav_fake_submits_holding() == 1 })
        #expect(try decoder.submit(AccessUnit(AV1.inter, frameID: 5)) == .wouldBlock)
        mav_fake_hold_submit(0); done.wait(); _ = background.take()
        #expect(recorder.completions.map(\.frameID).sorted() == [1, 2, 4])   // finish(1) completes concurrently
        try decoder.close()
    }

    @Test("3: inline completion arrives before submit returns; counts reconcile")
    func inlineCompletion() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        let submitting = DecoderBox()
        let inlineSeen = Locked(false)
        recorder.onEach = { _ in inlineSeen.value = submitting.decoder != nil }
        submitting.decoder = decoder
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 7)) == .accepted)
        _ = submitting.take()
        #expect(inlineSeen.value)
        #expect(recorder.completions.count == 1 && recorder.completions[0].status == .output)
        let metrics = try #require(decoder.metrics())
        #expect(metrics.accepted == 1 && metrics.completed == 1 && metrics.outstanding == 0)
        try decoder.close()
    }

    @Test("4: exactly-once completion and exactly-once context consumption")
    func exactlyOnce() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder, maxFramesInFlight: 8)
        mav_fake_set_mode(Int32(MAV_FAKE_DELAYED))
        var weakTokens: [() -> Token?] = []
        do {
            for id in 1...6 {
                let token = Token(id)
                weak var weakToken = token; weakTokens.append { weakToken }
                let unit = id == 1 ? AccessUnit(AV1.key(), frameID: UInt64(id)) : AccessUnit(AV1.inter, frameID: UInt64(id))
                #expect(try decoder.submit(unit, context: token) == .accepted)
            }
        }
        mav_fake_finish(1)
        let completions = recorder.completions
        #expect(completions.count == 6)
        #expect(Set(completions.map(\.frameID)) == Set(1...6))
        #expect(completions.allSatisfy { ($0.context as? Token)?.id == Int($0.frameID) })
        try decoder.close()
        #expect(recorder.completions.count == 6)
        _ = completions
    }

    @Test("5: drain/reset during a concurrent submit throw busy; handle live, generation unchanged, retry succeeds")
    func controlBusy() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        let generation = try #require(decoder.metrics()).generation
        mav_fake_hold_submit(1)
        let done = DispatchSemaphore(value: 0)
        let background = DecoderBox(); background.decoder = decoder
        DispatchQueue.global().async { _ = try? background.decoder?.submit(AccessUnit(AV1.inter, frameID: 2)); done.signal() }
        #expect(eventually { mav_fake_submits_holding() == 1 })
        #expect(throws: DecoderError(.busy, operation: .drain)) { try decoder.drain() }
        #expect(throws: DecoderError(.busy, operation: .reset)) { try decoder.reset() }
        #expect(try #require(decoder.metrics()).generation == generation)
        mav_fake_hold_submit(0); done.wait(); _ = background.take()
        try decoder.drain()
        try decoder.reset()
        #expect(try #require(decoder.metrics()).generation == generation + 1)
        try decoder.close()
    }

    @Test("6: reentrant controls from a callback throw reentrantCall with no state change")
    func reentrantFromCallback() throws {
        let recorder = Recorder()
        let box = DecoderBox()
        let observed = Locked<[DecoderError.Code]>([])
        let metricsSeen = Locked(false)
        recorder.onEach = { _ in
            guard let decoder = box.decoder else { return }
            var codes: [DecoderError.Code] = []
            do throws(DecoderError) { _ = try decoder.submit(AccessUnit(AV1.inter, frameID: 99)) } catch { codes.append(error.code) }
            do throws(DecoderError) { _ = try decoder.waitForCapacity(timeout: .zero) } catch { codes.append(error.code) }
            do throws(DecoderError) { try decoder.drain() } catch { codes.append(error.code) }
            do throws(DecoderError) { try decoder.reset() } catch { codes.append(error.code) }
            do throws(DecoderError) { try decoder.close() } catch { codes.append(error.code) }
            do throws(DecoderError) { _ = try VideoDecoder.profileCapability(ProfileQuery(codec: .hevc, bitDepth: 8, chromaFormat: .yuv444), engine: .fake) }
            catch { codes.append(error.code) }
            observed.value = codes
            metricsSeen.value = decoder.metrics() != nil
        }
        let decoder = try makeDecoder(recorder)
        box.decoder = decoder
        let generation = try #require(decoder.metrics()).generation
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        #expect(observed.value == Array(repeating: .reentrantCall, count: 6))
        #expect(metricsSeen.value)
        #expect(try #require(decoder.metrics()).generation == generation)
        #expect(try #require(decoder.metrics()).accepted == 1)   // the reentrant submit consumed nothing
        _ = box.take()
        #expect(try decoder.submit(AccessUnit(AV1.inter, frameID: 2)) == .accepted)
        try decoder.close()
    }

    @Test("7: reset cancels with an advanced generation and leaves no old callback after return")
    func resetCancels() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        mav_fake_set_mode(Int32(MAV_FAKE_DELAYED))
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        let before = try #require(decoder.metrics()).generation
        try decoder.reset()
        #expect(recorder.completions.count == 1)
        #expect(recorder.completions[0].status == .cancelled && recorder.completions[0].generation == before)
        #expect(try #require(decoder.metrics()).generation == before + 1)
        mav_fake_finish(0)
        #expect(recorder.completions.count == 1)
        #expect(throws: DecoderError(.needRandomAccess, operation: .submit)) { try decoder.submit(AccessUnit(AV1.inter, frameID: 2)) }
        try decoder.close()
    }

    @Test("8: close resolves pending work as cancelled with no late callback")
    func closeResolves() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        mav_fake_set_mode(Int32(MAV_FAKE_DELAYED))
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        #expect(try decoder.submit(AccessUnit(AV1.inter, frameID: 2)) == .accepted)
        try decoder.close()
        #expect(recorder.completions.map(\.status) == [.cancelled, .cancelled])
        mav_fake_finish(0)
        #expect(recorder.completions.count == 2)
        #expect(mav_fake_engine_retained() == 0)
        #expect(throws: DecoderError(.closed, operation: .close)) { try decoder.close() }
        #expect(throws: DecoderError(.closed, operation: .submit)) { try decoder.submit(AccessUnit(AV1.key(), frameID: 3)) }
        #expect(decoder.metrics() == nil)
    }

    @Test("9: close joins a concurrent capacity waiter and metrics; competing close gets closed")
    func closeIsJoined() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        mav_fake_set_mode(Int32(MAV_FAKE_DELAYED))
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        #expect(try decoder.submit(AccessUnit(AV1.inter, frameID: 2)) == .accepted)
        let waiterResult = Locked<DecoderError.Code?>(nil)
        let started = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        let shared = DecoderBox(); shared.decoder = decoder
        DispatchQueue.global().async {
            started.signal()
            do throws(DecoderError) { _ = try shared.decoder?.waitForCapacity(timeout: .seconds(30)) } catch { waiterResult.value = error.code }
            finished.signal()
        }
        started.wait(); usleep(20_000)
        let metricsPoller = DispatchQueue(label: "metrics")
        let pollerDone = DispatchSemaphore(value: 0)
        metricsPoller.async { for _ in 0..<200 { _ = shared.decoder?.metrics() }; pollerDone.signal() }
        let closeResults = Locked<[Bool]>([])
        let group = DispatchGroup()
        for _ in 0..<2 {
            DispatchQueue.global().async(group: group) {
                do throws(DecoderError) { try shared.decoder?.close(); closeResults.value.append(true) }
                catch { closeResults.value.append(false); #expect(error.code == .closed) }
            }
        }
        #expect(group.wait(timeout: .now() + 2) == .success)
        #expect(finished.wait(timeout: .now() + 2) == .success)
        pollerDone.wait()
        #expect(waiterResult.value == .closed)
        #expect(closeResults.value.filter { $0 }.count == 1 && closeResults.value.count == 2)
        #expect(recorder.completions.count == 2)
        _ = shared.take()
    }

    @Test("D3: waitForCapacity converts extreme timeouts totally, without trapping or a long wait")
    func extremeCapacityTimeouts() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        // Capacity is available, so every positive or indefinite wait returns at once.
        for timeout: Duration in [.seconds(Int64.max), Duration(secondsComponent: Int64.max, attosecondsComponent: 999_999_999_999_999_999),
                                  .seconds(9_300_000_000), .nanoseconds(Int64.max), .nanoseconds(1), .zero, .seconds(-1),
                                  .seconds(Int64.min), Duration(secondsComponent: Int64.min, attosecondsComponent: -999_999_999_999_999_999)] {
            #expect(try decoder.waitForCapacity(timeout: timeout), "\(timeout)")
        }
        // Full: zero and negative timeouts poll and report no capacity.
        mav_fake_set_mode(Int32(MAV_FAKE_DELAYED))
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        #expect(try decoder.submit(AccessUnit(AV1.inter, frameID: 2)) == .accepted)
        for timeout: Duration in [.zero, .seconds(-1), .seconds(Int64.min)] {
            #expect(try decoder.waitForCapacity(timeout: timeout) == false, "\(timeout)")
        }
        // Full: an indefinite wait returns true once capacity appears.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { mav_fake_finish(0) }
        let start = Date()
        #expect(try decoder.waitForCapacity(timeout: .seconds(Int64.max)))
        #expect(Date().timeIntervalSince(start) < 5)
        // Capacity is observed after the first completion; the second follows.
        #expect(eventually { recorder.completions.count == 2 })
        try decoder.close()
        #expect(throws: DecoderError(.closed, operation: .waitForCapacity)) {
            try decoder.waitForCapacity(timeout: .seconds(Int64.max))
        }
    }

    @Test("D3: the Duration to C-nanosecond conversion saturates at the C indefinite wait")
    func waitNanosecondConversion() {
        #expect(DecoderCore.waitNanoseconds(.zero) == 0)
        #expect(DecoderCore.waitNanoseconds(.seconds(-5)) == 0)
        #expect(DecoderCore.waitNanoseconds(.nanoseconds(-1)) == 0)
        #expect(DecoderCore.waitNanoseconds(.seconds(Int64.min)) == 0)
        #expect(DecoderCore.waitNanoseconds(.nanoseconds(1)) == 1)
        #expect(DecoderCore.waitNanoseconds(.milliseconds(1500)) == 1_500_000_000)
        #expect(DecoderCore.waitNanoseconds(Duration(secondsComponent: 0, attosecondsComponent: 999_999_999)) == 0)   // < 1 ns truncates
        #expect(DecoderCore.waitNanoseconds(.nanoseconds(Int64.max)) == UInt64(Int64.max))
        #expect(DecoderCore.waitNanoseconds(.seconds(18_446_744_073)) == 18_446_744_073_000_000_000)   // largest whole second that fits
        #expect(DecoderCore.waitNanoseconds(.seconds(18_446_744_074)) == .max)
        #expect(DecoderCore.waitNanoseconds(Duration(secondsComponent: 18_446_744_073, attosecondsComponent: 709_551_616_000_000_000)) == .max)   // carry
        #expect(DecoderCore.waitNanoseconds(.seconds(Int64.max)) == .max)
    }

    /// Durations whose whole seconds exceed `Int64` are constructible (a `Duration` holds
    /// 128-bit attoseconds) but `Duration.components` traps on them. Both sides of the exact
    /// `UInt64.max`-nanosecond boundary, and huge values of either sign, convert without it.
    static let hugeDurations: [Duration] = [
        .seconds(1e20), .seconds(-1e20), .seconds(Int64.max) * 2, .seconds(Int64.min) * 2,
        .seconds(Int64.max) + .seconds(1), .seconds(Int64.min) - .seconds(1), .seconds(1.7e20), .seconds(-1.7e20),
    ]

    @Test("D3b: durations beyond Int64 seconds and the exact saturation boundary convert without trapping")
    func waitNanosecondConversionBeyondComponents() {
        for huge in Self.hugeDurations {
            #expect(DecoderCore.waitNanoseconds(huge) == (huge > .zero ? .max : 0), "\(huge)")
        }
        // UInt64.max ns = 18_446_744_073 s + 709_551_615 ns: exactly at the boundary saturates
        // (the same value as the C sentinel), one nanosecond below stays finite.
        let boundary = Duration(secondsComponent: 18_446_744_073, attosecondsComponent: 709_551_615_000_000_000)
        #expect(DecoderCore.waitNanoseconds(boundary) == .max)
        #expect(DecoderCore.waitNanoseconds(boundary - .nanoseconds(1)) == UInt64.max - 1)
        #expect(DecoderCore.waitNanoseconds(boundary + .nanoseconds(1)) == .max)
        // Sub-nanosecond remainders just below the boundary still truncate.
        #expect(DecoderCore.waitNanoseconds(boundary - Duration(secondsComponent: 0, attosecondsComponent: 1)) == UInt64.max - 1)
        #expect(DecoderCore.waitNanoseconds(Duration(secondsComponent: 0, attosecondsComponent: 1)) == 0)
    }

    @Test("D3b: the public wait accepts durations beyond Int64 seconds without a long wait")
    func publicWaitBeyondComponents() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        // Capacity is free: positive values return at once, negative ones poll and succeed.
        for huge in Self.hugeDurations {
            #expect(try decoder.waitForCapacity(timeout: huge), "\(huge)")
        }
        // Full: a huge negative timeout polls and reports no capacity.
        mav_fake_set_mode(Int32(MAV_FAKE_DELAYED))
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        #expect(try decoder.submit(AccessUnit(AV1.inter, frameID: 2)) == .accepted)
        #expect(try decoder.waitForCapacity(timeout: .seconds(-1e20)) == false)
        // Full: a huge positive timeout waits indefinitely and returns once capacity frees.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { mav_fake_finish(0) }
        let start = Date()
        #expect(try decoder.waitForCapacity(timeout: .seconds(1e20)))
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(eventually { recorder.completions.count == 2 })
        try decoder.close()
        #expect(throws: DecoderError(.closed, operation: .waitForCapacity)) {
            try decoder.waitForCapacity(timeout: .seconds(Int64.max) * 2)
        }
    }

    @Test("10: deinit inside a callback defers retirement; accepted work still completes; context released after destroy")
    func deinitInsideCallback() throws {
        let recorder = Recorder()
        let box = DecoderBox()
        let insideFrame = Locked(false)
        let released = Locked<[Int]>([])
        weak var weakToken2: ReleaseProbe?
        let lateSubmit = Locked<Admission?>(nil)
        recorder.onEach = { completion in
            guard completion.frameID == 1 else { return }
            // Another thread submits unit 3 while this callback frame is active: it is
            // accepted, then cancelled by the deferred native destroy.
            let holder = DecoderBox(); holder.decoder = box.decoder
            let submitted = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                let token = ReleaseProbe(3) { released.value.append(3) }
                lateSubmit.value = try? holder.decoder?.submit(AccessUnit(AV1.inter, frameID: 3), context: token)
                _ = holder.take(); submitted.signal()
            }
            submitted.wait()
            // Drop the last public reference inside the callback frame.
            let decoder = box.take()
            insideFrame.value = decoder != nil
            _ = decoder
        }
        weak var weakCore: DecoderCore?
        do {
            let decoder = try makeDecoder(recorder, maxFramesInFlight: 4)
            weakCore = decoder.core
            mav_fake_set_mode(Int32(MAV_FAKE_DELAYED))
            let token = ReleaseProbe(2) { released.value.append(2) }; weakToken2 = token
            #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
            #expect(try decoder.submit(AccessUnit(AV1.inter, frameID: 2), context: token) == .accepted)
            box.decoder = decoder
        }
        mav_fake_finish(0)
        #expect(insideFrame.value)
        #expect(lateSubmit.value == .accepted)
        #expect(eventually { weakCore == nil })
        // A + B: every accepted unit of the abandoned wrapper reached onCompletion exactly
        // once, with its own context; the late unit was cancelled by the deferred destroy.
        let summary = recorder.completions.map { ($0.frameID, $0.status, ($0.context as? ReleaseProbe)?.id) }
        #expect(summary.map(\.0) == [1, 2, 3])
        #expect(summary.map(\.2) == [nil, 2, 3])
        #expect(summary.last?.1 == .cancelled)
        #expect(mav_fake_engine_retained() == 0)
        // Each context is still alive only through the delivered completions: the engine
        // returned its retain exactly once (an extra release would crash, a missing one leak).
        #expect(released.value.isEmpty)
        recorderDrop(recorder); recorder.clear()
        #expect(weakToken2 == nil)
        #expect(released.value.sorted() == [2, 3])
    }

    @Test("G2: a decoded gpu frame becomes a package GPU lease that retains once, outlives close and releases once")
    func gpuLeaseLifetime() throws {
        let device = FakeMetalDevice()
        let textures = (0..<3).map { _ in FakeMetalTexture(device: device) }
        let pointers = textures.map { Unmanaged.passUnretained($0).toOpaque() }
        mav_fake_set_gpu_frame(pointers[0], pointers[1], pointers[2], 1)
        mav_fake_set_mode(Int32(MAV_FAKE_GPU))
        let recorder = Recorder()
        weak var weakLease: AnyObject?
        do {
            let decoder = try makeDecoder(recorder, engine: .fakeGPU)
            #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
            let completion = try #require(recorder.completions.first)
            #expect(completion.status == .output)
            let frame = try #require(completion.frame)
            let lease = try #require(frame.gpuLease)
            weakLease = lease
            #expect(frame.pixelBuffer == nil)
            #expect(lease.chroma == .yuv420)
            #expect(lease.planes.count == 3)
            #expect(zip(lease.planes, textures).allSatisfy { $0 === $1 })
            #expect(lease.device === device)
            #expect(mav_fake_gpu_retains() == 1 && mav_fake_gpu_releases() == 0)
            // The lease outlives the decoder that produced it.
            try decoder.close()
            #expect(mav_fake_gpu_releases() == 0)
            #expect(lease.planes[2] === textures[2])
        }
        #expect(mav_fake_gpu_releases() == 0)   // still held by the recorded completion
        recorder.clear()
        #expect(weakLease == nil)
        #expect(mav_fake_gpu_retains() == 1 && mav_fake_gpu_releases() == 1)
        #expect(mav_fake_engine_retained() == 0)
    }

    @Test("G2: a gpu frame the lease cannot adopt yields no frame and a balanced retain/release")
    func gpuLeaseRejectedBalanced() throws {
        let device = FakeMetalDevice()
        let textures = (0..<3).map { _ in FakeMetalTexture(device: device) }
        let pointers = textures.map { Unmanaged.passUnretained($0).toOpaque() }
        mav_fake_set_gpu_frame(pointers[0], pointers[1], pointers[2], 2)   // not 4:2:0 or 4:4:4
        mav_fake_set_mode(Int32(MAV_FAKE_GPU))
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder, engine: .fakeGPU)
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        #expect(recorder.completions.map(\.status) == [.output])
        #expect(recorder.completions.first?.frame == nil)
        #expect(mav_fake_gpu_retains() == 1 && mav_fake_gpu_releases() == 1)
        try decoder.close()
    }

    @Test("10b: deinit outside a callback retires synchronously")
    func deinitOutsideCallback() throws {
        let recorder = Recorder()
        weak var weakCore: DecoderCore?
        do {
            let decoder = try makeDecoder(recorder)
            weakCore = decoder.core
            mav_fake_set_mode(Int32(MAV_FAKE_DELAYED))
            #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        }
        #expect(weakCore == nil)
        #expect(recorder.completions.map(\.status) == [.cancelled])
    }

    @Test("11: close/deinit while busy: close throws busy and stays open; abandonment retries then leaks accountably")
    func busyRetirement() throws {
        let recorder = Recorder()
        Retirement.shared.setBudget(nanoseconds: 200_000_000)
        defer { Retirement.shared.setBudget(nanoseconds: Retirement.retryBudgetNanoseconds); BusyDestroy.active = false }
        let leakedBefore = VideoDecoder.abandonedLeakCount
        BusyDestroy.active = true
        do {
            let decoder = try makeDecoder(recorder, engine: .busyDestroy)
            #expect(throws: DecoderError(.busy, operation: .close)) { try decoder.close() }
            #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        }
        #expect(eventually(5) { VideoDecoder.abandonedLeakCount == leakedBefore + 1 })
        // A decoder that becomes retirable within the budget is not leaked.
        do {
            let decoder = try makeDecoder(recorder, engine: .busyDestroy)
            _ = decoder
        }
        usleep(30_000)
        BusyDestroy.active = false
        usleep(400_000)
        #expect(VideoDecoder.abandonedLeakCount == leakedBefore + 1)
    }

    @Test("12: a retained output survives close")
    func outputSurvivesClose() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        let frame = try #require(recorder.completions.first?.frame)
        try decoder.close()
        #expect(mav_fake_engine_retained() == 0)
        let buffer = try #require(frame.pixelBuffer)
        #expect(CVPixelBufferGetWidth(buffer) == 64 && CVPixelBufferGetHeight(buffer) == 64)
        #expect(frame.width == 64 && frame.height == 64 && frame.bitDepth == 8)
    }

    @Test("13: a partial completion tail is accepted with trace nil; output and context preserved")
    func partialTail() throws {
        let recorder = Recorder()
        let core = DecoderCore(engine: .fake, codec: .av1, onCompletion: { recorder.record($0) }, onCapacity: nil)
        func completion(size: Int, frameID: UInt64, token: Token) -> mav_completion {
            var value = mav_completion()
            value.struct_size = UInt32(size); value.version = UInt32(MAV_ABI_VERSION)
            value.frame_id = frameID; value.generation = 3; value.status = MAV_COMPLETION_NO_DISPLAY
            value.caller_context = Unmanaged.passRetained(ContextBox(token)).toOpaque()
            value.decode_trace.struct_size = UInt32(MemoryLayout<mav_decode_trace>.size)
            value.decode_trace.version = UInt32(MAV_ABI_VERSION)
            value.decode_trace.valid = UInt32(MAV_DECODE_TRACE_BACKEND_START)
            value.decode_trace.backend_start_ns = 42
            return value
        }
        let tail = MemoryLayout<mav_completion>.offset(of: \.decode_trace)!
        for (size, id) in [(tail, UInt64(1)), (tail + 8, 2), (MemoryLayout<mav_completion>.size, 3)] {
            var value = completion(size: size, frameID: id, token: Token(Int(id)))
            withUnsafePointer(to: &value) { core.deliver($0) }
        }
        let completions = recorder.completions
        #expect(completions.map(\.frameID) == [1, 2, 3])
        #expect(completions.map { ($0.context as? Token)?.id } == [1, 2, 3])
        #expect(completions.allSatisfy { $0.status == .noDisplay && $0.generation == 3 })
        #expect(completions[0].trace == nil && completions[1].trace == nil)
        #expect(completions[2].trace?.backendStartNanoseconds == 42)
    }

    @Test("14: unsupported codec and profile are reported")
    func unsupported() throws {
        #expect(throws: DecoderError(.unsupported, operation: .capability)) {
            try VideoDecoder.profileCapability(ProfileQuery(codec: .hevc, bitDepth: 8, chromaFormat: .yuv444), engine: .fake)
        }
        #expect(throws: DecoderError(.invalidArgument, operation: .capability)) {
            try VideoDecoder.profileCapability(ProfileQuery(codec: .pyrowave, bitDepth: 8, chromaFormat: .yuv420), engine: .fake)
        }
        #expect(VideoDecoder.capability(for: .av1, engine: .fake) == Capability(apiAvailable: true, hardwareDecodeCandidate: true))
        #expect(VideoDecoder.capability(for: .pyrowave, engine: .fake).apiAvailable == false)
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder, chroma: .yuv420)
        #expect(throws: DecoderError(.unsupported, operation: .submit)) { try decoder.submit(AccessUnit(AV1.key(chroma: 3), frameID: 1)) }
        #expect(recorder.completions.isEmpty)
        var invalid = DecoderConfiguration(codec: .av1); invalid.maxFramesInFlight = 0
        #expect(throws: DecoderError(.invalidArgument, operation: .create)) {
            _ = try VideoDecoder(invalid, engine: .fake, onCompletion: { _ in }, onCapacityAvailable: nil)
        }
        try decoder.close()
    }

    @Test("Failed and dropped completions carry typed results")
    func failureCompletions() throws {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        mav_fake_set_mode(Int32(MAV_FAKE_SYNC_FAILURE))
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        let failed = try #require(recorder.completions.first)
        #expect(failed.status == .failed && failed.frame == nil)
        #expect(failed.error == DecoderError(.decoderFailed, operation: .completion, backendStatus: -99))
        try decoder.close()
    }

    @Test("Capacity hints are delivered outside locks and stop once closing")
    func capacityHints() throws {
        let recorder = Recorder()
        let hints = Locked(0)
        let decoder = try makeDecoder(recorder, capacity: { hints.value += 1 })
        #expect(try decoder.submit(AccessUnit(AV1.key(), frameID: 1)) == .accepted)
        #expect(hints.value == 1)
        mav_fake_set_mode(Int32(MAV_FAKE_DELAYED))
        #expect(try decoder.submit(AccessUnit(AV1.inter, frameID: 2)) == .accepted)
        try decoder.close()
        #expect(hints.value == 1)
        #expect(recorder.completions.count == 2)
    }
}

private func recorderDrop(_ recorder: Recorder) { recorder.onEach = nil }

final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
