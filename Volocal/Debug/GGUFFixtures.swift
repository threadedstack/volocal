#if DEBUG
import Foundation

/// Hand-crafted GGUF files for the hostile-input tests (A04b): valid magic with absurd counts, unknown
/// architecture, tensors outside the file, truncated and header-corrupt copies of a real model.
struct GGUFBuilder {
    enum Value { case string(String), u32(UInt32), strings([String]) }
    struct Tensor { var name: String; var dims: [UInt64]; var type: UInt32; var offset: UInt64 }

    var version: UInt32 = 3
    var kvs: [(String, Value)] = []
    var tensors: [Tensor] = []
    var kvCountOverride: UInt64?
    var tensorCountOverride: UInt64?
    var rawStringLengthOverride: UInt64?   // written instead of the real length of the FIRST string value
    /// Bytes of tensor data appended after the (aligned) header.
    var dataBytes = 0

    private func u32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }
    private func u64(_ v: UInt64) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 8) }
    private func str(_ s: String, lenOverride: UInt64? = nil) -> Data {
        u64(lenOverride ?? UInt64(s.utf8.count)) + Data(s.utf8)
    }

    func build() -> Data {
        var d = Data("GGUF".utf8)
        d += u32(version)
        d += u64(tensorCountOverride ?? UInt64(tensors.count))
        d += u64(kvCountOverride ?? UInt64(kvs.count))
        var overrideUsed = false
        for (k, v) in kvs {
            d += str(k)
            switch v {
            case .string(let s):
                d += u32(8)
                if !overrideUsed, let o = rawStringLengthOverride { overrideUsed = true; d += str(s, lenOverride: o) } else { d += str(s) }
            case .u32(let n): d += u32(4) + u32(n)
            case .strings(let a): d += u32(9) + u32(8) + u64(UInt64(a.count)); for s in a { d += str(s) }
            }
        }
        for t in tensors {
            d += str(t.name) + u32(UInt32(t.dims.count))
            for x in t.dims { d += u64(x) }
            d += u32(t.type) + u64(t.offset)
        }
        let pad = (32 - d.count % 32) % 32
        d += Data(repeating: 0, count: pad + dataBytes)
        return d
    }

    /// A structurally valid file with an architecture llama.cpp does not know.
    static func unknownArch() -> GGUFBuilder {
        var b = GGUFBuilder()
        b.kvs = [("general.architecture", .string("volocalnotreal")), ("general.name", .string("fixture"))]
        return b
    }
}

enum GGUFFixtures {
    static var directory: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("harness/gguf-fixtures", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static let kinds = ["unknown-arch", "huge-kv-count", "huge-tensor-count", "huge-string", "tensor-out-of-bounds",
                        "bad-magic", "bad-version", "truncated-real", "corrupt-header-real", "empty", "tiny"]

    /// Writes the fixture for `kind` and returns its path. `real` is a real GGUF used by the *-real kinds.
    static func write(_ kind: String, real: String?) throws -> String {
        var data: Data
        switch kind {
        case "unknown-arch": data = GGUFBuilder.unknownArch().build()
        case "huge-kv-count":
            var b = GGUFBuilder.unknownArch(); b.kvCountOverride = 1 << 60; data = b.build()
        case "huge-tensor-count":
            var b = GGUFBuilder.unknownArch(); b.tensorCountOverride = 1 << 60; data = b.build()
        case "huge-string":
            var b = GGUFBuilder.unknownArch(); b.rawStringLengthOverride = 1 << 40; data = b.build()
        case "tensor-out-of-bounds":
            var b = GGUFBuilder.unknownArch()
            b.tensors = [.init(name: "blk.0.attn_q.weight", dims: [4096, 4096], type: 12, offset: 0)]   // Q4_K 4096x4096 = 9 MB, no data
            b.dataBytes = 1024
            data = b.build()
        case "bad-magic": data = Data("NOPE".utf8) + Data(repeating: 0, count: 64)
        case "bad-version":
            var b = GGUFBuilder.unknownArch(); b.version = 99; data = b.build()
        case "empty": data = Data()
        case "tiny": data = Data("GGUF".utf8)
        case "truncated-real", "corrupt-header-real":
            guard let real, let h = FileHandle(forReadingAtPath: real) else { throw GGUFError.unreadable("no real model for \(kind)") }
            defer { try? h.close() }
            data = try h.read(upToCount: 1 << 20) ?? Data()
            if kind == "corrupt-header-real" {
                // Keep the magic, wreck version and counts: a header-corrupt copy of the real model.
                for i in 4..<24 { data[i] = 0xFF }
            }
        default: throw GGUFError.unreadable("unknown fixture kind \(kind)")
        }
        let url = directory.appendingPathComponent("\(kind).gguf")
        try data.write(to: url)
        return url.path
    }
}
#endif
