import XCTest
@testable import AFSpikeCore
@testable import AstroFieldKit

final class NikonSessionTests: XCTestCase {
    func testSessionCloseNotifiesOnceAndLeavesCapabilities() {
        let camera = NikonCamera()
        camera.finishSessionOpen(CameraStatus(state: .connected, model: "Z 7_2",
                                              capabilities: [.liveView, .stillCapture]))
        var reasons: [String] = []
        camera.onSessionLost = { reasons.append($0) }

        let icc = ICCCamera()
        camera.camera(icc, didCloseSessionWithError: NSError(domain: "test", code: 1))
        // The browser may report removal in addition to the closed session.
        camera.cameraWasRemoved(icc)

        XCTAssertEqual(reasons.count, 1, "session loss must be reported once per session")
        XCTAssertFalse(camera.status.state.isConnected)
        XCTAssertTrue(camera.status.capabilities.contains(.liveView),
                      "capabilities are kept so the reconnect can reuse them")
        XCTAssertEqual(camera.status.notes.first, reasons.first.map { L10n.text("ICC 会话断开：%@", $0) })
    }

    func testIntentionalCloseIsSuppressed() async {
        let camera = NikonCamera()
        camera.finishSessionOpen(CameraStatus(state: .connected, model: "Z 7_2",
                                              capabilities: [.liveView]))
        var reasons: [String] = []
        camera.onSessionLost = { reasons.append($0) }
        await camera.disconnect()
        let icc = ICCCamera()
        camera.camera(icc, didCloseSessionWithError: nil)
        XCTAssertTrue(reasons.isEmpty)
        XCTAssertFalse(camera.status.state.isConnected)
    }
}

extension NikonSessionTests {
    private final class ScriptedBody {
        var written: [UInt32] = []
        var commands: [UInt16] = []
        var denied: UInt32?
        var filename = "DSC_0123.NEF"
        var aperture: UInt16?
        var driveResponse = PTPResponseCode.ok
        var exposures = 0

        func send(_ opcode: UInt16, _ params: [UInt32], _ data: Data?) throws -> PTPResponse {
            commands.append(opcode)
            var payload = Data()
            switch opcode {
            case PTPOpcode.getDevicePropValue:
                if params.first == PTPProperty.fNumber, let aperture {
                    payload = PTP.data16(aperture)
                } else {
                    payload = PTP.data8(0)
                }
            case PTPOpcode.setDevicePropValue:
                if let property = params.first { written.append(property) }
                if params.first == denied { return PTPResponse(code: 0x200F, data: Data()) }
            case PTPOpcode.mfDrive:
                return PTPResponse(code: driveResponse, data: Data())
            case PTPOpcode.initiateCapture:
                exposures += 1
            case PTPOpcode.getObjectHandles:
                payload = PTP.data32(UInt32(exposures))
                for n in 0..<exposures { payload.append(PTP.data32(UInt32(n + 1))) }
            case PTPOpcode.getObjectInfo:
                payload = Data(count: 52)
                payload.replaceSubrange(4..<6, with: PTP.data16(0x3000))
                payload.replaceSubrange(8..<12, with: PTP.data32(4))
                payload.append(UInt8(filename.count + 1))
                payload.append(filename.data(using: .utf16LittleEndian)!)
                payload.append(PTP.data16(0))
            case PTPOpcode.getPartialObject:
                payload = Data([1, 2, 3, 4])
            case PTPOpcode.getLiveViewImageEx:
                // Stop after the fetch. These tests check the order of commands.
                throw ICCError.invalidResponse("no image fixture")
            default: break
            }
            return PTPResponse(code: PTPResponseCode.ok, data: payload)
        }
    }

    private func withBody(aperture: UInt16? = 280,
                          _ test: (NikonCamera, ScriptedBody) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = ScriptedBody()
        body.aperture = aperture
        let driver = ICCCamera(transport: body.send)
        let engine = ICCEngine(camera: driver)
        let camera = NikonCamera(outputDirectory: dir, engine: engine)
        let caps = NikonCamera.capabilities(for: driver.snapshot())
        XCTAssertTrue(body.written.isEmpty)
        camera.finishSessionOpen(CameraStatus(state: .connected, capabilities: caps))
        await engine.start()
        do {
            try await test(camera, body)
        } catch {
            await engine.stop()
            throw error
        }
        await engine.stop()
    }

    func testManualLensKeepsMetadataAndNeverCommandsIrisOrFocusMotor() async throws {
        try await withBody { camera, body in
            XCTAssertTrue(camera.status.capabilities.contains(.apertureControl))
            let settings = ExposureSettings(aperture: 2.0, usesManualLens: true, focalLengthMM: 20)
            try await camera.apply(settings)
            let record = try await camera.capture(sequence: 1)
            XCTAssertEqual(record.settings, settings)
            XCTAssertFalse(body.written.contains(PTPProperty.fNumber))
            do {
                try await camera.focusDrive(direction: .one, steps: 10)
                XCTFail("manual lens accepted motor drive")
            } catch CameraError.unsupported { }
            XCTAssertFalse(body.commands.contains(PTPOpcode.mfDrive))
            camera.setManualLens(true)
            try await camera.apply(ExposureSettings(aperture: 5.6))
            XCTAssertFalse(body.written.contains(PTPProperty.fNumber))
            camera.setManualLens(false)
            try await camera.apply(ExposureSettings(aperture: 4))
            XCTAssertTrue(body.written.contains(PTPProperty.fNumber))
        }
    }

    func testNoElectronicLensCannotBeDrivenOrAssignedAnAperture() async throws {
        for aperture in [nil, UInt16(0), UInt16.max] {
            try await withBody(aperture: aperture) { camera, body in
                XCTAssertFalse(camera.status.capabilities.contains(.manualFocusDrive))
                try await camera.apply(ExposureSettings(aperture: 2.8))
                let record = try await camera.capture(sequence: 1)
                XCTAssertNil(record.settings.aperture)
                XCTAssertFalse(body.written.contains(PTPProperty.fNumber))
            }
        }
    }

    func testFailedApplyInvalidatesPriorSettingsBeforeAnotherCapture() async throws {
        try await withBody { camera, body in
            try await camera.apply(ExposureSettings())
            body.denied = PTPProperty.fNumber
            do {
                try await camera.apply(ExposureSettings(iso: 3200, aperture: 8))
                XCTFail("rejected aperture accepted")
            } catch CameraError.unsupported { }
            do {
                _ = try await camera.capture(sequence: 2)
                XCTFail("triggered after failed apply")
            } catch CameraError.captureFailed { }
            XCTAssertEqual(body.exposures, 0)
        }
    }

    func testRejectedLongExposureReportsTheShutterAndKeepsTheCameraIdle() async throws {
        try await withBody { camera, body in
            body.denied = PTPProperty.exposureTime
            do {
                try await camera.apply(ExposureSettings(exposureSeconds: 300))
                XCTFail("rejected long shutter speed accepted")
            } catch CameraError.unsupported(let message) {
                XCTAssertTrue(message.contains("300"))
                XCTAssertTrue(message.contains("0x200F"))
            }
            XCTAssertEqual(body.exposures, 0)
        }
    }

    func testPreviewRestartsAfterSuccessfulAndFailedCapture() async throws {
        try await withBody { camera, body in
            try await camera.startLiveView()
            try await camera.apply(ExposureSettings())
            _ = try await camera.capture(sequence: 1)
            _ = try? await camera.livePreview()
            _ = try? await camera.livePreview()
            body.denied = PTPProperty.compressionSetting
            do {
                _ = try await camera.capture(sequence: 2)
                XCTFail("capture with rejected compression succeeded")
            } catch CameraError.captureFailed { }
            _ = try? await camera.livePreview()
            await camera.stopLiveView()
            let stopped = try await camera.livePreview()
            XCTAssertNil(stopped)
            let events = body.commands.filter {
                [PTPOpcode.startLiveView, PTPOpcode.endLiveView, PTPOpcode.getLiveViewImageEx].contains($0)
            }
            XCTAssertEqual(events, [
                PTPOpcode.startLiveView, PTPOpcode.endLiveView,
                PTPOpcode.startLiveView, PTPOpcode.getLiveViewImageEx, PTPOpcode.getLiveViewImageEx,
                PTPOpcode.endLiveView, PTPOpcode.startLiveView, PTPOpcode.getLiveViewImageEx,
                PTPOpcode.endLiveView
            ])
            XCTAssertEqual(body.exposures, 1)
        }
    }

    func testLensLimitDoesNotPretendTheFullMovementSucceeded() async throws {
        try await withBody { camera, body in
            body.driveResponse = PTPResponseCode.mfDriveReachedEnd
            do {
                try await camera.focusDrive(direction: .one, steps: 5)
                XCTFail("a partial move should not be counted as a full move")
            } catch CameraError.unsupported { }
            XCTAssertEqual(body.commands.last, PTPOpcode.endLiveView)
        }
    }
}
