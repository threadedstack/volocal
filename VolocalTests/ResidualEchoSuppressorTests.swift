import XCTest
import AVFoundation
@testable import Volocal

// target: sim
/// The residual echo suppressor on the post-AEC mic path: nothing is touched while nothing plays, a block under the
/// barge-in gate's level fades out while the assistant speaks, a block that clears it passes unchanged.
final class ResidualEchoSuppressorTests: XCTestCase {
    private let settings = ResidualEchoSuppressor.Settings()
    private let rate = 48_000.0

    private func tone(rms: Float, frames: Int = 480) -> [Float] {
        let amplitude = rms * Float(2.0).squareRoot()
        return (0..<frames).map { i -> Float in
            let phase = 2 * Double.pi * 300 * Double(i) / 48_000
            return amplitude * Float(sin(phase))
        }
    }
    private func level(_ x: [Float]) -> Float { x.withUnsafeBufferPointer { AudioLevels.normalized(rms: AudioLevels.rms($0.baseAddress!, count: x.count)) } }

    func testNothingQueuedPassesEverything() {
        XCTAssertNil(ResidualEchoSuppressor.threshold(held: 0, queued: false, duckDrop: 0, settings: settings))
        XCTAssertNil(ResidualEchoSuppressor.threshold(held: 0.9, queued: false, duckDrop: 0, settings: settings), "after the reply ends the user's words are not held to the output's level")
        XCTAssertEqual(ResidualEchoSuppressor.threshold(held: 0.9, queued: false, audibleNow: true, duckDrop: 0, settings: settings)!, 0.9 - settings.margin, accuracy: 1e-5, "still audible: held to the output")
    }

    func testThresholdFollowsHeldOutputAndSpeechLevel() {
        let speech = ResidualEchoSuppressor.speechLevel
        XCTAssertGreaterThan(speech, 1, "the loudness stage plays speech past the top of the map: the bar follows the real level")
        XCTAssertEqual(ResidualEchoSuppressor.threshold(held: 1, queued: true, duckDrop: 0, settings: settings)!, speech - settings.margin, accuracy: 1e-5, "the meter saturates at 1: the speech level is the reference")
        XCTAssertEqual(ResidualEchoSuppressor.threshold(held: 1.3, queued: true, duckDrop: 0, settings: settings)!, 1.3 - settings.margin, accuracy: 1e-5)
        // The first blocks of a reply: the meter has not risen, the queued audio sets the bar.
        XCTAssertEqual(ResidualEchoSuppressor.threshold(held: 0.06, queued: true, duckDrop: 0, settings: settings)!, speech - settings.margin, accuracy: 1e-5)
        // Ducked: the bar falls with the playback.
        XCTAssertEqual(ResidualEchoSuppressor.threshold(held: 0, queued: true, duckDrop: 0.4, settings: settings)!, speech - 0.4 - settings.margin, accuracy: 1e-5)
        // The meter still remembers the loud output for its hold: the ducked playback sets the bar, not the memory.
        XCTAssertEqual(ResidualEchoSuppressor.threshold(held: 1, queued: true, duckDrop: 0.4, settings: settings)!, speech - 0.4 - settings.margin, accuracy: 1e-5)
        // Ducked far down: the floor is the lower bound.
        XCTAssertEqual(ResidualEchoSuppressor.threshold(held: 0, queued: true, duckDrop: 0.95, settings: settings)!, settings.floor, accuracy: 1e-5)
    }

    func testResidualUnderTheGateIsRemovedAndAVoiceOverItPasses() {
        var s = ResidualEchoSuppressor()
        let threshold = ResidualEchoSuppressor.threshold(held: 1, queued: true, duckDrop: 0, settings: settings)
        // A residual burst measured at 0.6 on the level map (the leak seen on the iPhone) is under the bar (speech level less the margin, 0.95).
        let residualRMS = powf(10, (0.6 * 50 - 60) / 20)
        var out: [Float] = []
        for _ in 0..<5 {
            var block = tone(rms: residualRMS)
            XCTAssertLessThan(level(block), threshold!)
            s.process(&block, frames: block.count, sampleRate: rate, level: level(block), threshold: threshold)
            out = block
        }
        XCTAssertLessThan(level(out), 0.15, "the burst is gone")
        XCTAssertEqual(s.gain, 0, accuracy: 1e-6)
        // A voice at 1.0 clears the bar: the gate opens within the 1 ms ramp and the block is the voice.
        let voiceRMS = powf(10, (1.0 * 50 - 60) / 20)
        var voice = tone(rms: voiceRMS)
        let original = voice
        s.process(&voice, frames: voice.count, sampleRate: rate, level: level(original), threshold: threshold)
        XCTAssertEqual(s.gain, 1, accuracy: 1e-6)
        XCTAssertEqual(level(voice), level(original), accuracy: 0.06)
    }

    func testEchoJustOverTheClampedBarIsRemovedNow() {
        var s = ResidualEchoSuppressor()
        let threshold = ResidualEchoSuppressor.threshold(held: 1, queued: true, duckDrop: 0, settings: settings)
        // The echo loopback of the x03 check reaches 0.86 on the map: over the old bar (1 less the margin, 0.85), under the speech level's.
        var block = tone(rms: powf(10, (0.86 * 50 - 60) / 20))
        for _ in 0..<5 {
            block = tone(rms: powf(10, (0.86 * 50 - 60) / 20))
            s.process(&block, frames: block.count, sampleRate: rate, level: AudioLevels.normalizedUncapped(rms: powf(10, (0.86 * 50 - 60) / 20)), threshold: threshold)
        }
        XCTAssertLessThan(level(block), 0.15)
    }

    /// Through the bridge: the recogniser's chunk and the published level are suppressed while the assistant speaks, the gate's
    /// peak ring still holds the block as the canceller delivered it, and with the suppressor off the mic is untouched.
    func testBridgeSuppressesPublishedLevelButNotTheGateDetector() throws {
        let bridge = AudioBridge()
        let fmt = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        func feed(_ rms: Float, blocks: Int) throws {
            for _ in 0..<blocks {
                let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 480))
                buf.frameLength = 480
                let t = tone(rms: rms)
                for i in 0..<480 { buf.floatChannelData![0][i] = t[i] }
                bridge.ingest(buf)
            }
        }
        let burst = powf(10, (0.6 * 50 - 60) / 20)
        try feed(burst, blocks: 10)   // nothing suppressing: the level is the burst's
        XCTAssertEqual(bridge.levels.snapshot.input, 0.6, accuracy: 0.03)
        bridge.echoSuppression = settings
        bridge.isSpeaking = true
        try feed(burst, blocks: 10)
        XCTAssertLessThan(bridge.levels.snapshot.input, 0.15)
        XCTAssertEqual(bridge.levels.inputPeak(window: 0.5), 0.6, accuracy: 0.03)
    }

    /// Injected audio is never touched, whatever state the mic fade is in, and the recogniser's chunk carries the suppressed mic.
    func testInjectedAudioIsUntouchedAndAECOffLeavesTheMic() throws {
        let bridge = AudioBridge()
        let fmt = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        func buffer(_ rms: Float) throws -> AVAudioPCMBuffer {
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 480))
            buf.frameLength = 480
            let t = tone(rms: rms)
            for i in 0..<480 { buf.floatChannelData![0][i] = t[i] }
            return buf
        }
        let burst = powf(10, (0.6 * 50 - 60) / 20)
        bridge.echoSuppression = settings
        bridge.isSpeaking = true
        for _ in 0..<5 { bridge.ingest(try buffer(burst)) }      // the mic fade is now closed
        let injected = try buffer(0.2)
        let before = Array(UnsafeBufferPointer(start: injected.floatChannelData![0], count: 480))
        bridge.ingestInjected(injected, yieldToSTT: false)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: injected.floatChannelData![0], count: 480)), before)
        // AEC off: the mic is untouched while the assistant speaks.
        bridge.echoSuppression = nil
        let mic = try buffer(burst)
        let micBefore = Array(UnsafeBufferPointer(start: mic.floatChannelData![0], count: 480))
        bridge.ingest(mic)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: mic.floatChannelData![0], count: 480)), micBefore)
    }
}
