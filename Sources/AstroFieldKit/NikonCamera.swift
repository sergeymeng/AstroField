import Foundation
import CoreGraphics
import AFSpikeCore

/// Serial engine that owns ICCCamera on its own run-loop thread. All camera calls
/// are funneled through this queue, matching ImageCaptureCore's run-loop delivery.
final class ICCEngine: @unchecked Sendable {
    private let camera: ICCCamera
    private let condition = NSCondition()
    private var queue: [() -> Void] = []
    private var thread: Thread?
    private var stopped = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []

    init(camera: ICCCamera = ICCCamera()) {
        self.camera = camera
    }

    var log: ((String) -> Void)? {
        didSet { camera.log = log }
    }

    func start() async {
        let waitingForStop = condition.withLock {
            if thread != nil { return stopped }
            stopped = false
            let worker = Thread { [weak self] in self?.run() }
            worker.name = "AstroField.ICCEngine"
            worker.qualityOfService = .userInitiated
            thread = worker
            worker.start()
            return false
        }
        if waitingForStop {
            await stop()
            await start()
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            guard thread != nil else {
                condition.unlock()
                continuation.resume()
                return
            }
            stopped = true
            stopWaiters.append(continuation)
            condition.broadcast()
            condition.unlock()
        }
    }

    func perform<T>(_ body: @escaping (ICCCamera) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            condition.lock()
            guard thread != nil, !stopped else {
                condition.unlock()
                continuation.resume(throwing: CameraError.disconnected)
                return
            }
            let camera = self.camera
            queue.append {
                do {
                    continuation.resume(returning: try body(camera))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            condition.broadcast()
            condition.unlock()
        }
    }

    private func run() {
        while true {
            condition.lock()
            if queue.isEmpty && !stopped {
                _ = condition.wait(until: Date().addingTimeInterval(0.1))
            }
            if queue.isEmpty && stopped {
                thread = nil
                let waiters = stopWaiters
                stopWaiters.removeAll()
                condition.unlock()
                waiters.forEach { $0.resume() }
                return
            }
            let work = queue.isEmpty ? nil : queue.removeFirst()
            condition.unlock()
            autoreleasepool {
                if let work { work() }
                // Keep removal and close notifications flowing during the
                // interval between shots, even when preview is suppressed.
                else { camera.pump(0.005) }
            }
        }
    }
}

/// Real Nikon adapter. Sharing the CameraDevice interface keeps the same plan,
/// state machine, analysis and UI as the simulator and playback sources.
///
/// Session handling: `ICCCamera` reports a closed PTP session or a removed
/// device through its delegate. The adapter turns that into an error status and
/// one `onSessionLost` callback; `reconnect()` rebuilds the ICC session from
/// scratch (browser, session, remote mode) without duplicating the engine.
public final class NikonCamera: CameraDevice, @unchecked Sendable {
    public let id = UUID()
    public var kind: CameraKind { .nikon }
    public var displayName: String { "Nikon USB" }

    private let lock = NSLock()
    private var statusStorage: CameraStatus
    public var status: CameraStatus { lock.withLock { statusStorage } }
    private var statusHandler: ((CameraStatus) -> Void)?
    public var onStatusChange: ((CameraStatus) -> Void)? {
        get { lock.withLock { statusHandler } }
        set { lock.withLock { statusHandler = newValue } }
    }

    private let engine: ICCEngine
    // The ICC driver owns the actual LiveView state. Keep only the caller's
    // intent here so a still capture does not permanently disable previews.
    private var liveViewRequested = false
    private var appliedSettings: ExposureSettings?
    private var manualLens = false
    private var outputDirectory: URL
    private var lastLog: String?
    private var liveStretch = LiveViewStretchSettings.default

    /// Guards against re-entrant lifecycle work and stale reconnects.
    private var generation = 0
    private var reconnecting = false
    private var suppressSessionLoss = true
    private var sessionLossNotified = false

    /// Called on the ICC engine thread when the camera closes the PTP session
    /// or disappears from USB. The UI must hop to its own actor.
    private var lossHandler: ((String) -> Void)?
    public var onSessionLost: ((String) -> Void)? {
        get { lock.withLock { lossHandler } }
        set { lock.withLock { lossHandler = newValue } }
    }
    /// Called after `reconnect()` successfully rebuilt the session.
    private var restoredHandler: (() -> Void)?
    public var onSessionRestored: (() -> Void)? {
        get { lock.withLock { restoredHandler } }
        set { lock.withLock { restoredHandler = newValue } }
    }
    /// Filtered ICC log lines useful for diagnosing session loss.
    private var diagnosticHandler: ((String) -> Void)?
    public var onDiagnostic: ((String) -> Void)? {
        get { lock.withLock { diagnosticHandler } }
        set { lock.withLock { diagnosticHandler = newValue } }
    }

    public convenience init(outputDirectory: URL? = nil) {
        self.init(outputDirectory: outputDirectory, engine: ICCEngine())
    }

    init(outputDirectory: URL? = nil, engine: ICCEngine) {
        self.engine = engine
        self.outputDirectory = outputDirectory ?? NikonCamera.defaultOutputDirectory()
        self.statusStorage = CameraStatus(state: .disconnected, model: "Nikon",
                                          capabilities: [],
                                          notes: [L10n.text("尚未连接")])
        engine.log = { [weak self] line in
            guard let self else { return }
            self.lock.withLock { self.lastLog = line }
            let lower = line.lowercased()
            if lower.contains("session") || lower.contains("removed")
                || lower.contains("error") || lower.contains("failed") {
                self.onDiagnostic?(line)
            }
        }
    }

    public static func connectionMessage(for error: Error) -> String {
        guard let icc = error as? ICCError else { return String(describing: error) }
        switch icc {
        case .noCamera:
            return L10n.text("找不到相机。请检查 USB 数据线和机身的 MTP/PTP 设置。")
        case .notConnected:
            return L10n.text("相机会话已关闭。请确认机身已开机。")
        case .sessionFailed(let detail):
            return L10n.text("无法打开相机会话：%@", detail)
        case .timeout(let operation):
            return L10n.text("相机响应超时：%@", operation)
        case .transport(let detail):
            return L10n.text("USB 传输中断：%@", detail)
        case .ptp(let opcode, let response):
            return String(format: L10n.text("PTP 命令 0x%04X 失败，机身返回 0x%04X"), opcode, response)
        case .invalidResponse(let detail):
            return L10n.text("机身返回了无法识别的数据：%@", detail)
        case .fileIO(let detail):
            return L10n.text("相机文件读写失败：%@", detail)
        }
    }

    public static func defaultOutputDirectory() -> URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures")
        return pictures.appendingPathComponent("AstroField", isDirectory: true)
    }

    public func setOutputDirectory(_ url: URL) {
        lock.withLock { outputDirectory = url }
    }

    public func setLiveStretch(_ settings: LiveViewStretchSettings) {
        lock.withLock { liveStretch = settings }
    }

    public func setManualLens(_ enabled: Bool) {
        lock.withLock {
            if appliedSettings?.usesManualLens != enabled { appliedSettings = nil }
            manualLens = enabled
        }
    }

    // MARK: - Lifecycle

    public func connect() async throws {
        let gen = beginGeneration()
        setStatus(CameraStatus(state: .connecting, model: "Nikon",
                               capabilities: [], notes: [L10n.text("正在打开 ICC 会话")]))
        await engine.start()
        do {
            let status = try await openSession(timeout: 15)
            guard isCurrent(gen) else { throw CameraError.disconnected }
            finishSessionOpen(status)
        } catch {
            setStatus(CameraStatus(state: .error(Self.connectionMessage(for: error)), model: "Nikon",
                                   capabilities: [], notes: [L10n.text("连接失败：%@", logTail ?? "")]))
            await closeICCSession()
            await engine.stop()
            throw error
        }
    }

    /// Rebuild the ICC browser and session after the camera closed it.
    /// Re-read the lens and camera properties in case they changed offline.
    public func reconnect() async throws {
        let gen = try lock.withLock {
            guard !reconnecting else { throw CameraError.busy(L10n.text("正在重连")) }
            reconnecting = true
            generation &+= 1
            suppressSessionLoss = true
            liveViewRequested = false
            appliedSettings = nil
            return generation
        }
        defer { lock.withLock { reconnecting = false } }

        await closeICCSession()
        await engine.stop()
        guard isCurrent(gen) else { throw CameraError.disconnected }
        await engine.start()
        do {
            let status = try await openSession(timeout: 6)
            guard isCurrent(gen) else { throw CameraError.disconnected }
            finishSessionOpen(status)
            onSessionRestored?()
        } catch {
            // Stop the browser while the engine is still pumping its run loop;
            // otherwise the next attempt would inherit a browser tied to a
            // stopped thread.
            await closeICCSession()
            await engine.stop()
            throw error
        }
    }

    public func disconnect() async {
        lock.withLock {
            generation &+= 1
            suppressSessionLoss = true
            sessionLossNotified = true
            liveViewRequested = false
            appliedSettings = nil
        }
        // ICCCamera.close() also ends LiveView if necessary.
        await closeICCSession()
        await engine.stop()
        setStatus(CameraStatus(state: .disconnected, model: "Nikon",
                               capabilities: [], notes: [L10n.text("已断开")]))
    }

    // MARK: - Settings

    public func apply(_ settings: ExposureSettings) async throws {
        guard status.state.isConnected else { throw CameraError.disconnected }
        do {
            try await engine.perform { [self] camera in
                let (supportsAperture, manual) = lock.withLock {
                    // Do not allow a partially applied plan to use cached metadata.
                    appliedSettings = nil
                    return (statusStorage.capabilities.contains(.apertureControl),
                            manualLens || settings.usesManualLens)
                }
                guard let iso = UInt16(exactly: settings.iso), iso > 0 else {
                    throw ICCError.invalidResponse("ISO \(settings.iso) out of range")
                }
                var effective = settings
                if manual { effective.usesManualLens = true }
                else if !supportsAperture { effective.aperture = nil }
                do {
                    try camera.setCameraMode(remote: true)
                    try camera.setManualMode()
                    do {
                        try camera.setExposureTime(seconds: settings.exposureSeconds)
                    } catch ICCError.ptp(let opcode, let code) where settings.exposureSeconds > 30 {
                        let detail = Self.connectionMessage(for: ICCError.ptp(opcode: opcode, code: code))
                        throw CameraError.unsupported(L10n.text(
                            "机身拒绝了 %@ 秒定时曝光，请检查扩展快门设置。%@",
                            settings.exposureSeconds, detail))
                    }
                    try camera.setUInt16(PTPProperty.exposureIndex, iso)
                    if let aperture = effective.commandedAperture {
                        guard let units = UInt16(exactly: (aperture * 100).rounded()), units > 0 else {
                            throw ICCError.invalidResponse("aperture \(aperture) out of range")
                        }
                        try camera.setUInt16(PTPProperty.fNumber, units)
                    }
                    try camera.setCompression(settings.compression == .raw ? .raw : .jpegFine)
                } catch {
                    // Read back the body for diagnostics, never as permission
                    // to release the shutter after a partial write.
                    if case ICCError.transport = error {
                        noteSessionLost(String(describing: error))
                    } else if camera.isSessionOpen {
                        let actual = camera.snapshot()
                        onDiagnostic?("PTP settings after error: \(actual)")
                    }
                    throw error
                }
                lock.withLock { appliedSettings = effective }
            }
        } catch let error as CameraError {
            throw error
        } catch {
            throw CameraError.unsupported(L10n.text("设置参数失败：%@", error))
        }
    }

    // MARK: - Capture

    public func capture(sequence: Int) async throws -> ImageRecord {
        guard status.state.isConnected else { throw CameraError.disconnected }
        do {
            return try await engine.perform { [self] camera in
                let (applied, directory) = lock.withLock { (appliedSettings, outputDirectory) }
                guard let settings = applied else {
                    throw CameraError.captureFailed(L10n.text("请先成功应用拍摄参数"))
                }
                let capture = try camera.capture(to: directory,
                                                 compression: settings.compression == .raw ? .raw : .jpegFine,
                                                 exposure: settings.exposureSeconds,
                                                 remoteMode: true,
                                                 timeout: 300)
                let dims = ImageLoader.dimensions(url: capture.url) ?? (0, 0)
                return ImageRecord(sequence: sequence,
                                   source: .nikon,
                                   fileURL: capture.url,
                                   settings: settings,
                                   width: dims.0,
                                   height: dims.1,
                                   isRaw: settings.compression == .raw,
                                   note: L10n.text("Nikon USB，%@", capture.url.lastPathComponent))
            }
        } catch let error as CameraError {
            throw error
        } catch {
            if case ICCError.transport = error { noteSessionLost(String(describing: error)) }
            throw CameraError.captureFailed(String(describing: error))
        }
    }

    // MARK: - Live view

    public func startLiveView() async throws {
        guard status.state.isConnected else { throw CameraError.disconnected }
        try await engine.perform { [self] camera in
            try camera.startLiveView()
            lock.withLock { liveViewRequested = true }
        }
    }

    public func stopLiveView() async {
        _ = try? await engine.perform { [self] camera in
            lock.withLock { liveViewRequested = false }
            if camera.isLiveViewActive { try camera.endLiveView() }
        }
    }

    public func livePreview() async throws -> LivePreview? {
        guard lock.withLock({ liveViewRequested }) else { return nil }
        return try await engine.perform { [self] camera -> LivePreview? in
            let (requested, stretch) = lock.withLock { (liveViewRequested, liveStretch) }
            guard requested else { return nil }
            // Idempotent. Still capture ends the hardware stream even when it
            // fails before download, so check it immediately before each read.
            try camera.startLiveView()
            let frame = try camera.fetchLiveViewFrame(timeout: 5)
            // Keep the decoded camera JPEG as the measurement frame. The
            // stretched copy is display-only and never reaches focus/analysis.
            guard let raw = ImageLoader.cgImage(fromJPEG: frame.jpeg) else { return nil }
            var display: CGImage?
            var stats: LiveViewStretchStats?
            if let result = LiveViewStretch.stretch(raw, settings: stretch) {
                display = result.image
                stats = result.stats
            }
            return LivePreview(sequence: frame.sequence,
                               image: raw,
                               width: frame.width,
                               height: frame.height,
                               timestamp: frame.timestamp,
                               isSimulated: false,
                               displayImage: display,
                               stretchStats: stats)
        }
    }

    // MARK: - Focus

    public func focusDrive(direction: FocusDirection, steps: Int) async throws {
        guard status.state.isConnected else { throw CameraError.disconnected }
        try await engine.perform { [self] camera in
            let allowed = lock.withLock {
                statusStorage.capabilities.contains(.manualFocusDrive)
                    && !manualLens && appliedSettings?.usesManualLens != true
            }
            guard allowed, let count = UInt32(exactly: steps), count > 0 else {
                throw CameraError.unsupported(L10n.text("MFDrive（镜头能力未确认）"))
            }
            let wasLive = camera.isLiveViewActive
            if !wasLive { try camera.startLiveView() }
            defer { if !wasLive { try? camera.endLiveView() } }
            let outcome = try camera.mfDrive(direction: UInt32(direction.rawValue),
                                             steps: count, timeout: 90)
            guard outcome == .completed else {
                throw CameraError.unsupported(L10n.text("镜头到达限位或无法完成指定步数"))
            }
        }
    }

    /// Turns the camera monitor off (PC mode required by the protocol) or back
    /// on (then restores remote mode so host settings stay authoritative).
    public func setScreen(on: Bool) async throws {
        guard status.state.isConnected else { throw CameraError.disconnected }
        do {
            try await engine.perform { camera in
                if on {
                    try camera.setMonitorOff(false)
                    try camera.setCameraMode(remote: true)
                } else {
                    try camera.setCameraMode(remote: false)
                    try camera.setMonitorOff(true)
                }
            }
        } catch {
            throw CameraError.unsupported(L10n.text("相机屏控制失败：%@", error))
        }
    }

    // MARK: - Finder frame

    /// One-off JPEG captured while searching for stars. It is written to a
    /// temporary directory and deleted after decoding; it never touches the
    /// session directory or the sequence counters.
    public struct FinderFrame: @unchecked Sendable {
        public var image: CGImage
        public var luma: LumaImage
    }

    public func captureFinderFrame(iso: Int, exposureSeconds: Double) async throws -> FinderFrame {
        guard status.state.isConnected else { throw CameraError.disconnected }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AstroField-Finder", isDirectory: true)
        let url = try await engine.perform { [self] camera -> URL in
            lock.withLock { appliedSettings = nil }
            guard let index = UInt16(exactly: iso), index > 0 else {
                throw ICCError.invalidResponse("ISO \(iso) out of range")
            }
            try camera.setCameraMode(remote: true)
            try camera.setManualMode()
            try camera.setUInt16(PTPProperty.exposureIndex, index)
            let capture = try camera.capture(to: directory,
                                             compression: .jpegFine,
                                             exposure: exposureSeconds,
                                             remoteMode: true,
                                             timeout: 120)
            return capture.url
        }
        defer { try? FileManager.default.removeItem(at: url) }
        guard let image = ImageLoader.preview(url: url, maxWidth: 2200),
              let luma = ImageLoader.luma(url: url, maxWidth: 2200) else {
            throw CameraError.io(L10n.text("无法读取找星试拍的 JPEG"))
        }
        return FinderFrame(image: image, luma: luma)
    }

    // MARK: - Session events

    private func noteSessionLost(_ reason: String) {
        lock.lock()
        if suppressSessionLoss || sessionLossNotified {
            lock.unlock()
            return
        }
        sessionLossNotified = true
        liveViewRequested = false
        appliedSettings = nil
        let current = statusStorage
        lock.unlock()

        let lost = CameraStatus(state: .error(L10n.text("ICC 会话已关闭")),
                                model: current.model,
                                firmware: current.firmware,
                                lens: current.lens,
                                batteryPercent: current.batteryPercent,
                                capabilities: current.capabilities,
                                notes: [L10n.text("ICC 会话断开：%@", reason)])
        setStatus(lost)
        onDiagnostic?("session lost: \(reason)")
        onSessionLost?(reason)
    }

    // MARK: - Lifecycle helpers

    private func beginGeneration() -> Int {
        lock.lock()
        generation &+= 1
        let gen = generation
        suppressSessionLoss = true
        sessionLossNotified = false
        lock.unlock()
        return gen
    }

    private func isCurrent(_ gen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return gen == generation
    }

    func finishSessionOpen(_ status: CameraStatus) {
        lock.lock()
        liveViewRequested = false
        appliedSettings = nil
        suppressSessionLoss = false
        sessionLossNotified = false
        lock.unlock()
        setStatus(status)
    }

    private func closeICCSession() async {
        _ = try? await engine.perform { camera in
            camera.close()
            // Drain any pending ImageCaptureCore events before the worker exits.
            camera.pump(0.3)
        }
    }

    private func openSession(timeout: TimeInterval) async throws -> CameraStatus {
        try await engine.perform { [weak self] camera -> CameraStatus in
            camera.delegate = self
            try camera.connect(timeout: timeout)
            var notes: [String] = ["ICC PTP passthrough"]
            do {
                try camera.setCameraMode(remote: true)
                notes.append(L10n.text("remote mode：主机参数生效"))
            } catch {
                notes.append(L10n.text("remote mode 切换失败"))
            }
            let snapshot = camera.snapshot()
            guard camera.isSessionOpen else { throw ICCError.notConnected }
            let caps = Self.capabilities(for: snapshot)
            if caps.contains(.manualFocusDrive) {
                notes.append(L10n.text("MFDrive 未自动探测（避免移动镜头）；Z7 II 100 步已实测"))
            }
            notes.append(L10n.text("关屏需切回 PC mode 设置"))
            return CameraStatus(state: .connected,
                                model: camera.deviceName ?? "Nikon",
                                batteryPercent: snapshot.batteryLevel,
                                capabilities: caps,
                                notes: notes)
        }
    }

    /// Discovery must never change aperture, file format or exposure, or
    /// move the lens. Actual writes are validated at the user's request.
    static func capabilities(for snapshot: ICCSnapshot) -> Set<CameraCapability> {
        var caps: Set<CameraCapability> = [.liveView, .stillCapture, .bulbCapture, .monitorControl]
        if snapshot.batteryLevel != nil { caps.insert(.batteryStatus) }
        if snapshot.compression != nil { caps.insert(.rawOutput) }
        if snapshot.exposureIndex != nil { caps.insert(.isoControl) }
        if snapshot.exposureTime != nil { caps.insert(.shutterControl) }
        if let aperture = snapshot.fNumber, aperture > 0, aperture != .max {
            caps.formUnion([.apertureControl, .manualFocusDrive])
        }
        return caps
    }

    // MARK: - Helpers

    public var logTail: String? { lock.withLock { lastLog } }

    private func setStatus(_ status: CameraStatus) {
        lock.lock()
        statusStorage = status
        lock.unlock()
        onStatusChange?(status)
    }
}

extension NikonCamera: ICCCameraDelegate {
    public func cameraDidOpenSession(_ camera: ICCCamera, name: String) {}

    public func camera(_ camera: ICCCamera, didCloseSessionWithError error: Error?) {
        if let error {
            noteSessionLost("session closed: \(error.localizedDescription)")
        } else {
            noteSessionLost("session closed")
        }
    }

    public func camera(_ camera: ICCCamera, didReceive event: PTPEvent) {}

    public func cameraWasRemoved(_ camera: ICCCamera) {
        noteSessionLost("device removed")
    }
}
