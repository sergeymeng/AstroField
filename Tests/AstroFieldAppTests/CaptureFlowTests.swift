import XCTest
import ImageIO
import UniformTypeIdentifiers
import AstroFieldKit
@testable import AstroField

@MainActor
final class CaptureFlowTests: XCTestCase {
    private func fixture() async throws -> (AppModel, SimulatorCamera) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel(storageRoot: root, launch: false)
        model.monitorMode = .last
        await model.connect(.simulator)
        let sim = try XCTUnwrap(model.camera as? SimulatorCamera)
        sim.simulateTiming = false
        sim.fixedSimulationTime = 10
        sim.updateScene {
            $0.width = 400
            $0.height = 276
            $0.liveWidth = 400
        }
        model.quality.autoPause = false
        model.plan = CapturePlan(start: .immediate, exposureSeconds: 1,
                                 interval: .afterExposure(seconds: 0),
                                 end: .count(1), iso: 800)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (model, sim)
    }

    private func until(_ predicate: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<1000 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for state change", line: line)
        throw CancellationError()
    }

    func testPauseEditResume() async throws {
        let (model, _) = try await fixture()
        model.plan.end = .count(2)
        model.plan.interval = .afterExposure(seconds: 1)
        model.startSequence()
        try await until { model.records.count == 1 && model.progress.phase == .waitingInterval }
        model.pauseSequence()
        try await until { model.isPaused }
        XCTAssertTrue(model.canEditPlan)
        XCTAssertFalse(model.liveFrozen)
        model.plan.iso = 3200
        model.resumeSequence()
        try await until { !model.isRunning && model.sessionFrameCount == 2 }
        XCTAssertEqual(model.records.map { $0.settings.iso }, [800, 3200])
    }

    func testDarkCaptureBlocksAllShutterAndFocusShortcuts() async throws {
        let (model, _) = try await fixture()
        model.darkTarget = 2
        model.collectDarks()
        XCTAssertTrue(model.darkCollecting)
        XCTAssertFalse(model.canBeginCapture)
        model.startSequence()
        model.startGroupShoot()
        model.captureOnce()
        model.runAutoFocus()
        model.runFocusBracket()
        model.runShutterTrial()
        model.runAutoExposure()
        XCTAssertFalse(model.isRunning || model.focus.isRunning || model.isTrialRunning ||
                       model.focusBracketRunning || model.autoExposure.isRunning || model.isSingleShot)
        try await until { !model.darkCollecting }
        XCTAssertTrue(model.records.isEmpty)
        XCTAssertTrue(model.canBeginCapture)
    }

    func testBracketFailureRestoresLensAndReleasesCamera() async throws {
        let (model, sim) = try await fixture()
        // Equal reverse commands leave the simulated backlash in the position.
        var expected = sim.focusModel
        expected.move(direction: .two, steps: 40)
        expected.move(direction: .one, steps: 40)
        sim.inject(.failNextCapture("rejected"))
        model.runFocusBracket()
        XCTAssertTrue(model.focusBracketRunning)
        try await until { !model.focusBracketRunning }
        XCTAssertTrue(model.records.isEmpty)
        XCTAssertTrue(model.canBeginCapture)
        XCTAssertEqual(sim.focusPosition, expected.position)
    }

    func testCancelledFocusDoesNotVerify() async throws {
        let (model, sim) = try await fixture()
        model.runAutoFocus()
        model.cancelFocus()
        try await until { !model.focus.isRunning }
        XCTAssertTrue(model.records.isEmpty)
        XCTAssertNil(sim.lastCapturedRecord)
        XCTAssertTrue(model.canBeginCapture)
    }

    func testManualLensPreservesMetadataAndSkipsMotorizedCommands() async throws {
        let (model, sim) = try await fixture()
        model.setManualLens(true)
        XCTAssertTrue(model.liveAssistEnabled)
        XCTAssertFalse(model.canRunAutoExposure)
        model.plan.focalLengthMM = 24
        model.plan.aperture = 1.8
        XCTAssertTrue(model.canRunAutoExposure)
        XCTAssertNil(model.plan.settings.commandedAperture)
        XCTAssertFalse(model.canAutoFocus || model.canNudgeFocus)
        model.runAutoFocus()
        model.runFocusBracket()
        model.runApertureTrial()
        model.nudgeFocus(direction: .one, steps: 50)
        XCTAssertTrue(model.canBeginCapture)
        let start = sim.focusPosition
        model.groups = [ShootGroup(name: "sky", kind: .sky, plan: model.plan, focusOffsetSteps: 120)]
        model.groups[0].plan.usesManualLens = false
        model.groups[0].plan.aperture = 4
        model.startGroupShoot()
        try await until { !model.groupRunning && model.sessionFrameCount == 1 }
        let settings = try XCTUnwrap(model.records.first?.settings)
        XCTAssertTrue(settings.usesManualLens)
        XCTAssertNil(settings.commandedAperture)
        XCTAssertEqual(settings.aperture, 1.8)
        XCTAssertEqual(settings.focalLengthMM, 24)
        XCTAssertEqual(sim.focusPosition, start)
        XCTAssertEqual(model.records.count, 1)
        let session = try XCTUnwrap(model.sessionInfo)
        let frames = SessionStore(root: session.directory.deletingLastPathComponent()).frames(in: session.directory)
        XCTAssertEqual(frames.first?.settings, settings)
    }

    func testQualityCanPauseForRefocusAndCancellationStaysPaused() async throws {
        let (model, _) = try await fixture()
        model.quality.autoRefocus = true
        model.plan.end = .count(2)
        model.plan.interval = .afterExposure(seconds: 15)
        model.startSequence()
        XCTAssertFalse(model.canEditPlan)
        try await until { model.records.count == 1 && model.progress.phase == .waitingInterval }
        model.handleRefocusSuggestion("focus")
        try await until { model.focus.isRunning && model.isPaused }
        XCTAssertFalse(model.canToggleSequence || model.canEditPlan)
        model.cancelFocus()
        try await until { !model.focus.isRunning }
        XCTAssertTrue(model.isPaused)
        XCTAssertEqual(model.records.count, 1)
        model.stopSequence()
        try await until { !model.isRunning }
        XCTAssertEqual(model.progress.phase, .stopped)
    }

    func testFileOnlyFocusSample() async throws {
        let (model, sim) = try await fixture()
        try await sim.apply(model.plan.settings)
        let sample = try await sim.capture(sequence: -1)
        let luma = try XCTUnwrap(sample.analysisLuma)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            file as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(luma.displayImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let record = ImageRecord(sequence: -1, source: .nikon, fileURL: file,
                                 settings: sample.settings, width: luma.width,
                                 height: luma.height, isRaw: false)
        let measured = AppModel.focusMeasurement(for: record)
        XCTAssertGreaterThanOrEqual(measured.starCount, 5)
        XCTAssertGreaterThan(measured.medianFWHM, 0)
    }

    func testManualLensPresetsRestorePhysicalValuesAndRejectElectronicOverrides() async throws {
        let (model, _) = try await fixture()
        model.setManualLens(true)
        model.plan.aperture = 2.8
        model.plan.focalLengthMM = 14
        model.presetName = "14 mm"
        model.savePreset()
        let saved = try XCTUnwrap(model.presets.first)
        model.plan.aperture = 1.8
        model.plan.focalLengthMM = 50
        model.loadPreset(saved)
        XCTAssertEqual(model.plan.focalLengthMM, 14)
        XCTAssertEqual(model.plan.aperture, 2.8)
        model.loadPreset(CapturePreset(name: "Tele", plan: CapturePlan(iso: 6400, aperture: 5.6)))
        XCTAssertEqual(model.plan.iso, 6400)
        XCTAssertEqual(model.plan.focalLengthMM, 14)
        XCTAssertEqual(model.plan.aperture, 2.8)
        XCTAssertNil(model.plan.settings.commandedAperture)
        XCTAssertFalse(model.canAutoFocus)
    }

    func testLegacySettingsAndManualPresetRoundTrip() async throws {
        let old = Data(#"{"iso":800,"compression":"raw","exposureSeconds":2,"aperture":4}"#.utf8)
        let setting = try JSONDecoder().decode(ExposureSettings.self, from: old)
        XCTAssertFalse(setting.usesManualLens)
        XCTAssertEqual(setting.commandedAperture, 4)
        let plan = CapturePlan(aperture: 1.4, focalLengthMM: 35, usesManualLens: true)
        let copy = try JSONDecoder().decode(CapturePlan.self, from: JSONEncoder().encode(plan))
        XCTAssertEqual(plan, copy)
        XCTAssertNil(copy.settings.commandedAperture)
        var legacy = CapturePlan(aperture: nil)
        XCTAssertNil(legacy.lensControl)
        XCTAssertTrue(legacy.usesManualLens)
        legacy.aperture = 2
        XCTAssertTrue(legacy.usesManualLens)
        XCTAssertNil(legacy.settings.commandedAperture)
        legacy.usesManualLens = false
        XCTAssertEqual(legacy.settings.commandedAperture, 2)
    }
}
