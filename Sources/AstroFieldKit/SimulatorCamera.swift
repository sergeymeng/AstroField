import Foundation
import CoreGraphics

/// Simulated camera: a controllable device that shares the exact same interface as
/// the real Nikon adapter and the playback source.
public final class SimulatorCamera: CameraDevice, @unchecked Sendable {
    public let id = UUID()
    public var kind: CameraKind { .simulator }
    public var displayName: String { L10n.text("模拟星空相机") }

    private let lock = NSLock()
    private var statusStorage: CameraStatus
    public var status: CameraStatus {
        lock.lock(); defer { lock.unlock() }
        return statusStorage
    }
    public var onStatusChange: ((CameraStatus) -> Void)?

    public var scene: SimulatorScene
    public var focusModel: SimulatorFocusModel
    public var settings: ExposureSettings
    /// Divides all simulated delays. Set high in tests; 1 in the app.
    public var timeScale: Double = 1
    public var simulateTiming = true
    /// When set, the sky does not advance with wall time (deterministic tests).
    public var fixedSimulationTime: Double?
    private var faultQueue: [SimulatorFault] = []
    public var faults: [SimulatorFault] {
        get { lock.withLock { faultQueue } }
        set { lock.withLock { faultQueue = newValue } }
    }
    public func inject(_ fault: SimulatorFault) { lock.withLock { faultQueue.append(fault) } }
    public var batteryPercent: Int = 78

    private var connectedAt: Date?
    private var liveSequence: UInt64 = 0
    private var captureCount = 0
    private var liveViewOn = false
    private var lastCapture: ImageRecord?
    private var liveStretch = LiveViewStretchSettings.default

    public init(scene: SimulatorScene = SimulatorScene(),
                settings: ExposureSettings = ExposureSettings()) {
        self.scene = scene
        self.settings = settings
        self.focusModel = SimulatorFocusModel()
        self.statusStorage = CameraStatus(state: .disconnected,
                                          model: "AstroField Simulator",
                                          firmware: "sim-1",
                                          lens: "SIM 35mm f/2.8",
                                          batteryPercent: nil,
                                          capabilities: Self.allCapabilities,
                                          notes: [L10n.text("当前画面和读数来自模拟相机")])
    }

    public static let allCapabilities: Set<CameraCapability> = [
        .liveView, .stillCapture, .bulbCapture, .rawOutput,
        .isoControl, .shutterControl, .apertureControl,
        .manualFocusDrive, .batteryStatus
    ]

    // MARK: - Lifecycle

    public func connect() async throws {
        setStatus(CameraStatus(state: .connecting, model: "AstroField Simulator",
                               firmware: "sim-1", lens: "SIM 35mm f/2.8",
                               batteryPercent: batteryPercent,
                               capabilities: Self.allCapabilities,
                               notes: [L10n.text("当前画面和读数来自模拟相机")]))
        if simulateTiming { try? await sleep(0.35) }
        lock.withLock {
            connectedAt = Date()
            captureCount = 0
        }
        setStatus(CameraStatus(state: .connected, model: "AstroField Simulator",
                               firmware: "sim-1", lens: "SIM 35mm f/2.8",
                               batteryPercent: batteryPercent,
                               capabilities: Self.allCapabilities,
                               notes: [L10n.text("当前画面和读数来自模拟相机")]))
    }

    public func disconnect() async {
        lock.withLock {
            liveViewOn = false
            connectedAt = nil
        }
        setStatus(CameraStatus(state: .disconnected, model: "AstroField Simulator",
                               capabilities: Self.allCapabilities,
                               notes: [L10n.text("模拟设备已断开")]))
    }

    // MARK: - Settings

    public func apply(_ settings: ExposureSettings) async throws {
        guard status.state.isConnected else { throw CameraError.disconnected }
        guard (32...102400).contains(settings.iso) else {
            throw CameraError.unsupported("ISO \(settings.iso)")
        }
        guard settings.exposureSeconds > 0, settings.exposureSeconds <= 900 else {
            throw CameraError.unsupported(L10n.text("曝光 %@s", settings.exposureSeconds))
        }
        if let aperture = settings.commandedAperture, !(1.0...22.0).contains(aperture) {
            throw CameraError.unsupported(L10n.text("光圈 f/%@", aperture))
        }
        lock.withLock { self.settings = settings }
    }

    // MARK: - Capture

    public func capture(sequence: Int) async throws -> ImageRecord {
        guard status.state.isConnected else { throw CameraError.disconnected }

        var busySeconds: Double?
        var downloadExtra: Double = 0
        var forcedError: String?
        let (fault, count, settings, sigma, sceneSnapshot) = lock.withLock {
            (faultQueue.isEmpty ? nil : faultQueue.removeFirst(), captureCount, self.settings,
             focusModel.focusSigma, scene)
        }
        switch fault {
        case .failNextCapture(let why): forcedError = why
        case .busy(let seconds): busySeconds = seconds
        case .slowDownload(let seconds): downloadExtra = seconds
        case .disconnectAfter(let threshold) where count >= threshold:
            lock.withLock { liveViewOn = false }
            setStatus(CameraStatus(state: .error(L10n.text("模拟断连")),
                                   model: "AstroField Simulator",
                                   capabilities: Self.allCapabilities,
                                   notes: [L10n.text("模拟断连")]))
            throw CameraError.disconnected
        default: break
        }

        if let busySeconds {
            if simulateTiming { try? await sleep(busySeconds) }
        }
        if let forcedError {
            throw CameraError.captureFailed(forcedError)
        }
        if simulateTiming {
            try? await sleep(settings.exposureSeconds + downloadExtra)
        }

        let time = lock.withLock { simulationTime() }
        let sky = SimulatorSky(scene: sceneSnapshot)
        let luma = sky.render(settings: settings,
                              focusSigma: sigma,
                              timeSeconds: time,
                              width: sceneSnapshot.width,
                              height: sceneSnapshot.height,
                              seedOffset: UInt64(bitPattern: Int64(sequence)),
                              isLive: false)
        let preview = luma.downsampled(maxWidth: 1200).displayImage()
        let thumbnail = luma.downsampledMax(maxWidth: 140).displayImage()
        let record = ImageRecord(sequence: sequence,
                                 source: .simulator,
                                 fileURL: nil,
                                 settings: settings,
                                 width: luma.width,
                                 height: luma.height,
                                 isRaw: true,
                                 metrics: nil,
                                 preview: preview,
                                 thumbnail: thumbnail,
                                 analysisLuma: luma,
                                 note: L10n.text("模拟图像，%@", sceneSnapshot.condition.displayName))
        lock.withLock {
            captureCount += 1
            lastCapture = record
        }
        return record
    }

    // MARK: - Live view

    public func startLiveView() async throws {
        guard status.state.isConnected else { throw CameraError.disconnected }
        lock.withLock { liveViewOn = true }
    }

    public func stopLiveView() async {
        lock.withLock { liveViewOn = false }
    }

    public func livePreview() async throws -> LivePreview? {
        guard let luma = try await liveLumaPreview() else { return nil }
        guard let image = luma.displayImage() else { return nil }
        let (sequence, stretch) = lock.withLock { (liveSequence, liveStretch) }

        // The analysis image keeps the simulator's existing auto-stretched
        // preview. The monitor gets the same shared stretch the Nikon path uses,
        // so gain/black controls behave identically across sources.
        var display: CGImage?
        var stats: LiveViewStretchStats?
        if let linear = luma.displayImage(low: 0, high: max(1, luma.maxValue), gamma: 1),
           let result = LiveViewStretch.stretch(linear, settings: stretch) {
            display = result.image
            stats = result.stats
        }
        return LivePreview(sequence: sequence, image: image,
                           width: luma.width, height: luma.height,
                           isSimulated: true,
                           displayImage: display, stretchStats: stats)
    }

    public func setLiveStretch(_ settings: LiveViewStretchSettings) {
        lock.lock(); liveStretch = settings; lock.unlock()
    }

    /// Raw luminance of the next live frame. Focus measurement uses this directly
    /// instead of round-tripping through an 8-bit display image.
    public func liveLumaPreview() async throws -> LumaImage? {
        guard status.state.isConnected else { return nil }
        let snapshot = lock.withLock { () -> (SimulatorScene, ExposureSettings, Double, Double, UInt64)? in
            guard liveViewOn else { return nil }
            liveSequence &+= 1
            return (scene, self.settings, focusModel.focusSigma, simulationTime(), liveSequence)
        }
        guard let (sceneSnapshot, settings, sigma, time, sequence) = snapshot else { return nil }

        let width = max(160, sceneSnapshot.liveWidth)
        let height = max(90, Int(Double(width) * Double(sceneSnapshot.height) / Double(sceneSnapshot.width)))
        let sky = SimulatorSky(scene: sceneSnapshot)
        return sky.render(settings: settings,
                          focusSigma: sigma,
                          timeSeconds: time,
                          width: width,
                          height: height,
                          seedOffset: sequence,
                          isLive: true)
    }

    // MARK: - Focus

    public func focusDrive(direction: FocusDirection, steps: Int) async throws {
        guard status.state.isConnected else { throw CameraError.disconnected }
        guard status.capabilities.contains(.manualFocusDrive) else {
            throw CameraError.unsupported("MFDrive")
        }
        guard steps >= 0 else { throw CameraError.unsupported(L10n.text("负步数")) }
        if simulateTiming { try? await sleep(focusModel.responseDelay) }
        lock.withLock { focusModel.move(direction: direction, steps: steps) }
    }

    // MARK: - Test / UI controls

    public func updateScene(_ update: (inout SimulatorScene) -> Void) {
        lock.lock()
        update(&scene)
        lock.unlock()
    }

    public func setCondition(_ condition: SkyCondition) {
        lock.lock()
        scene.condition = condition
        lock.unlock()
    }

    /// Puts the simulated lens cap on or off. Covered frames contain no stars
    /// and no light-pollution gradient; they are the source for master darks.
    public func setLensCovered(_ covered: Bool) {
        lock.lock()
        scene.lensCovered = covered
        lock.unlock()
    }

    public func setFocus(position: Double) {
        lock.lock()
        focusModel.position = min(focusModel.maxPosition,
                                  max(focusModel.minPosition, position))
        lock.unlock()
    }

    public func resetFocusToBest() {
        lock.lock()
        focusModel.position = focusModel.bestPosition
        focusModel.lastDirection = nil
        lock.unlock()
    }

    public var focusPosition: Double {
        lock.lock(); defer { lock.unlock() }
        return focusModel.position
    }

    public var lastCapturedRecord: ImageRecord? {
        lock.lock(); defer { lock.unlock() }
        return lastCapture
    }

    // MARK: - Helpers

    private func simulationTime() -> Double {
        if let fixedSimulationTime { return fixedSimulationTime }
        guard let connectedAt else { return 0 }
        return Date().timeIntervalSince(connectedAt)
    }

    private func sleep(_ seconds: Double) async throws {
        guard seconds > 0 else { return }
        let scaled = seconds / max(timeScale, 0.01)
        guard scaled > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(min(scaled, 3600) * 1_000_000_000))
    }

    private func setStatus(_ status: CameraStatus) {
        lock.lock()
        statusStorage = status
        lock.unlock()
        onStatusChange?(status)
    }
}
