import Foundation

/// Why a GGUF file was rejected before llama.cpp ever saw it (A04b, R1/R2 hardening).
enum GGUFError: Error, Equatable, LocalizedError {
    case unreadable(String)
    case tooSmall
    case badMagic
    case unsupportedVersion(UInt32)
    case tooManyKeys(UInt64)
    case tooManyTensors(UInt64)
    case stringTooLong(UInt64)
    case arrayTooLong(UInt64)
    case badValueType(UInt32)
    case duplicateKey(String)
    case truncated
    case badArchitecture
    case badAlignment(UInt32)
    case badTensor(String)
    case tensorOutOfBounds(String)
    case llamaRejected
    case knownBad(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let m): return "Cannot read the model file (\(m))"
        case .tooSmall: return "File is too small to be a GGUF model"
        case .badMagic: return "Not a GGUF file (bad magic)"
        case .unsupportedVersion(let v): return "Unsupported GGUF version \(v)"
        case .tooManyKeys(let n): return "Implausible metadata count (\(n))"
        case .tooManyTensors(let n): return "Implausible tensor count (\(n))"
        case .stringTooLong(let n): return "Metadata string of \(n) bytes exceeds the limit"
        case .arrayTooLong(let n): return "Metadata array of \(n) elements exceeds the limit"
        case .badValueType(let t): return "Unknown metadata value type \(t)"
        case .duplicateKey(let k): return "Duplicate metadata key \(k)"
        case .truncated: return "File is truncated or its header is corrupt"
        case .badArchitecture: return "Missing or invalid general.architecture"
        case .badAlignment(let a): return "Invalid alignment \(a)"
        case .badTensor(let n): return "Invalid tensor description \(n)"
        case .tensorOutOfBounds(let n): return "Tensor \(n) lies outside the file"
        case .llamaRejected: return "The model could not be loaded (unsupported architecture or corrupt data)"
        case .knownBad(let p): return "Model was marked bad after repeated failed loads (\(p))"
        }
    }
}

/// Facts the pure-Swift validator extracts while walking the header.
struct GGUFHeader: Equatable, Codable, Sendable {
    var version: UInt32
    var tensorCount: UInt64
    var kvCount: UInt64
    var architecture: String
    var name: String?
    var alignment: UInt32
    var dataOffset: UInt64
    var fileSize: UInt64
    var hasChatTemplate: Bool
    /// Architecture facts for the D05 memory estimator (nil when the header lacks the keys).
    var geometry: ModelGeometry? = nil
}

/// Pure-Swift structural validation of a GGUF file (A04b): magic, version, count sanity, bounded string and
/// array lengths, and every tensor `offset + size` inside the file. Runs BEFORE `llama_model_load_from_file`
/// so a corrupt or hostile file is rejected without ever reaching C++ code that would `abort()` on it.
enum GGUFValidator {
    static let maxKeys: UInt64 = 8192
    static let maxTensors: UInt64 = 200_000
    static let maxStringBytes: UInt64 = 16 << 20
    static let maxArrayElements: UInt64 = 16_000_000
    static let maxKeyBytes: UInt64 = 1024
    static let maxTensorNameBytes: UInt64 = 255
    static let magic: [UInt8] = [0x47, 0x47, 0x55, 0x46]   // "GGUF"

    /// (elements per block, bytes per block) for the ggml tensor types whose size we can verify. Types not
    /// listed (newer than this table) are checked for a valid start offset only.
    static let typeBlocks: [UInt32: (blck: UInt64, bytes: UInt64)] = [
        0: (1, 4), 1: (1, 2), 2: (32, 18), 3: (32, 20), 6: (32, 22), 7: (32, 24), 8: (32, 34), 9: (32, 36),
        10: (256, 84), 11: (256, 110), 12: (256, 144), 13: (256, 176), 14: (256, 210), 15: (256, 292),
        16: (256, 66), 17: (256, 74), 18: (256, 98), 19: (256, 50), 20: (32, 18), 21: (256, 110), 22: (256, 82),
        23: (256, 136), 24: (1, 1), 25: (1, 2), 26: (1, 4), 27: (1, 8), 28: (1, 8), 29: (256, 56), 30: (1, 2),
        34: (256, 54), 35: (256, 66), 39: (32, 17),
    ]

    static func validate(path: String) throws -> GGUFHeader {
        let data: Data
        do { data = try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) }
        catch { throw GGUFError.unreadable(error.localizedDescription) }
        return try data.withUnsafeBytes { try validate(bytes: $0) }
    }

    static func validate(bytes: UnsafeRawBufferPointer) throws -> GGUFHeader {
        var c = Cursor(bytes)
        guard bytes.count >= 24 else { throw GGUFError.tooSmall }
        guard Array(bytes.prefix(4)) == magic else { throw GGUFError.badMagic }
        c.pos = 4
        let version = try c.u32()
        guard version == 2 || version == 3 else { throw GGUFError.unsupportedVersion(version) }
        let tensorCount = try c.u64()
        let kvCount = try c.u64()
        guard tensorCount <= maxTensors else { throw GGUFError.tooManyTensors(tensorCount) }
        guard kvCount <= maxKeys else { throw GGUFError.tooManyKeys(kvCount) }
        // Every key needs at least 8 (len) + 4 (type) bytes, every tensor at least 8 + 4 + 8 + 4 + 8.
        guard kvCount &* 12 <= UInt64(bytes.count), tensorCount &* 32 <= UInt64(bytes.count) else { throw GGUFError.truncated }

        var arch: String?
        var name: String?
        var alignment: UInt32 = 32
        var hasTemplate = false
        var seen = Set<String>()
        var geoValues: [String: [Double]] = [:]
        var nVocab = 0
        for _ in 0..<kvCount {
            let keyLen = try c.u64()
            guard keyLen <= maxKeyBytes else { throw GGUFError.stringTooLong(keyLen) }
            let key = String(decoding: try c.take(Int(keyLen)), as: UTF8.self)
            guard seen.insert(key).inserted else { throw GGUFError.duplicateKey(key) }
            let type = try c.u32()
            switch (key, type) {
            case ("general.architecture", 8): arch = try c.string()
            case ("general.name", 8): name = try c.string()
            case ("general.alignment", 4): alignment = try c.u32()
            case ("tokenizer.chat_template", 8): hasTemplate = true; try c.skipValue(type: type)
            case (ModelGeometry.vocabKey, 9): nVocab = try c.arrayCountAndSkip()
            default:
                if ModelGeometry.wantedSuffixes.contains(where: { key.hasSuffix(".\($0)") }) {
                    geoValues[key] = try c.numbers(type: type) ?? []
                } else {
                    try c.skipValue(type: type)
                }
            }
        }
        guard let architecture = arch, (1...64).contains(architecture.utf8.count),
              architecture.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D || $0 == 0x5F || $0 == 0x2E })
        else { throw GGUFError.badArchitecture }
        guard alignment > 0, alignment & (alignment - 1) == 0, alignment <= 1 << 20 else { throw GGUFError.badAlignment(alignment) }

        struct TensorInfo { var name: String; var size: UInt64?; var offset: UInt64 }
        var infos: [TensorInfo] = []
        infos.reserveCapacity(Int(tensorCount))
        for _ in 0..<tensorCount {
            let nameLen = try c.u64()
            guard nameLen <= maxTensorNameBytes else { throw GGUFError.stringTooLong(nameLen) }
            let tname = String(decoding: try c.take(Int(nameLen)), as: UTF8.self)
            let nDims = try c.u32()
            guard (1...4).contains(nDims) else { throw GGUFError.badTensor(tname) }
            var dims: [UInt64] = []
            for _ in 0..<nDims { dims.append(try c.u64()) }
            guard dims.allSatisfy({ $0 > 0 && $0 <= (1 << 40) }) else { throw GGUFError.badTensor(tname) }
            let type = try c.u32()
            let offset = try c.u64()
            var size: UInt64?
            if let tb = typeBlocks[type] {
                guard dims[0] % tb.blck == 0 else { throw GGUFError.badTensor(tname) }
                var elems = dims[0] / tb.blck
                for d in dims.dropFirst() {
                    let (m, o) = elems.multipliedReportingOverflow(by: d)
                    guard !o else { throw GGUFError.badTensor(tname) }
                    elems = m
                }
                let (bytes, o) = elems.multipliedReportingOverflow(by: tb.bytes)
                guard !o else { throw GGUFError.badTensor(tname) }
                size = bytes
            }
            infos.append(TensorInfo(name: tname, size: size, offset: offset))
        }
        let a = UInt64(alignment)
        let dataOffset = (UInt64(c.pos) + a - 1) / a * a
        let fileSize = UInt64(bytes.count)
        guard dataOffset <= fileSize else { throw GGUFError.truncated }
        let region = fileSize - dataOffset
        for t in infos {
            guard t.offset % a == 0, t.offset <= region else { throw GGUFError.tensorOutOfBounds(t.name) }
            if let s = t.size {
                let (end, o) = t.offset.addingReportingOverflow(s)
                guard !o, end <= region else { throw GGUFError.tensorOutOfBounds(t.name) }
            }
        }
        return GGUFHeader(version: version, tensorCount: tensorCount, kvCount: kvCount, architecture: architecture,
                          name: name, alignment: alignment, dataOffset: dataOffset, fileSize: fileSize,
                          hasChatTemplate: hasTemplate,
                          geometry: ModelGeometry.build(arch: architecture, values: geoValues, nVocab: nVocab))
    }

    /// Bounds-checked little-endian reader over the mapped file.
    private struct Cursor {
        let buf: UnsafeRawBufferPointer
        var pos = 0
        init(_ b: UnsafeRawBufferPointer) { buf = b }

        mutating func take(_ n: Int) throws -> UnsafeRawBufferPointer {
            guard n >= 0, n <= buf.count - pos else { throw GGUFError.truncated }
            defer { pos += n }
            return UnsafeRawBufferPointer(rebasing: buf[pos..<(pos + n)])
        }
        mutating func u32() throws -> UInt32 {
            let b = try take(4)
            return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
        }
        mutating func u64() throws -> UInt64 {
            let b = try take(8)
            var v: UInt64 = 0
            for i in 0..<8 { v |= UInt64(b[i]) << (8 * UInt64(i)) }
            return v
        }
        mutating func string() throws -> String {
            let n = try u64()
            guard n <= GGUFValidator.maxStringBytes else { throw GGUFError.stringTooLong(n) }
            guard n <= UInt64(buf.count - pos) else { throw GGUFError.truncated }
            return String(decoding: try take(Int(n)), as: UTF8.self)
        }
        /// Element count of an array value (the array is consumed; 0 when the type is not an array).
        mutating func arrayCountAndSkip() throws -> Int {
            let save = pos
            let et = try u32()
            let n = try u64()
            pos = save
            try skipValue(type: 9)
            _ = et
            return Int(min(n, UInt64(Int32.max)))
        }
        /// Consumes a value; returns its numbers when it is a numeric scalar or numeric array, else nil.
        mutating func numbers(type: UInt32) throws -> [Double]? {
            func scalar(_ t: UInt32) throws -> Double? {
                switch t {
                case 0: return Double(try take(1)[0])
                case 1: return Double(Int8(bitPattern: try take(1)[0]))
                case 2: let b = try take(2); return Double(UInt16(b[0]) | UInt16(b[1]) << 8)
                case 3: let b = try take(2); return Double(Int16(bitPattern: UInt16(b[0]) | UInt16(b[1]) << 8))
                case 4: return Double(try u32())
                case 5: return Double(Int32(bitPattern: try u32()))
                case 6: return Double(Float(bitPattern: try u32()))
                case 7: return Double(try take(1)[0])
                case 10: return Double(try u64())
                case 11: return Double(Int64(bitPattern: try u64()))
                case 12: return Double(bitPattern: try u64())
                default: return nil
                }
            }
            if type == 9 {
                let save = pos
                let et = try u32()
                let n = try u64()
                guard n <= 4096, et != 8, et != 9 else { pos = save; try skipValue(type: 9); return nil }
                var out: [Double] = []
                for _ in 0..<n { if let v = try scalar(et) { out.append(v) } }
                return out
            }
            if let v = try scalar(type) { return [v] }
            try skipValue(type: type)
            return nil
        }
        mutating func skipValue(type: UInt32) throws {
            switch type {
            case 0, 1, 7: _ = try take(1)
            case 2, 3: _ = try take(2)
            case 4, 5, 6: _ = try take(4)
            case 10, 11, 12: _ = try take(8)
            case 8: let n = try u64(); guard n <= GGUFValidator.maxStringBytes else { throw GGUFError.stringTooLong(n) }
                guard n <= UInt64(buf.count - pos) else { throw GGUFError.truncated }
                _ = try take(Int(n))
            case 9:
                let et = try u32()
                let n = try u64()
                guard n <= GGUFValidator.maxArrayElements else { throw GGUFError.arrayTooLong(n) }
                switch et {
                case 0, 1, 7: _ = try take(Int(n))
                case 2, 3: _ = try take(Int(n) * 2)
                case 4, 5, 6: _ = try take(Int(n) * 4)
                case 10, 11, 12: _ = try take(Int(n) * 8)
                case 8:
                    guard n &* 8 <= UInt64(buf.count - pos) else { throw GGUFError.truncated }
                    for _ in 0..<n { try skipValue(type: 8) }
                default: throw GGUFError.badValueType(et)   // nested arrays are not valid GGUF
                }
            default: throw GGUFError.badValueType(type)
            }
        }
    }
}
