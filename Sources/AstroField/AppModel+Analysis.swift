import AstroFieldKit
import Foundation

extension AppModel {
    func addRecord(_ record: ImageRecord, role: SessionRole = .light) {
        records.append(record)
        sequenceCounter = max(sequenceCounter, record.sequence)
        if !userPinnedSelection {
            selectedID = record.id
            meteorCandidates = []
            clearInspection()
            analysisMetrics = record.metrics
            analysisNote = L10n.text("正在载入 %@…", record.displayName)
        }
        pruneLuma()
        let saved = persistFrame(record, role: role)
        enqueueAnalysis(record, role: role, saved: saved)
    }

    func pruneLuma() {
        guard records.count > 14 else { return }
        for index in 0..<(records.count - 14) where records[index].analysisLuma != nil {
            let record = records[index]
            // Until the backing TIFF exists, this buffer is the only copy.
            if record.fileURL != nil || simulatorFiles[record.id] != nil {
                records[index].analysisLuma = nil
            }
        }
    }

    private func enqueueAnalysis(_ record: ImageRecord, role: SessionRole,
                                 saved: Task<FrameSidecar?, Never>?) {
        let pipeline = sessionPipeline
        let prior = pipeline.analysis
        let library = darkEnabled ? darkLibrary : nil
        let store = sessionStore
        let session = sessionInfo
        let runID = currentRunID
        let groupID = activeGroup?.id
        pipeline.analysis = Task { [weak self] in
            await prior?.value
            var updated = await Task.detached(priority: .utility) {
                Self.analyze(record, darkLibrary: library)
            }.value
            var action: QualityAction = .none
            if let metrics = updated.metrics {
                let key = record.qualityGroup ?? "default"
                // Trial and focus frames do not change the sequence baseline.
                var engine = role == .light ? pipeline.qualityEngines[key] ?? QualityEngine() : QualityEngine()
                (updated.verdict, action) = engine.observe(metrics)
                if role == .light { pipeline.qualityEngines[key] = engine }
            }
            let active = self?.sessionPipeline === pipeline && self?.currentRunID == runID
            // A completed group's quality must not move the lens during the next one.
            if self?.activeGroup?.id != groupID { action = .none }
            self?.finishAnalysis(updated, action: action, inSequence: active && role == .light)
            if active && (role == .light || (role == .trial && self?.isRunning == false)) {
                await self?.stackIfNeeded(updated)
            }

            // Old runs still finish their sidecars. They never write through
            // another session's queue and never invoke its quality controls.
            guard let session, var sidecar = await saved?.value else { return }
            sidecar.metrics = updated.metrics.map { MetricsSnapshot($0) }
            sidecar.verdict = updated.verdict.map { VerdictSnapshot($0) }
            sidecar.darkApplied = updated.darkApplied != nil
            do {
                try await Task.detached(priority: .utility) { [sidecar] in
                    try store.writeSidecar(sidecar, in: session)
                }.value
            } catch {
                pipeline.writeFailure = error
                self?.reportWriteFailure(error, for: session)
            }
        }
    }

    nonisolated private static func analyze(_ record: ImageRecord, darkLibrary: DarkLibrary?) -> ImageRecord {
        var updated = record
        if updated.analysisLuma == nil, let url = updated.fileURL {
            updated.analysisLuma = ImageLoader.luma(url: url, maxWidth: 2200)
            updated.preview = updated.preview ?? ImageLoader.preview(url: url, maxWidth: 1800)
        }
        if updated.metrics == nil, var image = updated.analysisLuma {
            if let library = darkLibrary,
               let meta = library.match(iso: record.settings.iso,
                                        exposureSeconds: record.settings.exposureSeconds,
                                        source: record.source, width: image.width, height: image.height),
               let master = library.load(meta: meta) {
                image = DarkSubtraction.subtract(master, from: image)
                updated.darkApplied = String(format: L10n.text("暗场 ISO %d / %@ / %d 帧"), meta.iso,
                                             CapturePlan.formatDuration(meta.exposureSeconds), meta.frameCount)
                updated.preview = image.downsampled(maxWidth: 1200).displayImage()
                updated.thumbnail = image.downsampledMax(maxWidth: 140).displayImage()
            }
            updated.analysisLuma = image
            updated.metrics = FrameAnalyzer.metrics(image)
        }
        if updated.thumbnail == nil, let image = updated.analysisLuma {
            updated.thumbnail = image.downsampledMax(maxWidth: 140).displayImage()
        }
        return updated
    }

    private func finishAnalysis(_ record: ImageRecord, action: QualityAction, inSequence: Bool) {
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return }
        var result = record
        result.preview = record.preview ?? records[index].preview
        result.thumbnail = record.thumbnail ?? records[index].thumbnail
        records[index] = result
        pruneLuma()

        if inSequence, let metrics = record.metrics, let verdict = record.verdict {
            if verdict.isAccepted { quality.qualified += 1 }
            qualityTimeline.append(QualityPoint(sequence: record.sequence,
                                                fwhm: metrics.medianFWHM,
                                                background: metrics.background,
                                                stars: metrics.starCount,
                                                verdict: verdict))
            if qualityTimeline.count > 400 { qualityTimeline.removeFirst(qualityTimeline.count - 400) }
            switch action {
            case .none:
                break
            case .notice(let text):
                quality.lastAction = text
                appendLog(text, level: .warning)
            case .pauseForReview(let text):
                quality.lastAction = text
                appendLog(text, level: .warning)
                if quality.autoPause { pauseSequence() }
            case .suggestRefocus(let text):
                quality.lastAction = text
                appendLog(text, level: .warning)
                handleRefocusSuggestion(text)
            }
            if let target = quality.qualifiedTarget, quality.qualified >= target {
                pauseSequence()
                showToast(L10n.text("合格 %@ 张，已暂停", target), kind: .success)
                quality.qualifiedTarget = nil
            }
        }
        if selectedID == record.id { refreshAnalysisView() }
    }

    /// Await each update so frame order also determines the reference and trail gaps.
    /// A reset during any suspension invalidates that accumulator's UI update.
    private func stackIfNeeded(_ record: ImageRecord) async {
        guard stack.enabled, let luma = record.analysisLuma,
              stackedIDs.insert(record.id).inserted else { return }
        let pipeline = sessionPipeline
        if stack.mode == .trails {
            if let trailStacker {
                let update = await Task.detached(priority: .utility) {
                    trailStacker.add(luma, exposureSeconds: record.settings.exposureSeconds,
                                     timestamp: record.timestamp)
                }.value
                guard sessionPipeline === pipeline, self.trailStacker === trailStacker else { return }
                stack.accepted = update.frames
                stack.rejected = update.rejected
                stack.totalExposure = update.totalExposure
                stack.maxGap = update.maxGap
                stack.gapCount = update.gapCount
                stack.lastReason = update.reason
                stackImage = update.preview ?? stackImage
            } else {
                trailStacker = StarTrailStacker(reference: luma,
                                                referenceExposure: record.settings.exposureSeconds,
                                                referenceTimestamp: record.timestamp,
                                                maxWidth: 1000)
                stack.accepted = 1
                stack.totalExposure = record.settings.exposureSeconds
                stack.lastReason = nil
                appendLog(L10n.text("星轨参考帧已建立"))
            }
        } else if let stacker {
            let update = await Task.detached(priority: .utility) { stacker.add(luma) }.value
            guard sessionPipeline === pipeline, self.stacker === stacker else { return }
            stack.accepted = update.acceptedCount
            if !update.accepted { stack.rejected += 1 }
            stack.coverage = update.coverage
            stack.lastReason = update.reason
            if let shift = update.shift { stack.shiftText = "\(shift.dx), \(shift.dy) px" }
            stackImage = update.preview ?? stackImage
        } else {
            let reference = await Task.detached(priority: .utility) {
                LiveStacker.validated(reference: luma, maxWidth: 1000)
            }.value
            guard sessionPipeline === pipeline, stackedIDs.contains(record.id) else { return }
            guard let reference else {
                stack.rejected += 1
                stack.lastReason = L10n.text("星点不足，未参与叠加")
                return
            }
            stacker = reference
            stack.accepted = 1
            stack.coverage = 1
            stack.lastReason = nil
            appendLog(L10n.text("叠加参考帧已建立"))
        }
    }
}
