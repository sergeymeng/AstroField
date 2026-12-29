import XCTest
@testable import AFSpikeCore

final class ICCCameraTests: XCTestCase {
    private let destination = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
    }

    func testDisconnectedObjectPollDoesNotBecomeATimeout() {
        let camera = ICCCamera()
        XCTAssertThrowsError(try camera.waitForNewObject(excluding: [], timeout: 0.1)) {
            XCTAssertEqual($0 as? ICCError, .notConnected)
        }
    }

    func testCameraClosingPTPSessionWithoutUSBRemovalStopsPolling() {
        let camera = ICCCamera { _, _, _ in
            PTPResponse(code: PTPResponseCode.sessionNotOpen, data: Data())
        }
        XCTAssertTrue(camera.isSessionOpen)
        XCTAssertThrowsError(try camera.waitForNewObject(excluding: [], timeout: 0.1)) {
            XCTAssertEqual($0 as? ICCError, .notConnected)
        }
        XCTAssertFalse(camera.isSessionOpen)
    }

    func testObjectPollRetriesBusyButPropagatesTransportFailure() throws {
        var polls = 0
        let camera = ICCCamera { _, _, _ in
            polls += 1
            switch polls {
            case 1: return PTPResponse(code: PTPResponseCode.deviceBusy, data: Data())
            case 2: return PTPResponse(code: PTPResponseCode.ok, data: PTP.data32(1) + PTP.data32(8))
            case 3: return PTPResponse(code: PTPResponseCode.ok, data: PTP.data32(1) + PTP.data32(9))
            default: throw ICCError.transport("USB disconnected")
            }
        }
        XCTAssertEqual(try camera.waitForNewObject(excluding: [8], timeout: 1, pollInterval: 0.001), 9)
        XCTAssertThrowsError(try camera.waitForNewObject(excluding: [], timeout: 1)) {
            XCTAssertEqual($0 as? ICCError, .transport("USB disconnected"))
        }
        XCTAssertEqual(polls, 4)
    }

    func testCameraIdentityRejectsOtherVendorsAndDistinguishesTwoBodies() {
        func identity(vendor: Int32 = 0x04B0, serial: String?, location: Int32) -> ICCDeviceIdentity? {
            ICCDeviceIdentity(vendor: vendor, product: 1, serial: serial, uuid: nil, location: location)
        }
        XCTAssertNil(identity(vendor: 9, serial: nil, location: 1))
        XCTAssertNotNil(identity(serial: "A", location: 1))
        XCTAssertEqual(identity(serial: "A", location: 1), identity(serial: "A", location: 2))
        XCTAssertNotEqual(identity(serial: "A", location: 1), identity(serial: "B", location: 1))
        XCTAssertNotEqual(identity(serial: nil, location: 1), identity(serial: nil, location: 2))
    }

    func testDeviceReadyBudgetIncludesLongExposureAndProcessing() {
        for duration in [120.0, 300.0] {
            XCTAssertGreaterThan(ICCCamera.readyTimeout(exposure: duration, timeout: 90), duration * 2)
        }
        XCTAssertEqual(ICCCamera.readyTimeout(exposure: 1, timeout: 300), 300)
    }

    func testRequiredSettingFailurePreventsTimedAndBulbRelease() {
        for property in [PTPProperty.compressionSetting, PTPProperty.exposureProgramMode, PTPProperty.exposureTime] {
            var released = false
            let camera = ICCCamera { opcode, params, _ in
                if opcode == PTPOpcode.initiateCapture { released = true }
                if opcode == PTPOpcode.setDevicePropValue && params.first == property {
                    return PTPResponse(code: 0x200F, data: Data())
                }
                return PTPResponse(code: PTPResponseCode.ok, data: PTP.data32(0))
            }
            let denied = ICCError.ptp(opcode: PTPOpcode.setDevicePropValue, code: 0x200F)
            XCTAssertThrowsError(try camera.capture(to: destination, exposure: 120, timeout: 0.01)) {
                XCTAssertEqual($0 as? ICCError, denied)
            }
            XCTAssertThrowsError(try camera.captureBulb(seconds: 0.001, to: destination, timeout: 0.01)) {
                XCTAssertEqual($0 as? ICCError, denied)
            }
            XCTAssertFalse(released)
        }
    }

    func testTruncatedBaselineCannotTurnAnOldObjectIntoANewCapture() {
        var released = false
        let camera = ICCCamera { opcode, _, _ in
            if opcode == PTPOpcode.initiateCapture { released = true }
            return PTPResponse(code: PTPResponseCode.ok, data: PTP.data32(2) + PTP.data32(42))
        }
        XCTAssertThrowsError(try camera.capture(to: destination, timeout: 0.01)) { error in
            guard case ICCError.invalidResponse = error else { return XCTFail("unexpected error: \(error)") }
        }
        XCTAssertFalse(released)
    }

    func testDownloadRejectsOversizeChunkWithoutPublishingPartialFile() throws {
        var metadata = Data(count: 60)
        metadata.replaceSubrange(8..<12, with: PTP.data32(3))
        let camera = ICCCamera { opcode, _, _ in
            let data = opcode == PTPOpcode.getObjectInfo ? metadata : Data(count: 4)
            return PTPResponse(code: PTPResponseCode.ok, data: data)
        }
        XCTAssertThrowsError(try camera.downloadObject(handle: 5, to: destination)) { error in
            guard case ICCError.invalidResponse = error else { return XCTFail("unexpected error: \(error)") }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }
}
