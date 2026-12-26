import Foundation
import LlamaSwift

private let logger = VLog.logger("llama")

/// llama.cpp's and ggml's own log (the Metal backend's command-buffer errors, graph allocation failures, memory-module errors) goes to
/// stderr by default, where the app log never sees it, so a `llama_decode` failure carried only its return code. Warnings and errors
/// are routed into the app log; continuation lines (`GGML_LOG_LEVEL_CONT`) take the level of the line before.
enum LlamaLog {
    /// Complete lines in, one app-log line out. `level` is `ggml_log_level`: 3 warn, 4 error, 5 continue the previous line.
    final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var last: Int32 = 2
        private var pending = ""
        private let emit: (Int32, String) -> Void
        init(emit: @escaping (Int32, String) -> Void) { self.emit = emit }

        /// One step under one lock: the level decides (warnings and errors and their continuations are kept; info, debug and
        /// continuations of those are dropped) and only an admitted line has its text made, so the hot path allocates nothing for
        /// dropped lines and a continuation always takes the level of the line before it. Complete lines go out after the lock.
        func feed(level: Int32, text: () -> String) {
            var lines: [(Int32, String)] = []
            lock.lock()
            if level != 5 { last = level }
            if last >= 3 {
                pending += text()
                while let nl = pending.firstIndex(of: "\n") {
                    let line = String(pending[..<nl]).trimmingCharacters(in: .whitespaces)
                    pending.removeSubrange(...nl)
                    if !line.isEmpty { lines.append((last, line)) }
                }
            }
            lock.unlock()
            for (l, line) in lines { emit(l, line) }
        }

        func feed(level: Int32, text: String) { feed(level: level) { text } }
    }

    static let sink = Sink { level, line in
        if level >= 4 { logger.error("[llama] \(line)") } else { logger.warning("[llama] \(line)") }
    }

    private static let installLock = NSLock()
    nonisolated(unsafe) private static var installed = false

    /// Installs the routing once; call before the first backend use.
    static func install() {
        installLock.lock(); defer { installLock.unlock() }
        guard !installed else { return }
        installed = true
        llama_log_set({ level, text, _ in
            guard let text else { return }
            LlamaLog.sink.feed(level: Int32(level.rawValue)) { String(cString: text) }
        }, nil)
    }
}
