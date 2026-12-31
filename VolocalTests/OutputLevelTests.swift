import XCTest
import AVFoundation
@testable import Volocal

/// AU02: output RMS meter fed by the output tap, and the TTS playback-rate bounds.
// target: sim
final class OutputLevelTests: XCTestCase {
    private func block(_ frames: Int, amp: Float, freq: Double = 440, rate: Double = 48_000) -> [Float] {
        (0..<frames).map { amp * Float(sin(2 * Double.pi * freq * Double($0) / rate)) }
    }

    private func feed(_ m: OutputLevelMeter, _ samples: [Float], rate: Double = 48_000) {
        samples.withUnsafeBufferPointer { m.process($0.baseAddress!, frames: samples.count, sampleRate: rate) }
    }

    /// Stub scheduler: pushes known buffers through the meter exactly as the output tap would.
    func testOutputLevelTracksAmplitude() {
        let levels = AudioLevels()
        let meter = OutputLevelMeter(levels: levels)
        let amps: [Float] = [0.01, 0.05, 0.2, 0.7]
        var seen: [Float] = []
        for a in amps {
            feed(meter, block(1600, amp: a))
            seen.append(levels.output)
            XCTAssertEqual(levels.snapshot.outputRMS, a / Float(2).squareRoot(), accuracy: a * 0.02)
        }
        XCTAssertEqual(seen, seen.sorted())
        XCTAssertGreaterThan(seen.last!, seen.first!)
        feed(meter, [Float](repeating: 0, count: 1600))
        XCTAssertEqual(levels.output, 0)
    }

    func testAudibleSpanExcludesLeadingAndTrailingSilence() {
        var t = AudibleSpanTracker(sampleRate: 24_000)
        t.feed([Float](repeating: 0, count: 24_000))            // 1 s silence
        t.feed(block(24_000 / 2, amp: 0.3))                     // 0.5 s speech
        t.feed([Float](repeating: 0, count: 24_000))            // 1 s silence
        XCTAssertEqual(t.spanMs, 500, accuracy: 40)
        XCTAssertEqual(AudibleSpanTracker(sampleRate: 24_000).spanMs, 0)
    }

    func testRisesOnlyDuringSpeechAndReturnsToZero() {
        let levels = AudioLevels()
        let meter = OutputLevelMeter(levels: levels)
        var trace: [Float] = []
        for _ in 0..<5 { feed(meter, [Float](repeating: 0, count: 1600)); trace.append(levels.output) }
        for _ in 0..<10 { feed(meter, block(1600, amp: 0.3)); trace.append(levels.output) }
        for _ in 0..<5 { feed(meter, [Float](repeating: 0, count: 1600)); trace.append(levels.output) }
        XCTAssertTrue(trace[0..<5].allSatisfy { $0 == 0 })
        XCTAssertTrue(trace[5..<15].allSatisfy { $0 > 0.5 })
        XCTAssertTrue(trace[15..<20].allSatisfy { $0 == 0 })
    }

    func testMutedMeterReportsSilenceForPrimingSignal() {
        let levels = AudioLevels()
        let meter = OutputLevelMeter(levels: levels)
        meter.setMuted(true)
        feed(meter, block(1600, amp: 0.3))
        XCTAssertEqual(levels.output, 0)
        meter.setMuted(false)
        feed(meter, block(1600, amp: 0.3))
        XCTAssertGreaterThan(levels.output, 0.5)
    }

    func testPublishRateIsAbout30HzForVariousBlockSizes() {
        for (frames, expected) in [(1600, 30.0), (4800, 30.0), (480, 30.0), (1024, 30.0)] {
            let levels = AudioLevels()
            let meter = OutputLevelMeter(levels: levels)
            let seconds = 4.0
            let blocks = Int(seconds * 48_000) / frames
            let b = block(frames, amp: 0.2)
            for _ in 0..<blocks { feed(meter, b) }
            let hz = Double(levels.snapshot.outputUpdates) / (Double(blocks * frames) / 48_000)
            XCTAssertEqual(hz, expected, accuracy: 1.5, "block \(frames)")
        }
    }

    func testLargeBlockIsSplitIntoWindowsAndEndsOnLastWindow() {
        let levels = AudioLevels()
        let meter = OutputLevelMeter(levels: levels)
        // 3 windows: loud, loud, silent -> the final published level is the last window (0).
        feed(meter, block(3200, amp: 0.5) + [Float](repeating: 0, count: 1600))
        XCTAssertEqual(levels.snapshot.outputUpdates, 3)
        XCTAssertEqual(levels.output, 0)
    }

    func testSixteenAndTwentyFourKHz() {
        let levels = AudioLevels()
        let meter = OutputLevelMeter(levels: levels)
        feed(meter, block(800, amp: 0.4, rate: 24_000), rate: 24_000)
        XCTAssertEqual(levels.snapshot.outputUpdates, 1)
        XCTAssertEqual(OutputLevelMeter.windowFrames(sampleRate: 16_000), 533)
    }

    func testClearOutputAndInputResetKeepOutput() {
        let levels = AudioLevels()
        let meter = OutputLevelMeter(levels: levels)
        feed(meter, block(1600, amp: 0.5))
        XCTAssertGreaterThan(levels.output, 0)
        levels.reset()   // mic restart
        XCTAssertGreaterThan(levels.output, 0)
        levels.clearOutput()
        XCTAssertEqual(levels.output, 0)
        XCTAssertEqual(levels.snapshot.outputRMS, 0)
    }

    // MARK: Rate bounds

    func testRateClampBounds() {
        XCTAssertEqual(SharedAudioEngine.clampRate(0.1), 0.75)
        XCTAssertEqual(SharedAudioEngine.clampRate(9), 1.5)
        XCTAssertEqual(SharedAudioEngine.clampRate(1.3), 1.3, accuracy: 1e-9)
        XCTAssertEqual(SharedAudioEngine.clampRate(.nan), 1.0)
        XCTAssertEqual(SharedAudioEngine.rateRange, 0.75...1.5)
    }

    @MainActor
    func testPlaybackRateClampsAndDrivesDuration() {
        let engine = SharedAudioEngine()
        engine.playbackRate = 5
        XCTAssertEqual(engine.playbackRate, 1.5)
        engine.playbackRate = 0.2
        XCTAssertEqual(engine.playbackRate, 0.75)
        engine.playbackRate = 1.3
        XCTAssertEqual(SharedAudioEngine.playbackDuration(frames: 24_000, sampleRate: 24_000, rate: engine.playbackRate), 1 / 1.3, accuracy: 1e-6)
    }

    @MainActor
    func testRateAppliesToTimePitchNodeOnLiveEngine() {
        let engine = SharedAudioEngine()
        engine.start()
        defer { engine.stop() }
        engine.playbackRate = 1.3
        XCTAssertEqual(engine.debugTimePitchRate, 1.3, accuracy: 1e-4)
        XCTAssertEqual(engine.debugTimePitchPitch, 150, accuracy: 1e-4)   // the companion effect lifts the voice by 150 cents
        engine.companionEffect = false
        XCTAssertEqual(engine.debugTimePitchPitch, 0, accuracy: 1e-4)     // effect off: pitch preserved
        engine.companionEffect = true
        engine.restartEngine(reason: "test")
        XCTAssertEqual(engine.debugTimePitchRate, 1.3, accuracy: 1e-4)  // survives a rebuild
        XCTAssertTrue(engine.isOutputTapInstalled)
        engine.restartEngine(reason: "test2")                            // idempotent re-install, no NSException
        XCTAssertTrue(engine.isOutputTapInstalled)
    }

    @MainActor
    func testStopPlaybackWithStoppedEngineStillSilencesLevel() {
        let engine = SharedAudioEngine()
        engine.bridge.levels.publishOutput(rms: 0.3)
        engine.stopPlayback()
        XCTAssertEqual(engine.bridge.levels.output, 0)
    }
}
