import XCTest
import AVFoundation
@testable import Volocal

final class AudioLevelsTests: XCTestCase {
    private func fmt(_ rate: Double, ch: AVAudioChannelCount = 1) -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: ch, interleaved: false)!
    }

    private func buffer(rate: Double, frames: Int, fill: (Int) -> Float, ch: AVAudioChannelCount = 1) -> AVAudioPCMBuffer {
        let b = AVAudioPCMBuffer(pcmFormat: fmt(rate, ch: ch), frameCapacity: AVAudioFrameCount(frames))!
        b.frameLength = AVAudioFrameCount(frames)
        for c in 0..<Int(ch) { for i in 0..<frames { b.floatChannelData![c][i] = fill(i) } }
        return b
    }

    // MARK: RMS / dB mapping

    func testRMSSineSilenceClipping() {
        let n = 4800
        let sine = (0..<n).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48000)) }
        let r = sine.withUnsafeBufferPointer { AudioLevels.rms($0.baseAddress!, count: n) }
        XCTAssertEqual(r, 0.7071, accuracy: 0.01)
        let silence = [Float](repeating: 0, count: n)
        XCTAssertEqual(silence.withUnsafeBufferPointer { AudioLevels.rms($0.baseAddress!, count: n) }, 0)
        let clip = [Float](repeating: 1.5, count: n)   // clipped / over-range
        XCTAssertEqual(clip.withUnsafeBufferPointer { AudioLevels.rms($0.baseAddress!, count: n) }, 1.5, accuracy: 1e-5)
        XCTAssertEqual(AudioLevels.rms([Float]([1]), count: 0), 0)
    }

    func testNormalizedMapsMinus60To0AndMinus10To1() {
        XCTAssertEqual(AudioLevels.normalized(rms: 0), 0)
        XCTAssertEqual(AudioLevels.normalized(rms: .nan), 0)
        XCTAssertEqual(AudioLevels.normalized(rms: powf(10, -60 / 20)), 0, accuracy: 1e-4)
        XCTAssertEqual(AudioLevels.normalized(rms: powf(10, -10 / 20)), 1, accuracy: 1e-4)
        XCTAssertEqual(AudioLevels.normalized(rms: powf(10, -35 / 20)), 0.5, accuracy: 1e-3)
        XCTAssertEqual(AudioLevels.normalized(rms: 1.5), 1)          // clipping clamps
        XCTAssertEqual(AudioLevels.normalized(rms: 1e-9), 0)
    }

    // MARK: Update interval (R2)

    func testEffectiveUpdateIntervalAtMost50msForBothFormats() {
        XCTAssertLessThanOrEqual(AudioLevels.updateIntervalMs(frames: 1024, sampleRate: 48_000), 50)
        // 1024 frames at 16 kHz is 64 ms per callback; sub-blocks bring the level step to ~21 ms.
        XCTAssertGreaterThan(1024.0 / 16_000 * 1000, 50)
        XCTAssertLessThanOrEqual(AudioLevels.updateIntervalMs(frames: 1024, sampleRate: 16_000), 50)
        XCTAssertLessThanOrEqual(AudioLevels.updateIntervalMs(frames: 4096, sampleRate: 48_000), 50)   // VP ignoring the hint
        XCTAssertLessThanOrEqual(AudioLevels.updateIntervalMs(frames: 1024, sampleRate: 24_000), 50)
        XCTAssertEqual(AudioLevels.subBlockCount(frames: 0, sampleRate: 48_000), 0)
    }

    func testIngestPublishesSubBlocksSpreadBySampleTime() {
        let bridge = AudioBridge()
        bridge.resetPool(format: fmt(16_000))
        var t = 0.0
        for _ in 0..<20 {
            bridge.ingest(buffer(rate: 16_000, frames: 1024, fill: { _ in 0.1 }), sampleTime: t, nowSec: 100 + t / 16_000)
            t += 1024
        }
        let spacing = bridge.levels.levelSpacingMs
        XCTAssertLessThanOrEqual(spacing.max, 50)
        XCTAssertGreaterThan(spacing.mean, 15)
        let snap = bridge.levels.snapshot
        XCTAssertEqual(snap.inputUpdates, 20 * AudioLevels.subBlockCount(frames: 1024, sampleRate: 16_000))
        XCTAssertEqual(snap.inputRMS, 0.1, accuracy: 1e-4)
        XCTAssertEqual(snap.input, AudioLevels.normalized(rms: 0.1), accuracy: 1e-5)
        let cb = bridge.levels.callbackIntervals
        XCTAssertEqual(cb.count, 19)
        XCTAssertEqual(cb.meanMs, 64, accuracy: 0.5)
    }

    func testPeakOverIdleSeparatesSpeechFromSilence() {
        let bridge = AudioBridge()
        bridge.resetPool(format: fmt(48_000))
        bridge.ingest(buffer(rate: 48_000, frames: 1024, fill: { _ in 0.001 }))
        let idle = bridge.levels.snapshot.inputRMS
        bridge.ingest(buffer(rate: 48_000, frames: 1024, fill: { Float(0.3 * sin(Double($0) * 0.1)) }))
        let peak = bridge.levels.snapshot.inputRMS
        XCTAssertGreaterThan(peak / idle, 5)
    }

    // MARK: Pool

    func testPoolHandsOutAtLeast12SlotsThenDropsNewestAndRecovers() throws {
        let pool = try XCTUnwrap(AudioBufferPool(format: fmt(48_000)))
        XCTAssertGreaterThanOrEqual(pool.slotCount, 12)
        let src = buffer(rate: 48_000, frames: 1024, fill: { _ in 0.5 })
        var held: [PooledAudio] = []
        for _ in 0..<pool.slotCount { held.append(try XCTUnwrap(pool.lease(copying: src))) }
        XCTAssertNil(pool.lease(copying: src), "empty pool must refuse, never overwrite")
        XCTAssertEqual(Set(held.map { ObjectIdentifier($0.buffer) }).count, pool.slotCount, "every lease is a distinct slot")
        held.removeFirst()
        XCTAssertEqual(pool.freeCount, 1)
        XCTAssertNotNil(pool.lease(copying: src))
    }

    func testPoolFormatKeying() throws {
        let pool = try XCTUnwrap(AudioBufferPool(format: fmt(48_000)))
        XCTAssertTrue(pool.fits(sampleRate: 48_000, channels: 1, frames: 1024))
        XCTAssertFalse(pool.fits(sampleRate: 16_000, channels: 1, frames: 1024))
        XCTAssertFalse(pool.fits(sampleRate: 48_000, channels: 2, frames: 1024))
        XCTAssertFalse(pool.fits(sampleRate: 48_000, channels: 1, frames: 100_000))
    }

    func testBridgeRebuildsPoolWhenFormatChangesAndKeepsFeedingSTT() async {
        let bridge = AudioBridge()
        bridge.sttChunkSeconds = 0
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .bufferingNewest(8))
        bridge.inputContinuation = cont
        bridge.resetPool(format: fmt(48_000))
        let rebuilds0 = bridge.poolRebuilds
        XCTAssertTrue(bridge.poolFormat.hasPrefix("48000Hz"))
        // Simulated route change to Bluetooth HFP: 16 kHz mono arrives into a 48 kHz pool.
        bridge.ingest(buffer(rate: 16_000, frames: 1024, fill: { _ in 0.2 }))
        XCTAssertTrue(bridge.poolFormat.hasPrefix("16000Hz"), bridge.poolFormat)
        XCTAssertEqual(bridge.poolRebuilds, rebuilds0 + 1)
        XCTAssertEqual(bridge.drops, 0)
        XCTAssertEqual(bridge.streamDrops, 0)
        cont.finish()
        var got = 0
        for await item in stream { got += 1; XCTAssertEqual(item.buffer.format.sampleRate, 16_000) }
        XCTAssertEqual(got, 1)
    }

    func testRenderQuantumCallbacksAreAggregatedForSTTButMeteredIndividually() async {
        let bridge = AudioBridge()
        bridge.sttChunkSeconds = 1024.0 / 48000
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .unbounded)
        bridge.inputContinuation = cont
        bridge.resetPool(format: fmt(48_000))
        for seq in 0..<30 {   // 30 x 480 frames (10 ms each) = 300 ms
            bridge.ingest(buffer(rate: 48_000, frames: 480, fill: { Float(seq * 480 + $0) }), sampleTime: Double(seq * 480))
        }
        cont.finish()
        var chunks: [PooledAudio] = []
        for await c in stream { chunks.append(c) }
        XCTAssertEqual(bridge.levels.snapshot.callbacks, 30)
        XCTAssertEqual(bridge.levels.snapshot.inputUpdates, 30)
        XCTAssertEqual(chunks.count, 10, "3 callbacks (1440 frames >= 1024) per STT chunk")
        XCTAssertTrue(chunks.allSatisfy { $0.frames >= 1024 })
        // Contiguous, unaliased samples: the concatenation is the original ramp.
        var expect: Float = 0
        for c in chunks {
            for i in 0..<c.frames { XCTAssertEqual(c.buffer.floatChannelData![0][i], expect); expect += 1 }
        }
        XCTAssertEqual(Int(expect), 30 * 480)
        XCTAssertEqual(bridge.drops, 0)
    }

    func testOversizedCallbackAfterPartialChunkShipsBothWithoutLoss() async {
        let bridge = AudioBridge()
        bridge.sttChunkSeconds = 1024.0 / 48000
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .bufferingNewest(8))
        bridge.inputContinuation = cont
        bridge.resetPool(format: fmt(48_000))
        bridge.ingest(buffer(rate: 48_000, frames: 480, fill: { _ in 1 }))       // partial (480 < 1024)
        bridge.ingest(buffer(rate: 48_000, frames: 4800, fill: { _ in 2 }))      // 480 + 4800 > 4800 slot
        cont.finish()
        var total = 0
        for await c in stream { total += c.frames }
        XCTAssertEqual(total, 480 + 4800)
        XCTAssertEqual(bridge.drops + bridge.unsupportedBuffers, 0)
    }

    func testResetPoolOnReinstallCountsRebuild() {
        let bridge = AudioBridge()
        bridge.resetPool(format: fmt(48_000))
        bridge.resetPool(format: fmt(16_000))
        XCTAssertEqual(bridge.poolRebuilds, 2)
        XCTAssertTrue(bridge.poolFormat.hasPrefix("16000Hz"))
    }

    func testMutedMicStillMetersButDoesNotFeedSTT() {
        let bridge = AudioBridge()
        bridge.sttChunkSeconds = 0
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .bufferingNewest(8))
        _ = stream
        bridge.inputContinuation = cont
        bridge.resetPool(format: fmt(48_000))
        bridge.micMuted = true
        bridge.ingest(buffer(rate: 48_000, frames: 1024, fill: { _ in 0.1 }))
        XCTAssertGreaterThan(bridge.levels.snapshot.inputRMS, 0.09)
        XCTAssertEqual(bridge.poolFreeCount, AudioBufferPool.defaultSlots)
    }

    /// `self_interrupt_test` mutes AND isolates the mic: the room's level never reaches the gate, while the injected
    /// loopback of the reply still does.
    func testMutedIsolatedMicPublishesNoLevelsButInjectedAudioDoes() {
        let bridge = AudioBridge()
        bridge.resetPool(format: fmt(48_000))
        bridge.micMuted = true
        bridge.micIsolated = true
        bridge.ingest(buffer(rate: 48_000, frames: 1024, fill: { _ in 0.3 }))
        XCTAssertEqual(bridge.levels.snapshot.inputUpdates, 0)
        XCTAssertEqual(bridge.levels.inputPeak(window: 1, at: CFAbsoluteTimeGetCurrent() + 0.1), 0)
        bridge.ingestInjected(buffer(rate: 48_000, frames: 1024, fill: { _ in 0.1 }), yieldToSTT: false)
        XCTAssertGreaterThan(bridge.levels.snapshot.inputUpdates, 0)
        XCTAssertGreaterThan(bridge.levels.inputPeak(window: 1, at: CFAbsoluteTimeGetCurrent() + 0.1), 0)   // injected buffers are stamped at their end
    }

    /// Speech played at the loudness stage's -5 dBFS is past the top of the -60...-10 map: the meter reads 1, the peak-hold the gate compares with keeps
    /// the real level, so a mic level under it is measured against that output and not against a saturated 1.
    func testPeakHoldKeepsLevelsPastTheTopOfTheMapWhileTheMeterSaturates() {
        let levels = AudioLevels()
        let loud = powf(10, -5.0 / 20)
        levels.publishOutput(rms: loud, wallSec: 100)
        levels.publishInput(rms: powf(10, -17.0 / 20), gateRMS: powf(10, -17.0 / 20), sampleTimeSec: 100, wallSec: 100)
        XCTAssertEqual(levels.snapshot.output, 1)
        XCTAssertEqual(levels.outputPeak(window: 0.5, at: 100.01), 1.1, accuracy: 0.01)
        XCTAssertEqual(levels.inputPeak(window: 0.5, at: 100.01), 0.86, accuracy: 0.01)
        let aligned = levels.alignedGateLevels(window: 0.5, hold: 0.35, margin: 0.15, floor: 0.15, at: 100.01)
        XCTAssertLessThan(aligned.input, aligned.output - 0.15, "an echo 12 dB under the output does not clear the gate")
    }

    /// Muting mid-chunk discards the partial chunk (and returns its slot) so stale audio never splices into STT.
    func testMuteAndClearDiscardPartialChunk() async {
        let bridge = AudioBridge()
        bridge.sttChunkSeconds = 1.0
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .bufferingNewest(8))
        bridge.inputContinuation = cont
        bridge.resetPool(format: fmt(48_000))
        bridge.ingest(buffer(rate: 48_000, frames: 480, fill: { _ in 1 }))
        XCTAssertEqual(bridge.poolFreeCount, AudioBufferPool.defaultSlots - 1)   // partial held
        bridge.micMuted = true
        XCTAssertEqual(bridge.poolFreeCount, AudioBufferPool.defaultSlots)       // released on mute
        bridge.micMuted = false
        bridge.ingest(buffer(rate: 48_000, frames: 480, fill: { _ in 2 }))
        bridge.clearAccumulator()                                                // endInputCapture path
        XCTAssertEqual(bridge.poolFreeCount, AudioBufferPool.defaultSlots)
        cont.finish()
        var n = 0
        for await _ in stream { n += 1 }
        XCTAssertEqual(n, 0)
        XCTAssertEqual(bridge.lockMisses, 0)
    }

    /// A consumer that stalls 500 ms while the tap keeps producing sequence-stamped buffers: every buffer that
    /// reaches the consumer has the content it was produced with (no aliasing), and slots come back.
    func testStalledConsumerKeepsSampleIntegrityAndReturnsSlots() async throws {
        let bridge = AudioBridge()
        bridge.sttChunkSeconds = 0
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .bufferingNewest(8))
        bridge.inputContinuation = cont
        bridge.resetPool(format: fmt(48_000))
        let total = 60
        let consumer = Task { () -> [(Int, Bool)] in
            try? await Task.sleep(for: .milliseconds(500))    // stall
            var out: [(Int, Bool)] = []
            for await item in stream {
                let b = item.buffer
                let seq = Int(b.floatChannelData![0][0])
                var ok = true
                for i in 0..<Int(b.frameLength) where b.floatChannelData![0][i] != Float(seq) { ok = false; break }
                out.append((seq, ok))
                try? await Task.sleep(for: .milliseconds(2))
            }
            return out
        }
        for seq in 0..<total {
            bridge.ingest(buffer(rate: 48_000, frames: 1024, fill: { _ in Float(seq) }))
            try await Task.sleep(for: .milliseconds(10))     // ~tap pacing, 600 ms total > the 500 ms stall
        }
        cont.finish()
        let got = await consumer.value
        XCTAssertFalse(got.isEmpty)
        XCTAssertTrue(got.allSatisfy { $0.1 }, "buffer content changed after enqueue (aliasing)")
        XCTAssertEqual(got.map { $0.0 }, got.map { $0.0 }.sorted(), "order preserved")
        // The stream discarded the oldest while stalled; pool never ran dry because dropped items return slots.
        XCTAssertGreaterThan(bridge.streamDrops, 0)
        XCTAssertEqual(bridge.drops, 0)
        XCTAssertEqual(got.last?.0, total - 1, "the newest buffer survives")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(bridge.poolFreeCount, AudioBufferPool.defaultSlots, "all slots returned")
    }

    func testPoolExhaustionDropsNewestAndCountsDrop() {
        let bridge = AudioBridge()
        bridge.sttChunkSeconds = 0
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .unbounded)
        withExtendedLifetime(stream) {}
        bridge.inputContinuation = cont     // unbounded: consumer holds everything
        bridge.resetPool(format: fmt(48_000))
        for seq in 0..<(AudioBufferPool.defaultSlots + 5) {
            bridge.ingest(buffer(rate: 48_000, frames: 1024, fill: { _ in Float(seq) }))
        }
        XCTAssertEqual(bridge.drops, 5)
        XCTAssertEqual(bridge.poolFreeCount, 0)
        withExtendedLifetime(stream) {}
    }

    func testLevelsConcurrentReadWriteDoesNotBlockOrCrash() {
        let levels = AudioLevels()
        DispatchQueue.concurrentPerform(iterations: 4000) { i in
            if i % 2 == 0 { levels.publishInput(rms: Float(i % 10) / 10, sampleTimeSec: Double(i)) } else { _ = levels.snapshot }
        }
        XCTAssertGreaterThan(levels.snapshot.inputUpdates, 0)
    }

    /// G1 #30: the production session category must allow Bluetooth HFP, or a headset mic can never be an input.
    func testSessionOptionsAllowBluetoothHFP() throws {
        XCTAssertTrue(SharedAudioEngine.sessionOptions.contains(.allowBluetooth))
        XCTAssertTrue(SharedAudioEngine.sessionOptions.contains(.defaultToSpeaker))
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .voiceChat, options: SharedAudioEngine.sessionOptions)
        XCTAssertTrue(s.categoryOptions.contains(.allowBluetooth))
    }
}
