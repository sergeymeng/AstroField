import XCTest
import AstroFieldKit
@testable import AstroField

@MainActor
final class SessionFlowTests: XCTestCase {
    private func fixture() -> AppModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(storageRoot: root, launch: false)
        model.quality.autoPause = false
        return model
    }

    private func simulated(_ image: LumaImage, number: Int) -> ImageRecord {
        ImageRecord(sequence: number, source: .simulator, fileURL: nil,
                    settings: ExposureSettings(exposureSeconds: 10),
                    width: image.width, height: image.height, isRaw: false,
                    analysisLuma: image)
    }

    private func waitFor(_ predicate: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<1000 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for session update", line: line)
        throw CancellationError()
    }

    func testImmediateReportWaitsForMetricsAndRemainsInItsSession() async throws {
        let model = fixture()
        model.beginSessionForNewRun()
        let first = try XCTUnwrap(model.sessionInfo)
        model.toggleStacking(true)
        model.setStackMode(.trails)
        model.addRecord(simulated(.zeros(width: 150, height: 96), number: 1))
        model.exportSessionReport()
        let report = model.sessionPipeline.writes
        model.beginSessionForNewRun()
        let second = try XCTUnwrap(model.sessionInfo)
        await report?.value

        let csv = try String(contentsOf: first.directory.appendingPathComponent("report.csv"), encoding: .utf8)
        let row = try XCTUnwrap(csv.split(separator: "\n").last).split(separator: ",", omittingEmptySubsequences: false)
        XCTAssertTrue(row[4].hasSuffix(".tif"))
        XCTAssertEqual(row[10], "0")
        XCTAssertEqual(row[16], "unmeasured")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: second.directory.path).isEmpty)
        XCTAssertEqual(model.sessionFrameCount, 0)
        XCTAssertTrue(model.qualityTimeline.isEmpty)
        XCTAssertNil(model.sessionLastExport)
        XCTAssertEqual(model.stack.accepted, 0)
    }

    func testBatchStackAndLiveTrailsDoNotCrossIntoNextGroup() async throws {
        let model = fixture()
        await model.connect(.simulator)
        let sim = try XCTUnwrap(model.camera as? SimulatorCamera)
        sim.simulateTiming = false
        sim.fixedSimulationTime = 10
        sim.updateScene { $0.width = 480; $0.height = 320 }
        model.toggleStacking(true)
        model.setStackMode(.trails)
        model.plan = CapturePlan(start: .immediate, exposureSeconds: 10,
                                 interval: .afterExposure(seconds: 0), end: .count(3))
        model.startSequence()
        try await waitFor { !model.isRunning && model.sessionFrameCount == 3 }
        await model.sessionPipeline.analysis?.value
        XCTAssertEqual(model.stack.accepted, 3)
        let a = try XCTUnwrap(model.sessionInfo)
        model.stackSession()
        XCTAssertTrue(model.sessionStack.isRunning)
        model.plan.end = .count(1)
        model.groups = [ShootGroup(name: "sky", kind: .sky, plan: model.plan)]
        model.startGroupShoot()
        let b = try XCTUnwrap(model.sessionInfo)
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertFalse(model.canExportStack)
        try await waitFor { !model.groupRunning && model.sessionFrameCount == 1 }
        await model.sessionPipeline.analysis?.value
        try await waitFor { FileManager.default.fileExists(atPath: a.directory.appendingPathComponent("auto-stack.png").path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.directory.appendingPathComponent("auto-stack.tif").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.directory.appendingPathComponent("auto-stack.tif").path))
        XCTAssertEqual(model.stack.accepted, 1)
        XCTAssertEqual(model.stack.totalExposure, 10)
        XCTAssertNil(model.sessionStack.exportURL)
        await model.inspectionTask?.value
    }

    func testFirstBracketCreatesSessionAndDoesNotCountAsLights() async throws {
        let model = fixture()
        await model.connect(.simulator)
        let sim = try XCTUnwrap(model.camera as? SimulatorCamera)
        sim.simulateTiming = false
        sim.updateScene { $0.width = 320; $0.height = 216 }
        model.toggleStacking(true)
        model.runFocusBracket()
        try await waitFor { !model.focusBracketRunning && model.sessionFrameCount == 3 }
        await model.sessionPipeline.analysis?.value
        let session = try XCTUnwrap(model.sessionInfo)
        let frames = model.sessionStore.frames(in: session.directory)
        XCTAssertEqual(frames.map(\.role), [.focusBracket, .focusBracket, .focusBracket])
        XCTAssertTrue(frames.allSatisfy { $0.fileName != nil && $0.metrics != nil })
        XCTAssertEqual(model.quality.qualified, 0)
        XCTAssertFalse(model.canStackSession)
        XCTAssertTrue(model.qualityTimeline.isEmpty)
        XCTAssertEqual(model.stack.accepted, 0)
        await model.inspectionTask?.value
    }

    func testPrunedSimulatorFrameReloadsAndBlackCornersHaveNoStars() async throws {
        let model = fixture()
        model.beginSessionForNewRun()
        for sequence in 1...16 {
            model.addRecord(simulated(.zeros(width: 180, height: 120), number: sequence))
        }
        await model.sessionPipeline.analysis?.value
        let first = try XCTUnwrap(model.records.first)
        XCTAssertNil(first.analysisLuma)
        XCTAssertNotNil(model.simulatorFiles[first.id])
        model.selectRecord(first)
        model.setAnalysisCrop(.corners)
        await model.inspectionTask?.value
        XCTAssertEqual(model.analysisPreview?.width, 120)
        XCTAssertEqual(model.analysisMeasurement?.starCount, 0)
        XCTAssertTrue(model.cornerFWHM.isEmpty)
        model.setAnalysisCrop(.full)
        await model.inspectionTask?.value
        XCTAssertNil(model.analysisMeasurement)
        XCTAssertTrue(model.cornerFWHM.isEmpty)
    }

    func testPlaybackCropsHaveOneNativeScaleAndHonorLatestSelection() async throws {
        let model = fixture()
        model.beginSessionForNewRun()
        let file = try XCTUnwrap(model.sessionInfo?.directory).appendingPathComponent("source.tif")
        var source = LumaImage.zeros(width: 3000, height: 1680)
        // The star at x=600 is outside the native 1:1 crop but inside
        // a 1600-pixel crop of the thumbnail. The central star must remain.
        for center in [600, 1500] {
            for y in 836...844 {
                for x in (center - 4)...(center + 4) {
                    source.pixels[y * source.width + x] = 10_000
                }
            }
        }
        try TIFFWriter.write(source, to: file)
        let a = ImageRecord(sequence: 1, source: .playback, fileURL: file,
                            settings: ExposureSettings(), width: source.width, height: source.height,
                            isRaw: false, analysisLuma: source.downsampled(maxWidth: 2200))
        let b = simulated(.zeros(width: 320, height: 216), number: 2)
        model.records = [a, b]
        model.analysisCrop = .center
        model.selectRecord(a)
        await model.inspectionTask?.value
        XCTAssertEqual(model.analysisPreview?.width, 1200)
        XCTAssertEqual(model.analysisPreview?.height, 672)
        model.setAnalysisCrop(.hundred)
        await model.inspectionTask?.value
        XCTAssertEqual(model.analysisPreview?.width, 1600)
        XCTAssertEqual(model.analysisPreview?.height, 1200)
        XCTAssertEqual(model.analysisStars.count, 1)
        XCTAssertEqual(try XCTUnwrap(model.analysisStars.first).x, 0.5, accuracy: 0.001)

        model.records[0].analysisLuma = nil
        model.setAnalysisCrop(.center)
        await model.inspectionTask?.value
        XCTAssertEqual(model.analysisPreview?.width, 1200)
        model.selectRecord(a)
        model.selectRecord(b)
        await model.inspectionTask?.value
        XCTAssertEqual(model.selectedRecord?.id, b.id)
        XCTAssertEqual(model.analysisPreview?.width, 200)
        XCTAssertEqual(model.analysisPreview?.height, 150)
    }
}
