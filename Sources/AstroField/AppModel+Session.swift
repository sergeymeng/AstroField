import AppKit
import AstroFieldKit
import Foundation

/// Each run owns its write queue and quality baselines. A pending export can
/// finish in the original directory without keeping another run's UI busy.
@MainActor
final class SessionPipeline {
    var qualityEngines: [String: QualityEngine] = [:]
    var analysis: Task<Void, Never>?
    var writes: Task<Void, Never>?
    var writeFailure: Error?
    var lightCount = 0

    @discardableResult
    func enqueue<T: Sendable>(_ operation: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let preceding = writes
        let task = Task {
            await preceding?.value
            return await operation()
        }
        writes = Task { _ = await task.value }
        return task
    }
}

extension AppModel {
    var canExportStack: Bool {
        guard sessionInfo != nil else { return false }
        return stack.mode == .trails ? trailStacker != nil : stacker != nil && stack.accepted >= 2
    }

    var canStackSession: Bool {
        sessionInfo != nil && sessionPipeline.lightCount >= 2 && !sessionStack.isRunning
            && !isRunning && !darkCollecting && !autoExposure.isRunning
    }

    func endRecordingSession() {
        sessionStore.endSession()
        sessionInfo = nil
        sessionFrameCount = 0
        sessionLastExport = nil
        sessionStack = SessionStackUIState()
        sessionPipeline = SessionPipeline()
    }

    func beginSessionForNewRun() {
        endRecordingSession()
        do {
            let info = try sessionStore.beginSession()
            sessionInfo = info
            appendLog(L10n.text("会话目录：%@", info.directory.path))
        } catch {
            appendLog(L10n.text("会话目录创建失败：%@", error), level: .error)
            showToast(L10n.text("会话目录创建失败，照片不会写入会话"), kind: .error)
        }
    }

    func ensureSession() {
        if sessionInfo == nil { beginSessionForNewRun() }
    }

    /// The analysis task uses the actual, committed sidecar. The simulator TIFF
    /// name must survive even when analysis runs faster than the disk write.
    @discardableResult
    func persistFrame(_ record: ImageRecord, role: SessionRole) -> Task<FrameSidecar?, Never>? {
        guard let session = sessionInfo else { return nil }
        let sidecar = FrameSidecar(frameID: record.id, sessionID: session.id,
                                   sequence: record.sequence, timestamp: record.timestamp,
                                   role: role, source: record.source, originalPath: record.fileURL?.path,
                                   settings: record.settings, width: record.width, height: record.height,
                                   metrics: record.metrics.map { MetricsSnapshot($0) },
                                   verdict: record.verdict.map { VerdictSnapshot($0) },
                                   qualityGroup: record.qualityGroup, note: record.note,
                                   darkApplied: record.darkApplied != nil)
        let image = record.source == .simulator ? record.analysisLuma : nil
        let store = sessionStore
        let pipeline = sessionPipeline
        return pipeline.enqueue { [weak self] in
            do {
                let saved = try await Task.detached(priority: .utility) {
                    if let image {
                        return try store.writeTIFFFrame(image, sidecar: sidecar, in: session)
                    }
                    try store.writeSidecar(sidecar, in: session)
                    return sidecar
                }.value
                // The filmstrip spans sessions. Keep the path with the frame,
                // but count only writes that belong to the visible session.
                if let name = saved.fileName {
                    self?.simulatorFiles[saved.frameID] = session.directory.appendingPathComponent(name)
                    self?.pruneLuma()
                }
                if saved.role == .light { pipeline.lightCount += 1 }
                if self?.sessionInfo?.id == session.id { self?.sessionFrameCount += 1 }
                return saved
            } catch {
                pipeline.writeFailure = error
                self?.reportWriteFailure(error, for: session)
                return nil
            }
        }
    }

    func reportWriteFailure(_ error: Error, for session: SessionInfo) {
        let message = L10n.text("会话写入失败：%@", error)
        appendLog("[\(session.name)] \(message)", level: .error)
        if sessionInfo?.id == session.id { showToast(message, kind: .error) }
    }

    func exportStackImage() {
        guard let session = sessionInfo else {
            showToast(L10n.text("先开始一次拍摄"), kind: .warning)
            return
        }
        guard canExportStack else {
            showToast(L10n.text("还没有可导出的叠加图"), kind: .warning)
            return
        }
        let trails = stack.mode == .trails
        let name = trails ? "stack-trails" : "stack-mean"
        let store = sessionStore
        let mean = stacker
        let trail = trailStacker
        sessionPipeline.enqueue { [weak self] in
            do {
                let url = try await Task.detached(priority: .utility) {
                    guard let image = trails ? trail?.current() : mean?.currentMean() else { return nil as URL? }
                    return try store.exportStack(image, name: name, in: session).tiff
                }.value
                guard let self, self.sessionInfo?.id == session.id, let url else { return }
                self.sessionLastExport = url
                self.appendLog(L10n.text("已导出%@：%@", trails ? L10n.text("星轨") : L10n.text("叠加"), url.lastPathComponent))
                self.showToast(L10n.text("已导出 %@", url.lastPathComponent), kind: .success)
            } catch {
                self?.reportWriteFailure(error, for: session)
            }
        }
    }

    func exportSessionReport() {
        guard let session = sessionInfo else {
            showToast(L10n.text("先开始一次拍摄"), kind: .warning)
            return
        }
        let store = sessionStore
        let pipeline = sessionPipeline
        // Snapshot before enqueuing the barrier. Later frames wait behind the
        // report and cannot slip in with blank metrics or create a wait cycle.
        let pending = pipeline.analysis
        pipeline.enqueue { [weak self] in
            await pending?.value
            do {
                if let failure = pipeline.writeFailure { throw failure }
                let urls = try await Task.detached(priority: .utility) {
                    try store.writeReport(in: session)
                }.value
                guard let self, self.sessionInfo?.id == session.id else { return }
                self.sessionLastExport = urls.json
                self.appendLog(L10n.text("会话报告：%@", urls.json.lastPathComponent))
                self.showToast(L10n.text("报告已写入会话目录"), kind: .success)
            } catch {
                self?.reportWriteFailure(error, for: session)
            }
        }
    }

    func revealSession() {
        guard let directory = sessionInfo?.directory else { return }
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }

    func stackSession() {
        guard let session = sessionInfo, canStackSession else { return }
        let store = sessionStore
        let library = darkEnabled ? darkLibrary : nil
        let pendingWrites = sessionPipeline.writes
        sessionStack = SessionStackUIState(isRunning: true, processed: 0, total: 0,
                                           message: L10n.text("读取会话…"))
        appendLog(L10n.text("自动叠加：读取会话 %@", session.name))
        Task.detached(priority: .userInitiated) { [weak self] in
            await pendingWrites?.value
            let frames = store.frames(in: session.directory).filter {
                $0.sessionID == session.id && $0.role == .light
            }
            guard frames.count >= 2 else {
                await self?.finishStack(error: L10n.text("会话里的亮场帧太少（%@）", frames.count), for: session)
                return
            }
            await self?.showStackProgress(0, of: frames.count, for: session)
            let stacker = SessionStacker(maxWidth: 2_000)
            var failures = 0
            for (index, frame) in frames.enumerated() {
                let url = frame.fileName.map { session.directory.appendingPathComponent($0) }
                    ?? frame.originalPath.map { URL(fileURLWithPath: $0) }
                if let url, var image = ImageLoader.luma(url: url, maxWidth: 2_000) {
                    if let library,
                       let meta = library.match(iso: frame.settings.iso,
                                                exposureSeconds: frame.settings.exposureSeconds,
                                                source: frame.source,
                                                width: image.width, height: image.height),
                       let master = library.load(meta: meta) {
                        image = DarkSubtraction.subtract(master, from: image)
                    }
                    stacker.add(image)
                } else {
                    failures += 1
                }
                await self?.showStackProgress(index + 1, of: frames.count, for: session)
            }
            let summary = stacker.summary
            var message = String(format: L10n.text("叠加 %d 张，拒绝 %d 张，覆盖 %.0f%%"),
                                 summary.accepted, summary.rejected, summary.coverage * 100)
            if failures > 0 { message += L10n.text("，解码失败 %@", failures) }
            if !summary.reasonText.isEmpty { message += L10n.text("（%@）", summary.reasonText) }
            guard let result = stacker.result() else {
                await self?.finishStack(error: L10n.text("没有可叠加的帧") + L10n.text("；") + message, for: session)
                return
            }
            do {
                let urls = try store.exportStack(result.image, name: "auto-stack", in: session)
                await self?.finishStack(summary, url: urls.tiff, message: message, for: session)
            } catch {
                await self?.finishStack(error: L10n.text("导出失败：%@", error), for: session)
            }
        }
    }

    private func showStackProgress(_ count: Int, of total: Int, for session: SessionInfo) {
        guard sessionInfo?.id == session.id else { return }
        sessionStack.total = total
        sessionStack.processed = count
        sessionStack.message = L10n.text("解码 %@/%@", count, total)
    }

    private func finishStack(_ summary: SessionStackSummary, url: URL, message: String, for session: SessionInfo) {
        guard sessionInfo?.id == session.id else { return }
        sessionStack.isRunning = false
        sessionStack.summary = summary
        sessionStack.exportURL = url
        sessionStack.message = message
        appendLog(L10n.text("自动叠加：%@", message))
        showToast(L10n.text("已导出 %@", url.lastPathComponent), kind: .success)
    }

    private func finishStack(error: String, for session: SessionInfo) {
        guard sessionInfo?.id == session.id else { return }
        sessionStack.isRunning = false
        sessionStack.message = error
        appendLog(L10n.text("自动叠加失败：%@", error), level: .warning)
        showToast(L10n.text("自动叠加失败：%@", error), kind: .warning)
    }
}
