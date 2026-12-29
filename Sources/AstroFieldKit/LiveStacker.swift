import Foundation
import CoreGraphics

public struct StackUpdate: Sendable {
    public var accepted: Bool
    public var reason: String?
    public var shift: (dx: Int, dy: Int)?
    public var acceptedCount: Int
    public var rejectedCount: Int
    /// Fraction of the reference image covered by every accepted frame.
    public var coverage: Double
    public var mean: LumaImage?
    public var preview: CGImage?
}

/// Translation-aligned live stacker for small preview-resolution frames.
///
/// It aligns on star centroids and accumulates a mean. Rotation, field rotation,
/// parallax and complex foregrounds are explicitly out of scope for this stage.
public final class LiveStacker: @unchecked Sendable {
    private let lock = NSLock()
    public private(set) var width: Int
    public private(set) var height: Int
    private var sum: [Double]
    private var counts: [Int] = []
    private var referenceStars: [DetectedStar] = []
    private var referenceMaxWidth: Int
    private var referenceMaxValue: Float = 65535
    private var acceptedCount = 0
    private var rejectedCount = 0
    public var maxShift = 220
    public var minStarsForAlignment = 3

    /// Choose a usable reference without ever publishing a starless stack.
    public static func validated(reference: LumaImage, maxWidth: Int = 1000) -> LiveStacker? {
        let stacker = LiveStacker(reference: reference, maxWidth: maxWidth)
        return stacker.acceptedCount == 1 ? stacker : nil
    }

    public init(reference: LumaImage, maxWidth: Int = 1000) {
        width = 0
        height = 0
        sum = []
        referenceMaxWidth = maxWidth
        selectReference(reference)
    }

    public func reset(with image: LumaImage, maxWidth: Int = 1000) {
        lock.lock(); defer { lock.unlock() }
        referenceMaxWidth = maxWidth
        rejectedCount = 0
        selectReference(image)
    }

    /// Called while initializing or under the stack lock. An invalid reference
    /// leaves the stack ready to select the next candidate, even at another size.
    private func selectReference(_ image: LumaImage) {
        let ref = image.downsampled(maxWidth: referenceMaxWidth)
        width = ref.width
        height = ref.height
        referenceStars = StarDetector.detect(in: ref, maxStars: 40)
        guard referenceStars.count >= max(3, minStarsForAlignment) else {
            sum = []
            counts = []
            acceptedCount = 0
            rejectedCount += 1
            return
        }
        referenceMaxValue = ref.maxValue
        sum = ref.pixels.map(Double.init)
        counts = [Int](repeating: 1, count: ref.width * ref.height)
        acceptedCount = 1
    }

    public func add(_ image: LumaImage) -> StackUpdate {
        lock.lock(); defer { lock.unlock() }
        if acceptedCount == 0 {
            selectReference(image)
            return snapshot(accepted: acceptedCount == 1,
                            reason: acceptedCount == 0 ? L10n.text("星点不足，未参与叠加") : nil,
                            shift: nil)
        }
        let frame = image.downsampled(maxWidth: width)
        guard frame.width == width, frame.height == height else {
            rejectedCount += 1
            return snapshot(accepted: false, reason: L10n.text("尺寸不一致"), shift: nil)
        }
        let stars = StarDetector.detect(in: frame, maxStars: 40)
        guard stars.count >= minStarsForAlignment else {
            rejectedCount += 1
            return snapshot(accepted: false, reason: L10n.text("星点不足，未参与叠加"), shift: nil)
        }
        guard let shift = estimateShift(referenceStars: referenceStars, newStars: stars) else {
            rejectedCount += 1
            return snapshot(accepted: false, reason: L10n.text("无法估计平移，未参与叠加"), shift: nil)
        }
        if abs(shift.dx) > maxShift || abs(shift.dy) > maxShift {
            rejectedCount += 1
            return snapshot(accepted: false,
                            reason: L10n.text("位移过大（%@, %@），可能已换构图", shift.dx, shift.dy),
                            shift: shift)
        }

        for y in 0..<height {
            let sy = y + shift.dy
            if sy < 0 || sy >= height { continue }
            let dstRow = y * width
            let srcRow = sy * width
            for x in 0..<width {
                let sx = x + shift.dx
                if sx < 0 || sx >= width { continue }
                let di = dstRow + x
                sum[di] += Double(frame.pixels[srcRow + sx])
                counts[di] += 1
            }
        }
        acceptedCount += 1
        return snapshot(accepted: true, reason: nil, shift: shift)
    }

    public func currentMean() -> LumaImage? {
        lock.lock(); defer { lock.unlock() }
        return meanLocked()
    }

    public var countsSummary: (accepted: Int, rejected: Int) {
        lock.lock(); defer { lock.unlock() }
        return (acceptedCount, rejectedCount)
    }

    // MARK: - Private

    private func snapshot(accepted: Bool, reason: String?,
                          shift: (dx: Int, dy: Int)?) -> StackUpdate {
        let total = width * height
        var covered = 0
        for count in counts where count == acceptedCount { covered += 1 }
        let mean = meanLocked()
        return StackUpdate(accepted: accepted,
                           reason: reason,
                           shift: shift,
                           acceptedCount: acceptedCount,
                           rejectedCount: rejectedCount,
                           coverage: total > 0 ? Double(covered) / Double(total) : 0,
                           mean: mean,
                           preview: mean?.displayImage())
    }

    private func meanLocked() -> LumaImage? {
        guard acceptedCount > 0 else { return nil }
        var pixels = [Float](repeating: 0, count: width * height)
        for i in pixels.indices {
            let count = counts[i]
            if count > 0 {
                pixels[i] = Float(sum[i] / Double(count))
            }
        }
        return LumaImage(width: width, height: height, pixels: pixels, maxValue: referenceMaxValue)
    }

    private func estimateShift(referenceStars: [DetectedStar],
                               newStars: [DetectedStar]) -> (dx: Int, dy: Int)? {
        let ref = Array(referenceStars.prefix(30))
        let new = Array(newStars.prefix(30))
        guard ref.count >= 3, new.count >= 3 else { return nil }
        struct Bin { var count = 0; var sumX = 0; var sumY = 0 }
        var bins: [String: Bin] = [:]
        for a in ref {
            for b in new {
                let dx = Int((b.x - a.x).rounded())
                let dy = Int((b.y - a.y).rounded())
                if abs(dx) > maxShift || abs(dy) > maxShift { continue }
                let key = "\(Int((Double(dx) / 4).rounded()))_\(Int((Double(dy) / 4).rounded()))"
                var bin = bins[key] ?? Bin()
                bin.count += 1
                bin.sumX += dx
                bin.sumY += dy
                bins[key] = bin
            }
        }
        guard let best = bins.values.max(by: { $0.count < $1.count }),
              best.count >= 3 else { return nil }
        let dx = Int((Double(best.sumX) / Double(best.count)).rounded())
        let dy = Int((Double(best.sumY) / Double(best.count)).rounded())
        return (dx, dy)
    }
}
