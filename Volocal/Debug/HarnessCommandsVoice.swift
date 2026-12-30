#if DEBUG
import AVFoundation
import Foundation

/// Companion voice harness (docs/ai/companion-voice-plan.md): the shared WAV writer of `tts_capture`.
@MainActor
enum HarnessCommandsVoice {
    /// Writes 24 kHz mono float samples to `Documents/harness/outbox/<name>.wav`.
    static func writeWav(_ samples: [Float], sampleRate: Double, name: String) throws {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("harness/outbox")
        let url = dir.appendingPathComponent("\(name).wav")
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(max(samples.count, 1))) else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { if let b = $0.baseAddress { buf.floatChannelData![0].update(from: b, count: samples.count) } }
        try? FileManager.default.removeItem(at: url)
        let f = try AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try f.write(from: buf)
    }
}
#endif
