import XCTest
@testable import AstroFieldKit

final class FocusSearcherTests: XCTestCase {
    actor CurveProbe: FocusProbe {
        var position: Double = 0
        let best: Double
        let slopeBelow: Double
        let slopeAbove: Double
        var seed: UInt64 = 11

        init(best: Double, slopeBelow: Double = 0.012, slopeAbove: Double = 0.020) {
            self.best = best
            self.slopeBelow = slopeBelow
            self.slopeAbove = slopeAbove
        }

        func move(signedSteps: Int) async throws {
            position += Double(signedSteps)
        }

        func measure() async throws -> FocusMeasurement {
            seed &+= 1
            var rng = SeededRandom(seed: seed)
            let delta = position - best
            let slope = delta < 0 ? slopeBelow : slopeAbove
            let fwhm = 2.0 + abs(delta) * slope + abs(rng.gaussian()) * 0.008
            return FocusMeasurement(medianFWHM: fwhm, starCount: 24, medianEccentricity: 0.12)
        }
    }

    func testFindsKnownFocusToTheRight() async {
        let probe = CurveProbe(best: 120)
        let searcher = FocusSearcher()
        let result = await searcher.run(probe: probe, config: .init())
        XCTAssertEqual(result.status, .confirmed)
        let position = result.bestRelativeSteps ?? 0
        XCTAssertEqual(position, 120, accuracy: 14)
        XCTAssertGreaterThan(result.samples.count, 6)
        XCTAssertGreaterThan(result.confidence, 0.2)
    }

    func testFindsKnownFocusToTheLeft() async {
        let probe = CurveProbe(best: -150)
        let searcher = FocusSearcher()
        let result = await searcher.run(probe: probe, config: .init())
        XCTAssertEqual(result.status, .confirmed)
        let position = result.bestRelativeSteps ?? 0
        XCTAssertEqual(position, -150, accuracy: 18)
    }

    func testNoStarsIsUnconfirmed() async {
        let probe = ClosureFocusProbe(
            measure: { FocusMeasurement(medianFWHM: 0, starCount: 0, medianEccentricity: 0) },
            move: { _ in })
        let result = await FocusSearcher().run(probe: probe)
        XCTAssertEqual(result.status, .unconfirmed)
        XCTAssertEqual(result.message, L10n.text("星点不足 %@", 0))
    }

    func testAlreadyInFocusIsConfirmed() async throws {
        let probe = CurveProbe(best: 0)
        let result = await FocusSearcher().run(probe: probe, config: .init())
        XCTAssertEqual(result.status, .confirmed, result.message)
        XCTAssertEqual(result.bestRelativeSteps ?? -1, 0)
        let measurement = try XCTUnwrap(result.best)
        XCTAssertEqual(result.message, String(format: L10n.text("已在对焦位置，FWHM %.2f"), measurement.medianFWHM))
    }

    func testCancellation() async {
        let counter = CallCounter()
        let probe = CurveProbe(best: 300)
        let result = await FocusSearcher().run(
            probe: probe,
            config: .init(),
            shouldCancel: { counter.bump() > 3 })
        XCTAssertEqual(result.status, .cancelled)
    }

    func testCancellationBeforeBaselineDoesNotTriggerExposure() async {
        let probe = ClosureFocusProbe(measure: {
            XCTFail("No exposure should start after cancellation")
            throw CancellationError()
        }, move: { _ in XCTFail("Should not move a cancelled lens") })
        let result = await FocusSearcher().run(probe: probe, shouldCancel: { true })
        XCTAssertEqual(result.status, .cancelled)
        XCTAssertTrue(result.samples.isEmpty)
    }

    func testInvalidVerificationIsNotAFalseImprovement() async {
        for invalidWidth in [0.0, -1.0, Double.nan, Double.infinity] {
            var config = FocusSearchConfig()
            config.maxCoarseMovesPerDirection = 0
            config.fineOffsets = [0]
            let counter = CallCounter()
            let probe = ClosureFocusProbe(measure: {
                // First verification has an invalid FWHM, second would be valid.
                // Averaging zero with the baseline would look like a 50% gain.
                FocusMeasurement(medianFWHM: counter.bump() == 3 ? invalidWidth : 2,
                                 starCount: 12, medianEccentricity: 0.1)
            }, move: { _ in })
            let result = await FocusSearcher().run(probe: probe, config: config)
            XCTAssertEqual(result.status, .unconfirmed)
        }
    }

    func testFlatCurveIsNotConfirmed() async {
        let probe = ClosureFocusProbe(
            measure: { FocusMeasurement(medianFWHM: 3.0, starCount: 30, medianEccentricity: 0.1) },
            move: { _ in })
        let result = await FocusSearcher().run(probe: probe, config: .init())
        XCTAssertEqual(result.status, .unconfirmed)
    }
}

final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() -> Int {
        lock.lock(); defer { lock.unlock() }
        count += 1
        return count
    }
}
