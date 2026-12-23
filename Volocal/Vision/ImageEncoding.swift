import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Converts camera pixel buffers into `VisionImage`s (spec 4H "Image sizes"): vImage downscale to a longest side of
/// `maxSide` (never upscaled), rotation to upright, and BGRA -> packed RGB. The scratch buffers are allocated once and
/// reused across calls (they only grow), so a conversion allocates nothing but the returned `Data`. Scaling comes
/// first so the rotation only touches the small image.
final class PixelBufferConverter: @unchecked Sendable {
    private let lock = NSLock()
    private var scaled = Scratch()
    private var rotated = Scratch()
    private var rgb = Scratch()
    private var temp = Scratch()

    private struct Scratch {
        var p = UnsafeMutableRawPointer(bitPattern: 1)!
        var capacity = 0
        mutating func ensure(_ n: Int) -> UnsafeMutableRawPointer? {
            if n <= capacity { return p }
            guard let q = malloc(n) else { return nil }
            if capacity > 0 { free(p) }
            p = q; capacity = n
            return q
        }
        func release() { if capacity > 0 { free(p) } }
    }

    deinit { scaled.release(); rotated.release(); rgb.release(); temp.release() }

    /// `pixelBuffer` must be `kCVPixelFormatType_32BGRA`; `rotation` is the clockwise angle (0, 90, 180, 270) that makes it
    /// upright. Returns nil for another format or on a vImage error.
    func convert(_ pixelBuffer: CVPixelBuffer, maxSide: Int, rotation: Int = 0, id: UUID = UUID(),
                 capturedAt: TimeInterval = ProcessInfo.processInfo.systemUptime) -> VisionImage? {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))   // conversion is real work: never on the UI thread
        #endif
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        let sw = CVPixelBufferGetWidth(pixelBuffer), sh = CVPixelBufferGetHeight(pixelBuffer)
        guard sw > 0, sh > 0, maxSide > 0 else { return nil }
        let (w, h) = Self.scaledSize(width: sw, height: sh, maxSide: maxSide)
        let quarter = ((rotation / 90) % 4 + 4) % 4
        let (ow, oh) = quarter % 2 == 1 ? (h, w) : (w, h)

        lock.lock(); defer { lock.unlock() }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess,
              let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let scaledP = scaled.ensure(w * h * 4), let rotatedP = rotated.ensure(w * h * 4), let rgbP = rgb.ensure(ow * oh * 3) else { return nil }

        var src = vImage_Buffer(data: base, height: vImagePixelCount(sh), width: vImagePixelCount(sw), rowBytes: CVPixelBufferGetBytesPerRow(pixelBuffer))
        var mid = vImage_Buffer(data: scaledP, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
        var rot = vImage_Buffer(data: rotatedP, height: vImagePixelCount(oh), width: vImagePixelCount(ow), rowBytes: ow * 4)
        var dst = vImage_Buffer(data: rgbP, height: vImagePixelCount(oh), width: vImagePixelCount(ow), rowBytes: ow * 3)
        // Scratch for the scaler is sized by vImage and reused: no allocation per frame once warmed up.
        let tempSize = vImageScale_ARGB8888(&src, &mid, nil, vImage_Flags(kvImageHighQualityResampling | kvImageGetTempBufferSize))
        guard tempSize >= 0, let tempP = temp.ensure(max(1, tempSize)) else { return nil }
        guard vImageScale_ARGB8888(&src, &mid, tempP, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError else { return nil }
        if quarter == 0 {
            guard vImageConvert_BGRA8888toRGB888(&mid, &dst, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        } else {
            // vImage's constants count counter-clockwise quarter turns.
            var back: [UInt8] = [0, 0, 0, 255]
            guard vImageRotate90_ARGB8888(&mid, &rot, UInt8((4 - quarter) % 4), &back, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
                  vImageConvert_BGRA8888toRGB888(&rot, &dst, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        }
        return VisionImage(id: id, width: ow, height: oh, rgb: Data(bytes: rgbP, count: ow * oh * 3), capturedAt: capturedAt)
    }

    /// Size after fitting the longest side to `maxSide` (never upscaled).
    static func scaledSize(width: Int, height: Int, maxSide: Int) -> (Int, Int) {
        let scale = min(1, Double(maxSide) / Double(max(width, height)))
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }
}

/// Pixel statistics and file output for a `VisionImage` (the harness `camera_frame` evidence).
enum ImageEncoding {
    struct Stats: Equatable {
        let width: Int, height: Int
        let mean: Double, stddev: Double
        let min: Int, max: Int
        /// Number of distinct values seen in the red channel (1 = a flat image).
        let distinctRed: Int
    }

    static func stats(_ image: VisionImage) -> Stats {
        var hist = [Int](repeating: 0, count: 256)
        var sum = 0.0, sumSq = 0.0
        var lo = 255, hi = 0
        let n = image.rgb.count
        image.rgb.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in 0..<n {
                let v = Int(p[i])
                sum += Double(v); sumSq += Double(v * v)
                if v < lo { lo = v }
                if v > hi { hi = v }
                if i % 3 == 0 { hist[v] += 1 }
            }
        }
        let mean = n > 0 ? sum / Double(n) : 0
        let variance = n > 0 ? Swift.max(0, sumSq / Double(n) - mean * mean) : 0
        return Stats(width: image.width, height: image.height, mean: mean, stddev: variance.squareRoot(),
                     min: n > 0 ? lo : 0, max: hi, distinctRed: hist.filter { $0 > 0 }.count)
    }

    static func cgImage(_ image: VisionImage) -> CGImage? {
        guard let provider = CGDataProvider(data: image.rgb as CFData) else { return nil }
        return CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: image.width * 3,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Writes `image` as a PNG. Returns false when it cannot be encoded or written.
    @discardableResult
    static func writePNG(_ image: VisionImage, to url: URL) -> Bool {
        guard let cg = cgImage(image),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest)
    }
}
