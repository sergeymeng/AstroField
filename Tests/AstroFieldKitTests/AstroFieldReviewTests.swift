import XCTest
import AFSpikeCore
import AstroFieldKit

/// Run with swift test --filter AstroFieldReviewTests.
/// Assertions express the expected behavior. No physical camera is used.
final class AstroFieldReviewTests: XCTestCase {
    private final class Camera: CameraDevice, @unchecked Sendable {
        let id = UUID()
        let kind: CameraKind = .simulator
        let displayName = "Review"
        var status = CameraStatus(state: .connected, model: "Review")
        var onStatusChange: ((CameraStatus) -> Void)?
        var duringApply: () async throws -> Void = {}
        func connect() async throws {}
        func disconnect() async {}
        func startLiveView() async throws {}
        func stopLiveView() async {}
        func livePreview() async throws -> LivePreview? { nil }
        func focusDrive(direction: FocusDirection, steps: Int) async throws {}
        func apply(_ settings: ExposureSettings) async throws { try await duringApply() }
        func capture(sequence: Int) async throws -> ImageRecord {
            ImageRecord(sequence: sequence, source: .simulator, fileURL: nil,
                        settings: ExposureSettings(), width: 10, height: 10, isRaw: true)
        }
    }

    private func finish(_ runner: SequenceRunner) async -> SequenceProgress {
        let events = await runner.events()
        await runner.start()
        for await event in events {
            if case .finished(let final) = event { return final }
        }
        XCTFail("Expected a final event")
        return await runner.snapshot()
    }

    func testRejectedSettingsDoNotTriggerExposure() async throws {
        var scene = SimulatorScene()
        scene.width = 320
        scene.height = 200
        let camera = SimulatorCamera(scene: scene, settings: .init(iso: 800, exposureSeconds: 1))
        camera.simulateTiming = false
        try await camera.connect()
        // SimulatorCamera.apply rejects exposure times over 900 seconds.
        let plan = CapturePlan(start: .immediate, exposureSeconds: 901,
                               interval: .afterExposure(seconds: 0), end: .count(1))
        let runner = SequenceRunner(camera: camera, plan: plan, clock: CountingClock())
        let events = await runner.events()
        await runner.start()
        for await event in events {
            switch event {
            case .captured(let frame):
                XCTFail("Requested 901s, captured stale \(frame.settings.exposureSeconds)s")
            case .finished(let final):
                XCTAssertEqual(final.saved, 0, "Rejected settings must not yield saved frames")
            case .progress(let p) where p.phase == .paused:
                await runner.stop()
            default: break
            }
        }
        await camera.disconnect()
    }

    func testStopDuringApplyDoesNotStartExposure() async {
        let camera = Camera()
        let plan = CapturePlan(start: .immediate, end: .count(1))
        let runner = SequenceRunner(camera: camera, plan: plan, clock: CountingClock())
        camera.duringApply = { [weak runner] in await runner?.stop() }
        let final = await finish(runner)
        XCTAssertEqual(final.phase, .stopped)
        XCTAssertEqual(final.saved, 0, "Stop was acknowledged before the shutter command")
    }

    func testPausePreservesStartAndReservesUniqueVerificationNumber() async throws {
        let plan = CapturePlan(start: .delay(seconds: 15), end: .count(1))
        let runner = SequenceRunner(camera: Camera(), plan: plan, sequenceStart: 8)
        let events = await runner.events()
        await runner.start()
        var first: Date?
        var resumed = false
        for await event in events {
            guard case .progress(let state) = event else { continue }
            if state.phase == .waitingToStart {
                if resumed {
                    XCTAssertGreaterThanOrEqual(try XCTUnwrap(state.nextStart), try XCTUnwrap(first))
                    await runner.stop()
                } else {
                    first = state.nextStart
                    await runner.pause()
                }
            } else if state.phase == .paused {
                let number = await runner.reserveVerificationSequence()
                XCTAssertEqual(number, 8)
                let next = await runner.reserveVerificationSequence()
                XCTAssertEqual(next, 9)
                var invalid = plan
                invalid.exposureSeconds = -1
                let accepted = await runner.resume(updating: invalid)
                XCTAssertFalse(accepted)
                resumed = true
                await runner.resume()
            }
        }
        XCTAssertTrue(resumed)
    }

    func testLastFrameDoesNotWaitForAnotherSlot() async {
        let clock = CountingClock()
        let start = clock.now
        let plan = CapturePlan(start: .immediate, interval: .fixedStart(seconds: 60), end: .count(1))
        let runner = SequenceRunner(camera: Camera(), plan: plan, clock: clock)
        let final = await finish(runner)
        XCTAssertEqual(final.saved, 1)
        XCTAssertEqual(clock.now.timeIntervalSince(start), 0, accuracy: 0.001,
                       "The fake camera and settings finish instantly")
    }

    func testDelayedTIFFWriteCannotMoveFrameToNextSession() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(root: root)
        let first = try store.beginSession(name: "A")
        let frame = FrameSidecar(sessionID: first.id, sequence: 1, role: .light,
                                 source: .simulator, settings: ExposureSettings())
        let second = try store.beginSession(name: "B")
        do {
            _ = try store.writeTIFFFrame(.zeros(width: 32, height: 32), sidecar: frame)
        } catch SessionStoreError.sessionMismatch {
            // Rejecting a stale write is also safe for session B.
        }
        XCTAssertTrue(store.frames(in: second.directory).isEmpty,
                      "Session B unexpectedly contains a frame captured for session A")
    }
}

extension AstroFieldReviewTests {
    private actor DriftingLens: FocusProbe {
        private var position = 0
        private var atCenter = 0

        func move(signedSteps: Int) async throws { position += signedSteps }
        func measure() async throws -> FocusMeasurement {
            if position == 0 { atCenter += 1 }
            // Both flanks are worse than the initial focus. During final
            // verification, however, focus at the center has deteriorated.
            let width = position != 0 ? 3.0 : (atCenter > 2 ? 8.0 : 2.0)
            return FocusMeasurement(medianFWHM: width, starCount: 18, medianEccentricity: 0.15)
        }
    }

    func testBadVerificationCannotConfirmFocus() async {
        let result = await FocusSearcher().run(probe: DriftingLens())
        XCTAssertNotEqual(result.status, .confirmed,
                          "Baseline FWHM 2, final FWHM 8. Focus should not be confirmed.")
    }

    private func starField(offset: Int) -> LumaImage {
        var image = LumaImage.zeros(width: 340, height: 260)
        for (x, y) in [(25, 35), (69, 90), (48, 120), (150, 150), (110, 82), (80, 180)] {
            for j in -2...2 {
                for i in -2...2 {
                    let index = (y + j) * image.width + x + i + offset
                    image.pixels[index] = Float(10_000 - 1_000 * (i * i + j * j))
                }
            }
        }
        return image
    }

    func testStarlessFirstFrameDoesNotPoisonStack() {
        let a = starField(offset: 0), b = starField(offset: 100)
        let control = SessionStacker(maxWidth: 340)
        XCTAssertTrue(control.add(a) && control.add(b), "The two good frames must align")
        let subject = SessionStacker(maxWidth: 340)
        subject.add(.zeros(width: 340, height: 260))
        subject.add(a)
        subject.add(b)
        XCTAssertEqual(subject.result()?.summary.accepted, 2,
                       "The two good frames should align even with an initial blank")
    }

    func testPollingClosedSessionPropagatesDisconnection() {
        let camera = ICCCamera()  // Never starts device discovery or opens a session.
        XCTAssertThrowsError(try camera.waitForNewObject(excluding: [], timeout: 0.2, pollInterval: 0.01)) {
            XCTAssertEqual($0 as? ICCError, .notConnected)
        }
    }
}

#if canImport(CLibRaw)
extension AstroFieldReviewTests {
    /// Uncompressed RGGB, 14-bit white level in a 16-bit little-endian container.
    /// Each row has four constant bands. Even the brightest band is only half scale.
    private func syntheticDNG() -> Data {
        func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
            withUnsafeBytes(of: value.littleEndian) { Array($0) }
        }
        typealias Tag = (id: UInt16, type: UInt16, count: UInt32, payload: [UInt8])
        func short(_ id: UInt16, _ value: UInt16) -> Tag { (id, 3, 1, bytes(value)) }
        func long(_ id: UInt16, _ value: UInt32) -> Tag { (id, 4, 1, bytes(value)) }
        func text(_ id: UInt16, _ value: String) -> Tag {
            let data = Array(value.utf8) + [0]
            return (id, 2, UInt32(data.count), data)
        }
        let matrix: [Int32] = [1,1, 0,1, 0,1, 0,1, 1,1, 0,1, 0,1, 0,1, 1,1]
        let tags: [Tag] = [
            long(254, 0), long(256, 256), long(257, 256), short(258, 16), short(259, 1),
            short(262, 32803), text(271, "Synthetic"), text(272, "Scale Test"),
            long(273, 4096), short(274, 1), short(277, 1), long(278, 256),
            long(279, 256 * 256 * 2), short(284, 1),
            (33421, 3, 2, [2,0,2,0]), (33422, 1, 4, [0,1,1,2]),
            (50706, 1, 4, [1,4,0,0]), (50707, 1, 4, [1,1,0,0]),
            text(50708, "Synthetic Scale Test"), (50710, 1, 3, [0,1,2]),
            short(50711, 1), (50713, 3, 2, [1,0,1,0]), short(50714, 0),
            long(50717, 16383), (50721, 10, 9, matrix.flatMap(bytes)),
            (50728, 5, 3, Array(repeating: UInt32(1), count: 6).flatMap(bytes)),
            short(50778, 21)
        ]
        var header: [UInt8] = [0x49,0x49,42,0,8,0,0,0] + bytes(UInt16(tags.count))
        var extra: [UInt8] = []
        for tag in tags {
            header += bytes(tag.id) + bytes(tag.type) + bytes(tag.count)
            if tag.payload.count <= 4 {
                header += tag.payload + [UInt8](repeating: 0, count: 4 - tag.payload.count)
            } else {
                header += bytes(UInt32(14 + 12 * tags.count + extra.count))
                extra += tag.payload
                if extra.count % 2 != 0 { extra.append(0) }
            }
        }
        header += bytes(UInt32(0)) + extra
        var dng = Data(header)
        dng.append(Data(count: 4096 - dng.count))
        let bands: [UInt16] = [0, 2048, 4096, 8192]
        let row: [UInt16] = bands.flatMap { Array(repeating: $0, count: 64) }
        let rawRow = Data(row.flatMap(bytes))
        for _ in 0..<256 { dng.append(rawRow) }
        return dng
    }

    func testLibRawHalfWhiteDoesNotSaturate() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("dng")
        defer { try? FileManager.default.removeItem(at: url) }
        try syntheticDNG().write(to: url)
        let image = try XCTUnwrap(LibRawDecoder.decode(url: url)).image
        XCTAssertEqual(FrameAnalyzer.metrics(image).saturatedFraction, 0, accuracy: 0.001)
        let maxPixel = try XCTUnwrap(image.pixels.max())
        XCTAssertEqual(maxPixel / image.maxValue, 0.5, accuracy: 0.02)
        let full = try XCTUnwrap(ImageLoader.fullResolutionLuma(url: url))
        XCTAssertEqual(full.width, 256)
        XCTAssertEqual(full.height, 256)
        XCTAssertEqual(image.width, 128)
    }
}
#endif
