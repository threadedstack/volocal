import CoreGraphics
import Foundation
import ImageIO

/// Camera mode (spec 4H): what makes the AI see.
enum CameraMode: String, Codable, CaseIterable, Sendable {
    case off
    /// The model decides to look (`[look]`), one image per request.
    case onRequest
    /// A frame every `intervalMs`; each user turn carries the frames since the previous reply.
    case continuous
}

enum CameraPosition: String, Codable, CaseIterable, Sendable {
    case front, back
}

/// Longest side, in pixels, an image is downscaled to before the AI sees it (spec 4H "Image sizes").
enum VisionImageSize {
    /// On-request capture: up to ~256 image tokens on Qwen3.5.
    static let request = 512
    /// Continuous frame (spec 4H "Image sizes"): 256 px, about 64 image tokens on Qwen3.5 (48 for 4:3); on-request images stay 512 px.
    static let frame = 256
    /// Image tokens one frame of `frame` px takes before any has been measured (16 px patches, 2x2 merge, 4:3): 16 x 12.
    static let frameTokensEstimate = (frame / 32) * (frame * 3 / 4 / 32)
}

/// One image the AI sees (spec 4H): an on-request capture, a continuous frame or a test fixture, already
/// downscaled, as packed 8-bit RGB (`width * height * 3` bytes, row-major, no padding) — the layout
/// `mtmd_bitmap_init` takes. Identity is `id`: it keys cached embeddings and prompt-prefix reuse, so two
/// images with equal pixels but different ids are different images.
struct VisionImage: Identifiable, Codable, Sendable, Hashable {
    let id: UUID
    let width: Int
    let height: Int
    let rgb: Data
    /// Monotonic capture time (`ProcessInfo.systemUptime`), used to pick frames for a turn.
    let capturedAt: TimeInterval

    init(id: UUID = UUID(), width: Int, height: Int, rgb: Data, capturedAt: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        precondition(rgb.count == width * height * 3, "VisionImage: rgb must be width*height*3 bytes")
        self.id = id
        self.width = width
        self.height = height
        self.rgb = rgb
        self.capturedAt = capturedAt
    }

    static func == (a: VisionImage, b: VisionImage) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    /// True while the pixels are held (`withoutPixels()` releases them).
    var hasPixels: Bool { rgb.count == width * height * 3 && !rgb.isEmpty }

    /// The same image (id, size, time) without its pixels: what history keeps of an image the AI no longer sees,
    /// so memory stays bounded over a long session. It can no longer be encoded or sent.
    func withoutPixels() -> VisionImage {
        VisionImage(id: id, width: width, height: height, strippedCapturedAt: capturedAt)
    }

    private init(id: UUID, width: Int, height: Int, strippedCapturedAt: TimeInterval) {
        self.id = id; self.width = width; self.height = height; self.rgb = Data(); self.capturedAt = strippedCapturedAt
    }

    /// Draws `image` scaled so its longest side is at most `maxSide` (never upscaled) and packs it as RGB.
    init?(cgImage image: CGImage, maxSide: Int, id: UUID = UUID(), capturedAt: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let scale = min(1, Double(maxSide) / Double(max(image.width, image.height)))
        let w = max(1, Int((Double(image.width) * scale).rounded()))
        let h = max(1, Int((Double(image.height) * scale).rounded()))
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var rgb = Data(count: w * h * 3)
        rgb.withUnsafeMutableBytes { out in
            let o = out.bindMemory(to: UInt8.self)
            for i in 0..<(w * h) {
                o[i * 3] = rgba[i * 4]; o[i * 3 + 1] = rgba[i * 4 + 1]; o[i * 3 + 2] = rgba[i * 4 + 2]
            }
        }
        self.init(id: id, width: w, height: h, rgb: rgb, capturedAt: capturedAt)
    }

    /// Loads a PNG/JPEG file (test fixtures, `attach_image`) downscaled to `maxSide`.
    static func load(contentsOf url: URL, maxSide: Int = VisionImageSize.request) -> VisionImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return VisionImage(cgImage: img, maxSide: maxSide)
    }
}
