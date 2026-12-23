import Foundation

/// A cache bounded by entry count and by total bytes, evicting the oldest insertion first. Not thread-safe: callers lock.
struct BoundedCache<Value> {
    let maxCount: Int
    let maxBytes: Int
    private let sizeOf: (Value) -> Int
    private var map: [String: Value] = [:]
    private var order: [String] = []
    private(set) var bytes = 0

    init(maxCount: Int, maxBytes: Int, sizeOf: @escaping (Value) -> Int) {
        self.maxCount = maxCount; self.maxBytes = maxBytes; self.sizeOf = sizeOf
    }

    var count: Int { map.count }
    subscript(key: String) -> Value? { map[key] }

    mutating func set(_ key: String, _ value: Value) {
        if let old = map[key] { bytes -= sizeOf(old); order.removeAll { $0 == key } }
        map[key] = value; order.append(key); bytes += sizeOf(value)
        while (map.count > maxCount || bytes > maxBytes), order.count > 1 {
            let k = order.removeFirst()
            if let v = map.removeValue(forKey: k) { bytes -= sizeOf(v) }
        }
    }

    mutating func removeAll() { map = [:]; order = []; bytes = 0 }
}
