import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Bounded LRU of JPEG encodings keyed by image id and quality, so a frame is encoded once however many
/// requests (race, failover, later turns) carry it. Bounded by total bytes.
final class JPEGCache: @unchecked Sendable {
    /// 16 MB holds the JPEGs of the whole frame window (60 frames of 512 px at ~100 KB at most = ~6 MB) and a few captures.
    static let shared = JPEGCache(limitBytes: 16 * 1024 * 1024)

    private struct Key: Hashable { let id: UUID; let q: Int }
    private let lock = NSLock()
    private let limit: Int
    private var map: [Key: Data] = [:]
    private var order: [Key] = []      // least recent first
    private var bytes = 0
    private(set) var encodeCount = 0

    init(limitBytes: Int) { limit = limitBytes }

    var count: Int { lock.lock(); defer { lock.unlock() }; return map.count }
    var totalBytes: Int { lock.lock(); defer { lock.unlock() }; return bytes }
    var encodes: Int { lock.lock(); defer { lock.unlock() }; return encodeCount }

    func data(for image: VisionImage, quality: Double) -> Data? {
        let key = Key(id: image.id, q: Int((quality * 100).rounded()))
        lock.lock()
        if let hit = map[key] {
            order.removeAll { $0 == key }; order.append(key)
            lock.unlock()
            return hit
        }
        lock.unlock()
        guard let d = image.encodeJPEG(quality: quality) else { return nil }
        lock.lock(); defer { lock.unlock() }
        encodeCount += 1
        if map[key] == nil {
            map[key] = d; order.append(key); bytes += d.count
            while bytes > limit, order.count > 1 {
                let old = order.removeFirst()
                if let v = map.removeValue(forKey: old) { bytes -= v.count }
            }
        }
        return d
    }

    func removeAll() { lock.lock(); map = [:]; order = []; bytes = 0; lock.unlock() }
}

extension VisionImage {
    /// JPEG of this image (spec 4H remote transport), cached per image id so it is encoded once.
    func jpegData(quality: Double = 0.8) -> Data? { JPEGCache.shared.data(for: self, quality: quality) }

    /// The `data:image/jpeg;base64,...` URL an OpenAI-compatible server takes.
    func jpegDataURL(quality: Double = 0.8) -> String? {
        jpegData(quality: quality).map { "data:image/jpeg;base64," + $0.base64EncodedString() }
    }

    fileprivate func encodeJPEG(quality: Double) -> Data? {
        guard let provider = CGDataProvider(data: rgb as CFData) else { return nil }
        guard let cg = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3,
                               space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: max(0, min(1, quality))] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
