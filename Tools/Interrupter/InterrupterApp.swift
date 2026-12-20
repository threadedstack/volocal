import SwiftUI
import AVFoundation

/// Test tool for G1 #9. Not part of the product: launching it (via `devicectl device process launch`) takes the
/// foreground and activates a non-mixable `.playback` audio session, so the OS delivers a REAL
/// `AVAudioSession.interruptionNotification` to Volocal. Plays a quiet tone for `--seconds N` (default 6), then exits.
@main
struct InterrupterApp: App {
    @State private var status = "starting"
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Text("Volocal Interrupter").font(.title2)
                Text(status).font(.body.monospaced())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task { await run() }
        }
    }

    @MainActor private func run() async {
        let args = CommandLine.arguments
        var seconds = 6.0
        if let i = args.firstIndex(of: "--seconds"), i + 1 < args.count, let s = Double(args[i + 1]) { seconds = s }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
            let player = try AVAudioPlayer(data: Self.tone(seconds: seconds))
            player.volume = 0.2
            player.play()
            status = "playing \(Int(seconds))s"
            NSLog("[interrupter] playing seconds=%f", seconds)
            try await Task.sleep(for: .seconds(seconds))
            player.stop()
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            status = "done"
            NSLog("[interrupter] done")
        } catch {
            status = "error \(error)"
            NSLog("[interrupter] error %@", "\(error)")
        }
    }

    /// 16-bit mono 22.05 kHz WAV, 440 Hz.
    static func tone(seconds: Double) -> Data {
        let rate = 22050, n = Int(seconds * Double(rate))
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + n * 2)); d.append("WAVEfmt ".data(using: .ascii)!)
        u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(UInt32(n * 2))
        for i in 0..<n { u16(UInt16(bitPattern: Int16(sin(2 * .pi * 440 * Double(i) / Double(rate)) * 12000))) }
        return d
    }
}
