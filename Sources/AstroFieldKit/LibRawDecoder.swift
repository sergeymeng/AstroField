#if ASTROFIELD_LIBRAW
import Foundation
import CLibRaw
import os

/// Linear RAW decoding through LibRaw.
///
/// Compiled only when LibRaw headers are found at build time (Homebrew or
/// `LIBRAW_PREFIX`). With gamma 1 and unit white balance, the processed image
/// uses the 16-bit output scale. Sensor levels are separate metadata.
public enum LibRawDecoder {
    public struct LinearImage: Sendable {
        public var image: LumaImage
        public var black: Int
        public var white: Int
    }

    /// Last decoder error message, for diagnostics.
    private static let errorState = OSAllocatedUnfairLock<String?>(initialState: nil)
    public static var lastError: String? { errorState.withLock { $0 } }

    public static func decode(url: URL) -> LinearImage? {
        decode(url: url, fullResolution: false)
    }

    static func decode(url: URL, fullResolution: Bool, crop: CGRect? = nil) -> LinearImage? {
        var out: UnsafeMutablePointer<UInt16>?
        var width: Int32 = 0
        var height: Int32 = 0
        var black: Int32 = 0
        var white: Int32 = 0
        var error: UnsafeMutablePointer<CChar>?
        let status = url.path.withCString { path in
            af_raw_decode_luma_sized(path, fullResolution ? 0 : 1,
                                     &out, &width, &height, &black, &white, &error)
        }
        defer {
            if let error { af_raw_free(error) }
            if let out { af_raw_free(out) }
        }
        guard status == 0, let out, width > 1, height > 1 else {
            if let error {
                let message = String(cString: error)
                errorState.withLock { $0 = message }
            }
            return nil
        }
        let bounds = CGRect(x: 0, y: 0, width: Int(width), height: Int(height))
        let region = crop?.integral.intersection(bounds) ?? bounds
        guard region.width > 1, region.height > 1 else { return nil }
        let w = Int(region.width), h = Int(region.height)
        let start = Int(region.minY) * Int(width) + Int(region.minX)
        // Avoid a second full-resolution buffer when inspecting a small region
        // of a multi-megapixel RAW.
        var pixels = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let row = start + y * Int(width)
            for x in 0..<w {
                pixels[y * w + x] = Float(out[row + x])
            }
        }
        return LinearImage(image: LumaImage(width: w, height: h, pixels: pixels,
                                            maxValue: Float(UInt16.max)),
                           black: Int(black), white: Int(white))
    }
}
#endif
