import Foundation

public protocol FocusProbe: Sendable {
    func measure() async throws -> FocusMeasurement
    /// Positive steps move in direction one, negative in direction two.
    func move(signedSteps: Int) async throws
}

public final class ClosureFocusProbe: FocusProbe, @unchecked Sendable {
    private let measureClosure: () async throws -> FocusMeasurement
    private let moveClosure: (Int) async throws -> Void

    public init(measure: @escaping () async throws -> FocusMeasurement,
                move: @escaping (Int) async throws -> Void) {
        self.measureClosure = measure
        self.moveClosure = move
    }

    public func measure() async throws -> FocusMeasurement {
        try await measureClosure()
    }

    public func move(signedSteps: Int) async throws {
        try await moveClosure(signedSteps)
    }
}

public struct FocusSample: Sendable, Equatable {
    public var relativeSteps: Int
    public var measurement: FocusMeasurement

    public init(relativeSteps: Int, measurement: FocusMeasurement) {
        self.relativeSteps = relativeSteps
        self.measurement = measurement
    }
}

public enum FocusSearchStatus: String, Sendable, Equatable {
    case confirmed
    case unconfirmed
    case failed
    case cancelled

    public var displayText: String {
        switch self {
        case .confirmed: return L10n.text("已确认")
        case .unconfirmed: return L10n.text("尚未确认")
        case .failed: return L10n.text("失败")
        case .cancelled: return L10n.text("已取消")
        }
    }
}

public struct FocusSearchResult: Sendable, Equatable {
    public var status: FocusSearchStatus
    public var bestRelativeSteps: Int?
    public var baseline: FocusMeasurement?
    public var best: FocusMeasurement?
    public var confidence: Double
    public var samples: [FocusSample]
    public var message: String
}

public struct FocusSearchConfig: Sendable {
    public var coarseStep: Int = 40
    public var fineStep: Int = 6
    public var maxCoarseMovesPerDirection: Int = 10
    public var fineOffsets: [Int] = [-2, -1, 1, 2]
    public var minStars: Int = 5
    public var minImprovement: Double = 0.06
    public var verifySamples: Int = 2
    /// Both sides must be at least this much worse than the baseline before
    /// the search accepts that it already sits at the focus minimum.
    public var alreadyFocusedTolerance: Double = 0.015
    /// Overshoot used by every final approach so backlash is taken up in the
    /// direction of travel.
    public var approachOvershoot: Int = 8

    public init() {}
}

/// Coarse-to-fine focus search. MFDrive has no absolute position, so every move is
/// relative and the search never assumes a repeatable step size across sessions.
public actor FocusSearcher {
    public init() {}

    public func run(probe: FocusProbe,
                    config: FocusSearchConfig = FocusSearchConfig(),
                    onSample: (@Sendable (FocusSample) -> Void)? = nil,
                    shouldCancel: @Sendable () -> Bool = { false }) async -> FocusSearchResult {
        var samples: [FocusSample] = []
        var position = 0

        func usable(_ measurement: FocusMeasurement) -> Bool {
            measurement.starCount >= max(1, config.minStars)
                && measurement.medianFWHM.isFinite && measurement.medianFWHM > 0
        }

        func checkCancellation() throws {
            if Task.isCancelled || shouldCancel() { throw CancellationError() }
        }

        // A measurement may trigger a fresh exposure when LiveView is dim.
        // Check after each suspension before issuing another camera command.
        func measure() async throws -> FocusMeasurement {
            try checkCancellation()
            let result = try await probe.measure()
            try checkCancellation()
            return result
        }

        func move(_ steps: Int) async throws {
            try checkCancellation()
            try await probe.move(signedSteps: steps)
        }

        /// Move to `target`, overshooting first and approaching from one side
        /// so the lens backlash is taken up consistently.
        func moveApproaching(_ target: Int) async throws {
            let delta = target - position
            guard delta != 0 else { return }
            let direction = delta > 0 ? 1 : -1
            let overshoot = min(max(0, config.approachOvershoot), abs(delta))
            if overshoot > 0 {
                try await move(delta + direction * overshoot)
                try await move(-direction * overshoot)
            } else {
                try await move(delta)
            }
            position = target
        }

        func finish(_ status: FocusSearchStatus, bestSteps: Int?,
                    baseline: FocusMeasurement?, best: FocusMeasurement?,
                    confidence: Double, message: String) -> FocusSearchResult {
            FocusSearchResult(status: status, bestRelativeSteps: bestSteps,
                              baseline: baseline, best: best,
                              confidence: confidence, samples: samples, message: message)
        }

        do {
            let baseline = try await measure()
            let baseSample = FocusSample(relativeSteps: 0, measurement: baseline)
            samples.append(baseSample)
            onSample?(baseSample)
            guard usable(baseline) else {
                return finish(.unconfirmed, bestSteps: nil, baseline: baseline, best: nil,
                              confidence: 0,
                              message: L10n.text("星点不足 %@", baseline.starCount))
            }

            var best = baseline
            var bestPos = 0

            for direction in [1, -1] {
                if position != 0 {
                    try await moveApproaching(0)
                }
                var localBest = baseline
                var localBestPos = 0
                var improved = false
                var worsening = 0
                var lostStars = false

                for _ in 0..<config.maxCoarseMovesPerDirection {
                    let delta = direction * config.coarseStep
                    try await move(delta)
                    position += delta
                    let measurement = try await measure()
                    let sample = FocusSample(relativeSteps: position, measurement: measurement)
                    samples.append(sample)
                    onSample?(sample)

                    if !usable(measurement) {
                        lostStars = true
                        break
                    }
                    if measurement.medianFWHM < localBest.medianFWHM * 0.985 {
                        localBest = measurement
                        localBestPos = position
                        improved = true
                        worsening = 0
                    } else {
                        worsening += 1
                    }
                    if worsening >= 2 { break }
                }

                if improved, localBest.medianFWHM < best.medianFWHM {
                    best = localBest
                    bestPos = localBestPos
                }
                if improved { break }
                if lostStars { break }
            }

            // Fine search around the coarse best. Scan monotonically from one
            // side so every measurement is taken with the same backlash state.
            var offsets = config.fineOffsets
            if !offsets.contains(0) { offsets.append(0) }
            offsets.sort()
            var fineBest = best
            var fineBestPos = bestPos
            if let first = offsets.first {
                try await moveApproaching(bestPos + first * config.fineStep)
            }
            for offset in offsets {
                let target = bestPos + offset * config.fineStep
                let delta = target - position
                if delta != 0 {
                    try await move(delta)
                    position = target
                }
                let measurement = try await measure()
                let sample = FocusSample(relativeSteps: position, measurement: measurement)
                samples.append(sample)
                onSample?(sample)
                if usable(measurement),
                   measurement.medianFWHM < fineBest.medianFWHM {
                    fineBest = measurement
                    fineBestPos = target
                }
            }
            if fineBestPos != position {
                try await moveApproaching(fineBestPos)
            }

            // Verify with repeated measurements at the chosen position.
            var verifications: [FocusMeasurement] = []
            for _ in 0..<max(1, config.verifySamples) {
                let measurement = try await measure()
                guard usable(measurement) else {
                    return finish(.unconfirmed, bestSteps: fineBestPos, baseline: baseline,
                                  best: nil, confidence: 0, message: L10n.text("尚未确认"))
                }
                verifications.append(measurement)
            }
            let verified = medianMeasurement(verifications) ?? fineBest
            let improvement = baseline.medianFWHM > 0
                ? (baseline.medianFWHM - verified.medianFWHM) / baseline.medianFWHM
                : 0
            let confidence = max(0, min(1, improvement / 0.20))
            let tolerance = config.alreadyFocusedTolerance
            let nearestPositive = samples.filter { $0.relativeSteps > 0 && usable($0.measurement) }
                .min { $0.relativeSteps < $1.relativeSteps }
            let nearestNegative = samples.filter { $0.relativeSteps < 0 && usable($0.measurement) }
                .max { $0.relativeSteps < $1.relativeSteps }
            let bothSidesWorse = (nearestPositive.map {
                $0.measurement.medianFWHM > baseline.medianFWHM * (1 + tolerance)
            } ?? false) && (nearestNegative.map {
                $0.measurement.medianFWHM > baseline.medianFWHM * (1 + tolerance)
            } ?? false)
            let alreadyFocused = bothSidesWorse && fineBestPos == 0
                && abs(verified.medianFWHM - baseline.medianFWHM) <= baseline.medianFWHM * tolerance

            if verified.starCount >= config.minStars, improvement >= config.minImprovement {
                return finish(.confirmed, bestSteps: fineBestPos, baseline: baseline,
                              best: verified, confidence: confidence,
                              message: String(format: L10n.text("已确认，FWHM 改善 %.0f%%，相对步数 %+d"),
                                              improvement * 100, fineBestPos))
            }
            if verified.starCount >= config.minStars, alreadyFocused {
                return finish(.confirmed, bestSteps: 0, baseline: baseline,
                              best: verified, confidence: 0.5,
                              message: String(format: L10n.text("已在对焦位置，FWHM %.2f"),
                                              verified.medianFWHM))
            }
            return finish(.unconfirmed, bestSteps: fineBestPos, baseline: baseline,
                          best: verified, confidence: confidence,
                          message: String(format: L10n.text("尚未确认，改善 %.0f%%（阈值 %.0f%%）"),
                                          improvement * 100, config.minImprovement * 100))
        } catch is CancellationError {
            let best = samples.filter { usable($0.measurement) }
                .min { $0.measurement.medianFWHM < $1.measurement.medianFWHM }
            return finish(.cancelled, bestSteps: best?.relativeSteps,
                          baseline: samples.first?.measurement, best: best?.measurement,
                          confidence: 0, message: L10n.text("已取消"))
        } catch {
            return finish(.failed, bestSteps: nil, baseline: nil, best: nil,
                          confidence: 0, message: L10n.text("对焦失败：%@", error))
        }
    }

    private func medianMeasurement(_ list: [FocusMeasurement]) -> FocusMeasurement? {
        guard !list.isEmpty else { return nil }
        let fwhm = list.map { $0.medianFWHM }.sorted()
        let ecc = list.map { $0.medianEccentricity }.sorted()
        let stars = list.map { Double($0.starCount) }.sorted()
        func median(_ sorted: [Double]) -> Double {
            let n = sorted.count
            guard n > 0 else { return 0 }
            return n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
        }
        return FocusMeasurement(medianFWHM: median(fwhm),
                                starCount: Int(median(stars).rounded()),
                                medianEccentricity: median(ecc))
    }
}
