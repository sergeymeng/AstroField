import Foundation
import CoreGraphics
import CoreImage
import ImageIO

/// Loads previews and measurement luminance from NEF/JPEG/TIFF files.
///
/// Star measurements use decoded luminance from Core Image or LibRaw.
public enum ImageLoader {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    public static func dimensions(url: URL) -> (width: Int, height: Int)? {
        if isRaw(url) {
            if let filter = CIRAWFilter(imageURL: url) {
                let size = filter.nativeSize
                if size.width > 1, size.height > 1 {
                    if (5...8).contains(filter.orientation.rawValue) {
                        return (Int(size.height), Int(size.width))
                    }
                    return (Int(size.width), Int(size.height))
                }
            }
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        if let orientation = props[kCGImagePropertyOrientation] as? Int,
           (5...8).contains(orientation) {
            return (height, width)
        }
        return (width, height)
    }

    public static func preview(url: URL, maxWidth: Int = 2400) -> CGImage? {
        guard var image = ciImage(url: url) else { return nil }
        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return nil }
        if extent.width > CGFloat(maxWidth) {
            let scale = CGFloat(maxWidth) / extent.width
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let rect = image.extent.integral
        return context.createCGImage(image, from: rect)
    }

    /// Decode a native-resolution image or a region in top-left, oriented pixel
    /// coordinates. A requested crop always takes precedence over preview scaling.
    public static func fullResolutionLuma(url: URL, crop: CGRect? = nil) -> LumaImage? {
        #if ASTROFIELD_LIBRAW
        if isRaw(url), let linear = LibRawDecoder.decode(url: url, fullResolution: true, crop: crop) {
            return linear.image
        }
        #endif
        guard let image = ciImage(url: url) else { return nil }
        return luma(from: image, maxWidth: nil, crop: crop)
    }

    /// Decoded luminance for measurement. `crop` is in native pixel coordinates.
    public static func luma(url: URL, maxWidth: Int? = 2400,
                            crop: CGRect? = nil) -> LumaImage? {
        if let crop { return fullResolutionLuma(url: url, crop: crop) }
        #if ASTROFIELD_LIBRAW
        if isRaw(url), let linear = LibRawDecoder.decode(url: url) {
            guard let maxWidth else { return linear.image }
            return linear.image.downsampled(maxWidth: maxWidth)
        }
        #endif
        guard let image = ciImage(url: url) else { return nil }
        return luma(from: image, maxWidth: maxWidth, crop: nil)
    }

    public static func luma(fromJPEG data: Data) -> LumaImage? {
        guard let image = CIImage(data: data) else { return nil }
        return luma(from: image, maxWidth: nil, crop: nil)
    }

    public static func cgImage(fromJPEG data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    public struct BasicMetadata: Sendable {
        public var iso: Int?
        public var exposureSeconds: Double?
        public var aperture: Double?
        public var focalLengthMM: Double?
        public var width: Int?
        public var height: Int?
    }

    /// Read capture metadata without decoding pixels. Playback uses this so the
    /// shown settings come from the file, not from the current plan.
    public static func metadata(url: URL) -> BasicMetadata? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        var meta = BasicMetadata()
        meta.width = props[kCGImagePropertyPixelWidth] as? Int
        meta.height = props[kCGImagePropertyPixelHeight] as? Int
        if let exposure = exif?[kCGImagePropertyExifExposureTime] as? Double {
            meta.exposureSeconds = exposure
        }
        if let isoValues = exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int] {
            meta.iso = isoValues.first
        } else if let iso = exif?[kCGImagePropertyExifISOSpeedRatings] as? Int {
            meta.iso = iso
        }
        if let fNumber = exif?[kCGImagePropertyExifFNumber] as? Double {
            meta.aperture = fNumber
        }
        if let focal = exif?[kCGImagePropertyExifFocalLength] as? Double, focal > 0 {
            meta.focalLengthMM = focal
        }
        return meta
    }

    public static func isRaw(_ url: URL) -> Bool {
        ["nef", "nrw", "cr2", "arw", "dng"].contains(url.pathExtension.lowercased())
    }

    // MARK: - Core Image

    private static func ciImage(url: URL) -> CIImage? {
        if isRaw(url) {
            guard let filter = CIRAWFilter(imageURL: url) else { return nil }
            filter.isDraftModeEnabled = false
            return filter.outputImage
        }
        return CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
    }

    private static func luma(from image: CIImage, maxWidth: Int?,
                             crop: CGRect?) -> LumaImage? {
        var working = image
        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return nil }
        if let crop {
            // Core Image's origin is bottom-left. LumaImage and the UI both
            // address rows from the top of the oriented image.
            let rect = CGRect(x: extent.minX + crop.minX, y: extent.maxY - crop.maxY,
                              width: crop.width, height: crop.height)
                .integral.intersection(extent)
            guard !rect.isEmpty else { return nil }
            working = image.cropped(to: rect)
                .transformed(by: CGAffineTransform(translationX: -rect.origin.x,
                                                   y: -rect.origin.y))
        } else if let maxWidth, extent.width > CGFloat(maxWidth) {
            let scale = CGFloat(maxWidth) / extent.width
            working = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let rect = working.extent.integral
        let width = Int(rect.width)
        let height = Int(rect.height)
        guard width > 1, height > 1 else { return nil }
        // Render straight into a 16-bit RGBA buffer. Going through
        // createCGImage + a CGContext would apply an 8-bit default and a
        // ColorSync gray conversion that folds 14-bit dark frames into a
        // handful of near-black levels.
        var rgba = [UInt16](repeating: 0, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        rgba.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            context.render(working, toBitmap: base, rowBytes: width * 8,
                           bounds: rect, format: .RGBA16, colorSpace: space)
        }
        var pixels = [Float](repeating: 0, count: width * height)
        for index in pixels.indices {
            let r = Float(rgba[index * 4])
            let g = Float(rgba[index * 4 + 1])
            let b = Float(rgba[index * 4 + 2])
            pixels[index] = 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        return LumaImage(width: width, height: height, pixels: pixels)
    }
}
