import Foundation
import os

/// Shared logging identity. Every `Logger` in the app uses this subsystem so the
/// on-device harness can export all app logs via `OSLogStore`.
enum VLog {
    static let subsystem = "com.threadedstack.volocal"

    static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }
}
