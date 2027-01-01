import Foundation
import os

private let logger = VLog.logger("mem")

/// Minimal memory budget (A00). Metric is always `phys_footprint` (jetsam's metric), never RSS.
/// `ceiling = phys_footprint + os_proc_available_memory()`, measured fresh each boot and never persisted.
/// The full estimator / classifier is D05; this exposes the primitives it needs.
enum MemoryBudget {
    /// Cold fallback when no measurement exists on an un-entitled build (decision 5c).
    static let coldFallbackCeilingBytes: UInt64 = 2_600_000_000

    // MARK: Samplers (overridable for tests)

    nonisolated(unsafe) static var footprintProvider: () -> UInt64 = systemFootprint
    nonisolated(unsafe) static var availableProvider: () -> UInt64 = systemAvailable

    static func footprint() -> UInt64 { footprintProvider() }
    static func available() -> UInt64 { availableProvider() }

    /// The app's real limit, taken once at launch before any model loads: `phys_footprint` plus `os_proc_available_memory()`.
    static let launchLimit: UInt64 = ceiling()

    /// Jetsam ceiling for this process right now: what we hold plus what the OS will still give us.
    static func ceiling() -> UInt64 { ceiling(footprint: footprint(), available: available()) }

    static func ceiling(footprint: UInt64, available: UInt64) -> UInt64 {
        // os_proc_available_memory() returns 0 when unsupported/unavailable: use the cold constant.
        guard available > 0 else { return coldFallbackCeilingBytes }
        return footprint + available
    }

    /// `phys_footprint` once it stopped moving (freed pages of a released model are returned lazily, fresh Metal
    /// buffers settle after init): sampled every `intervalMs` until three consecutive reads differ by < 0.5 MB, at
    /// most `maxMs`. Makes before/after load deltas comparable.
    static func settledFootprint(intervalMs: Int = 100, maxMs: Int = 2000, stableReads: Int = 3) async -> UInt64 {
        await settledReading(intervalMs: intervalMs, maxMs: maxMs, stableReads: stableReads).value
    }

    /// The same reading, or nil when the reads never stabilised within the limit (a value that was still moving is not a settled state).
    static func settledFootprintIfStable(intervalMs: Int = 100, maxMs: Int = 2000, stableReads: Int = 3) async -> UInt64? {
        let r = await settledReading(intervalMs: intervalMs, maxMs: maxMs, stableReads: stableReads)
        return r.stable ? r.value : nil
    }

    private static func settledReading(intervalMs: Int, maxMs: Int, stableReads: Int) async -> (value: UInt64, stable: Bool) {
        var last = footprint(), stable = 0, waited = 0
        while stable < stableReads, waited < maxMs {
            try? await Task.sleep(for: .milliseconds(intervalMs))
            waited += intervalMs
            let now = footprint()
            stable = (now > last ? now - last : last - now) < WarningShedding.measurementToleranceBytes ? stable + 1 : 0
            last = now
        }
        return (last, stable >= stableReads)
    }

    static func mb(_ bytes: UInt64) -> Double { (Double(bytes) / 1_048_576 * 10).rounded() / 10 }

    static func systemFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    static func systemAvailable() -> UInt64 { UInt64(max(0, os_proc_available_memory())) }

    // MARK: Entitlement

    /// True when the signed executable carries `com.apple.developer.kernel.increased-memory-limit`.
    /// iOS has no public entitlement API, so the embedded code-signature blob (plaintext XML) is searched.
    static let entitled: Bool = {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return false }
        return data.range(of: Data("com.apple.developer.kernel.increased-memory-limit".utf8)) != nil
    }()

    // MARK: Component deltas

    private static let lock = OSAllocatedUnfairLock(initialState: [String: UInt64]())
    private static let orderLock = OSAllocatedUnfairLock(initialState: [String]())

    /// Components in the order their loads finished (boot order, plan decision 5g: CoreML STT/TTS first, LLM last).
    static var bootOrder: [String] { orderLock.withLock { $0 } }

    /// True when both CoreML components (stt, tts) were recorded before the LLM (or no LLM was loaded).
    static func coreMLFirst(_ order: [String]) -> Bool {
        guard let s = order.firstIndex(of: "stt"), let t = order.firstIndex(of: "tts") else { return false }
        guard let l = order.firstIndex(of: "llm") else { return true }
        return s < l && t < l
    }

    /// Records the resident `phys_footprint` delta around a load (decision 5d). Negative deltas clamp to 0.
    @discardableResult
    static func measure<T>(_ component: String, _ body: () async throws -> T) async rethrows -> T {
        let before = footprint()
        // Record even when the body throws (a failed load still held memory).
        defer { recordDelta(component, before: before, after: footprint()) }
        return try await body()
    }

    static func recordDelta(_ component: String, before: UInt64, after: UInt64) {
        let delta = after > before ? after - before : 0
        lock.withLock { $0[component] = delta }
        orderLock.withLock { $0.removeAll { $0 == component }; $0.append(component) }
        logger.info("[mem] component=\(component) delta_mb=\(mb(delta)) footprint_mb=\(mb(after))")
    }

    static var componentDeltas: [String: UInt64] { lock.withLock { $0 } }

    static func resetDeltas() { lock.withLock { $0.removeAll() }; orderLock.withLock { $0.removeAll() } }

    // MARK: Peak sampler

    /// Samples `phys_footprint` every `intervalMs` (default 100) and keeps the high-water mark.
    final class PeakSampler: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (peak: UInt64(0), samples: 0))
        private let taskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        let intervalMs: Int
        let provider: () -> UInt64

        init(intervalMs: Int = 100, provider: @escaping () -> UInt64 = { MemoryBudget.footprint() }) {
            self.intervalMs = intervalMs
            self.provider = provider
        }

        var peak: UInt64 { state.withLock { $0.peak } }
        var sampleCount: Int { state.withLock { $0.samples } }
        var isRunning: Bool { taskLock.withLock { $0 != nil } }

        func sampleNow() {
            let v = provider()
            state.withLock { $0.peak = max($0.peak, v); $0.samples += 1 }
        }

        /// Starts a fresh measurement window: peak and sample count are zeroed on every start.
        func start() {
            let interval = intervalMs
            let started: Bool = taskLock.withLock { task in
                guard task == nil else { return false }
                state.withLock { $0 = (peak: 0, samples: 0) }
                task = Task.detached(priority: .utility) { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(interval))
                        guard let self else { return }
                        self.sampleNow()
                    }
                }
                return true
            }
            if started { sampleNow() }
        }

        @discardableResult
        func stop() -> UInt64 {
            taskLock.withLock { task in
                task?.cancel()
                task = nil
            }
            sampleNow()
            return peak
        }
    }

    /// Process-wide boot sampler: started at the beginning of `VoicePipeline.configure`, stopped at its end.
    static let bootSampler = PeakSampler()
    nonisolated(unsafe) static var bootCeilingBytes: UInt64 = 0
    /// Ceiling sampled with STT loaded and no LLM yet (the D05 definition; plan 5c). 0 until measured.
    nonisolated(unsafe) static var noLLMCeilingBytes: UInt64 = 0
    /// `llama_model_size` of the loaded LLM (weights; the mmap'd/Metal-wrapped weights do not show in the load delta).
    nonisolated(unsafe) static var llmModelBytes: UInt64 = 0

    /// Bytes held by the loaded LLM's prefix checkpoints (A07; heap, so they count toward phys_footprint). Updated after
    /// each turn, zeroed on unload and on a memory warning (D05).
    nonisolated(unsafe) static var llmCheckpointBytes: UInt64 = 0
    /// The loaded vision projector's footprint growth (0 when none is loaded): the context plan counts the projector itself, so it is
    /// taken out of what else is resident.
    nonisolated(unsafe) static var visionBytes: UInt64 = 0

    /// Decision 5(g): the boot peak must stay at or below this fraction of the ceiling.
    static let bootPeakLimitFraction = 0.85
    static func bootPeakPasses(peak: UInt64, ceiling: UInt64) -> Bool {
        ceiling > 0 && Double(peak) <= bootPeakLimitFraction * Double(ceiling)
    }

    /// Snapshot used by the `memory` harness command and boot logging.
    static func snapshot() -> [String: Any] {
        let fp = footprint(), av = available()
        let c = ceiling(footprint: fp, available: av)
        return [
            "footprintMB": mb(fp),
            "availableMB": mb(av),
            "ceilingMB": mb(c),
            "entitled": entitled,
            "components": componentDeltas.mapValues { mb($0) },
            "bootPeakMB": mb(bootSampler.peak),
            "bootPeakPctOfCeiling": c > 0 ? (Double(bootSampler.peak) / Double(c) * 1000).rounded() / 10 : 0,
            "bootCeilingMB": mb(bootCeilingBytes),
            "noLLMCeilingMB": mb(noLLMCeilingBytes),
            "bootOrder": bootOrder,
            "coreMLFirst": coreMLFirst(bootOrder),
            "llmModelSizeMB": mb(llmModelBytes),
            "llmCheckpointMB": mb(llmCheckpointBytes),
            "bootPeakPass": bootPeakPasses(peak: bootSampler.peak, ceiling: bootCeilingBytes),
            "physicalMemoryMB": mb(ProcessInfo.processInfo.physicalMemory),
        ]
    }
}
