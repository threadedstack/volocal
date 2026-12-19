import Foundation
import os

/// Shared logging identity. Every logger in the app comes from `VLog.logger(_:)` so that
/// (a) every interpolated field is `privacy: .public` (OSLog otherwise redacts dynamic strings
/// to `<private>` when read back through `OSLogStore`), and (b) in DEBUG each line is also
/// appended to the per-launch file sink (`Documents/harness/logs/<launchID>.log`) so evidence
/// survives `terminate`, crash and relaunch. Never construct `os.Logger` directly (lint:
/// `scripts/lint-logging.sh`).
enum VLog {
    static let subsystem = "com.threadedstack.volocal"

    static func logger(_ category: String) -> VLogger {
        VLogger(category: category)
    }
}

struct VLogger: Sendable {
    let category: String
    private let logger: Logger

    init(category: String) {
        self.category = category
        self.logger = Logger(subsystem: VLog.subsystem, category: category)
    }

    func debug(_ message: @autoclosure () -> String) {
        #if DEBUG
        emit(.debug, "DEBUG", message())
        #endif
    }
    func info(_ message: @autoclosure () -> String) { emit(.info, "INFO", message()) }
    func warning(_ message: @autoclosure () -> String) { emit(.default, "WARN", message()) }
    func error(_ message: @autoclosure () -> String) { emit(.error, "ERROR", message()) }

    private func emit(_ level: OSLogType, _ label: String, _ message: String) {
        #if DEBUG
        logger.log(level: level, "\(message, privacy: .public)")
        #else
        // Release: dynamic text (transcripts, prompts, LLM output) stays redacted.
        logger.log(level: level, "\(message, privacy: .private)")
        #endif
        #if DEBUG
        // `debug` lines are per-token/per-chunk volume; they stay OSLog-only.
        if level != .debug { FileLogSink.shared.append(category: category, level: label, message: message) }
        #endif
    }
}
