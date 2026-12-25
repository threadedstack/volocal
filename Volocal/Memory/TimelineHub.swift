import Accelerate
import Foundation
import SQLite3

/// Each stored row's hub mean (context plan 4.10): the mean cosine of the row to all the other rows, which the gap statistic subtracts
/// so that rows that are near everything stop topping every query. With unit vectors `v` the sum of cosines of row `r` to every other row
/// is `v_r · Σ − 1`, with `Σ` the sum of all stored turn vectors of the model. So the whole state is one running sum `Σ` of the model's
/// dimension and a count: added on write, subtracted on delete, dropped by Erase (it lives in `meta`), and rebuilt from the stored vectors
/// when it does not match them (another embedding model, a crash between a write and its sum).
extension TimelineStore {
    struct HubSum: Equatable, Sendable {
        var sum: [Double]
        var count: Int
    }

    private func hubKey(_ model: String) -> String { "hub.\(model)" }

    private func readHub(_ model: String) -> HubSum? {
        guard let s = try? statement("SELECT value FROM meta WHERE key = ?") else { return nil }
        defer { sqlite3_reset(s) }
        bind(s, 1, hubKey(model))
        guard sqlite3_step(s) == SQLITE_ROW, let raw = text(s, 0), let sep = raw.firstIndex(of: ":"),
              let count = Int(raw[..<sep]), let data = Data(base64Encoded: String(raw[raw.index(after: sep)...])) else { return nil }
        let sum = data.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
        return HubSum(sum: sum, count: count)
    }

    private func writeHub(_ model: String, _ hub: HubSum) throws {
        let s = try statement("INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)")
        bind(s, 1, hubKey(model))
        bind(s, 2, "\(hub.count):" + hub.sum.withUnsafeBytes { Data($0).base64EncodedString() })
        try step(s)
        hubCache[model] = hub
    }

    /// Adds and removes one row's vector from the running sum (a replaced vector takes its old one out first).
    func hubAdjust(model: String, removing old: [Float]?, adding new: [Float]?) throws {
        guard old != nil || new != nil else { return }
        let dim = (new ?? old)!.count
        var hub = hubCache[model] ?? readHub(model) ?? HubSum(sum: [Double](repeating: 0, count: dim), count: 0)
        guard hub.sum.count == dim else { hubCache[model] = nil; hubChecked.remove(model); return }   // another size: rebuilt when read
        if let old { for i in 0..<dim { hub.sum[i] -= Double(old[i]) }; hub.count -= 1 }
        if let new { for i in 0..<dim { hub.sum[i] += Double(new[i]) }; hub.count += 1 }
        try writeHub(model, hub)
    }

    /// The running sum for `model`. The first read in a process checks it against the stored vectors' count and rebuilds it from them when it
    /// differs (another embedding model, a file from before the sums); a write and its sum share one transaction, so after that check the
    /// sum is trusted and a turn does not count the rows.
    func hubSum(model: String, dim: Int) throws -> HubSum {
        if hubChecked.contains(model), let hub = hubCache[model] ?? readHub(model), hub.sum.count == dim { hubCache[model] = hub; return hub }
        let actual = turnVectorCount(model: model, dim: dim)
        if let hub = hubCache[model] ?? readHub(model), hub.count == actual, hub.sum.count == dim { hubCache[model] = hub; hubChecked.insert(model); return hub }
        return try rebuildHub(model: model, dim: dim)
    }

    /// Adds every stored turn vector of `model` again from nothing (a different embedding model, or a sum that no longer matches).
    @discardableResult
    func rebuildHub(model: String, dim: Int) throws -> HubSum {
        let s = try statement("SELECT vec FROM vectors WHERE model = ? AND kind = 'turn' AND dim = ?")
        defer { sqlite3_reset(s) }
        bind(s, 1, model); sqlite3_bind_int64(s, 2, Int64(dim))
        var hub = HubSum(sum: [Double](repeating: 0, count: dim), count: 0)
        let bytes = dim * MemoryLayout<Float>.size
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("hub rebuild") }
            guard Int(sqlite3_column_bytes(s, 0)) == bytes, let blob = sqlite3_column_blob(s, 0) else { continue }
            let p = blob.assumingMemoryBound(to: Float.self)
            for i in 0..<dim { hub.sum[i] += Double(p[i]) }
            hub.count += 1
        }
        try writeHub(model, hub)
        return hub
    }

    /// Forgets the cached sums (tests: the next read goes to `meta`).
    func dropHubCache() { hubCache = [:]; hubChecked = [] }

    func turnVectorCount(model: String, dim: Int) -> Int {
        guard let s = try? statement("SELECT COUNT(*) FROM vectors WHERE model = ? AND kind = 'turn' AND dim = ?") else { return 0 }
        defer { sqlite3_reset(s) }
        bind(s, 1, model); sqlite3_bind_int64(s, 2, Int64(dim))
        return sqlite3_step(s) == SQLITE_ROW ? Int(sqlite3_column_int64(s, 0)) : 0
    }
}
