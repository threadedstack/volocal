import Foundation

/// What the estimator predicted for the loaded model against what the load measured (`[mem] est= actual=`).
struct LoadEstimateReport: Sendable {
    var estimateMB: Double
    var actualMB: Double
    var errorPercent: Double?
    var arch: String
    var source: String
    var json: [String: Any] {
        ["estMB": estimateMB, "actualMB": actualMB, "errorPercent": errorPercent ?? NSNull(), "arch": arch, "source": source]
    }
}

/// Residency events the LLM provider reports so the manager's `ModelLoadState` follows background parking.
enum LLMResidencyEvent: Sendable { case parked, reloading, resident, failed(String) }
