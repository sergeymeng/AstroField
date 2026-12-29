import AstroFieldKit
import CoreGraphics
import Foundation

/// A single selection publishes its picture and measurements together.
private struct Inspection: Sendable {
    var preview: CGImage?
    var fullPreview: CGImage?
    var measurement: FocusMeasurement?
    var stars: [DetectedStar] = []
    var histogram: [Double] = []
    var corners: [String: Double] = [:]
    var note = ""
}

extension AppModel {
    func selectRecord(_ record: ImageRecord) {
        if selectedID != record.id { meteorCandidates = [] }
        selectedID = record.id
        userPinnedSelection = true
        if monitorMode == .stack { monitorMode = .last }
        refreshAnalysisView()
    }

    func setAnalysisCrop(_ mode: AnalysisCropMode) {
        analysisCrop = mode
        refreshAnalysisView()
    }

    func clearInspection() {
        inspectionTask?.cancel()
        inspectionRequest &+= 1
        analysisPreview = nil
        analysisMetrics = nil
        analysisMeasurement = nil
        analysisStars = []
        histogram = []
        cornerFWHM = [:]
        analysisNote = ""
    }

    func refreshAnalysisView() {
        let previous = inspectionTask
        clearInspection()
        let request = inspectionRequest
        guard let record = selectedRecord else { return }
        analysisMetrics = record.metrics
        analysisNote = L10n.text("正在载入 %@…", record.displayName)
        let mode = analysisCrop
        let url = record.fileURL ?? simulatorFiles[record.id]
        let library = record.darkApplied != nil ? darkLibrary : nil

        // Never decode several full-size NEFs concurrently during rapid scrubbing.
        inspectionTask = Task.detached(priority: .userInitiated) { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let result = Self.inspect(record, url: url, mode: mode, library: library)
            guard !Task.isCancelled else { return }
            await self?.publish(result, id: record.id, mode: mode, request: request)
        }
    }

    private func publish(_ result: Inspection?, id: UUID, mode: AnalysisCropMode, request: UInt64) {
        guard inspectionRequest == request, selectedRecord?.id == id, analysisCrop == mode else { return }
        guard let result else {
            analysisNote = L10n.text("无法解码该文件的分析数据")
            return
        }
        if let image = result.fullPreview, let index = records.firstIndex(where: { $0.id == id }),
           records[index].preview == nil {
            records[index].preview = image
        }
        analysisPreview = result.preview
        analysisMeasurement = result.measurement
        analysisStars = result.stars
        histogram = result.histogram
        cornerFWHM = result.corners
        analysisNote = result.note
    }

    nonisolated private static func inspect(_ record: ImageRecord, url: URL?, mode: AnalysisCropMode,
                                            library: DarkLibrary?) -> Inspection? {
        let image: LumaImage
        let nativeCrop = mode == .center || mode == .hundred
        if let cached = record.analysisLuma,
           mode == .full || (cached.width == record.width && cached.height == record.height) {
            guard let region = region(from: cached, mode: mode) else { return nil }
            image = region
        } else if let url {
            // Never use the measurement thumbnail to simulate a 1:1 crop.
            // Apply any dark across the whole field before cropping, so that
            // the center isn't corrected with a rescaled copy of all corners.
            if nativeCrop, library == nil, let size = ImageLoader.dimensions(url: url) {
                let rect = nativeCropRect(for: mode, width: size.width, height: size.height)
                guard let cropped = ImageLoader.fullResolutionLuma(url: url, crop: rect) else { return nil }
                image = cropped
            } else {
                let raw = mode == .full ? ImageLoader.luma(url: url, maxWidth: 2200)
                    : ImageLoader.fullResolutionLuma(url: url)
                guard var source = raw, !Task.isCancelled else { return nil }
                if let library,
                   let meta = library.match(iso: record.settings.iso,
                                            exposureSeconds: record.settings.exposureSeconds,
                                            source: record.source, width: source.width, height: source.height),
                   let master = library.load(meta: meta) {
                    source = DarkSubtraction.subtract(master, from: source)
                }
                guard let cropped = region(from: source, mode: mode) else { return nil }
                image = cropped
            }
        } else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        var result = Inspection()
        if record.preview == nil, let url {
            result.fullPreview = ImageLoader.preview(url: url, maxWidth: 1600)
        }
        switch mode {
        case .full:
            let small = image.downsampled(maxWidth: 1400)
            result.preview = small.displayImage()
            result.stars = normalizedStars(in: image.downsampled(maxWidth: 900), limit: 80)
            result.note = L10n.text("全图 %@×%@", image.width, image.height)
            result.histogram = histogram(of: small, bins: 64)
        case .center, .hundred:
            result.preview = image.displayImage()
            result.measurement = StarDetector.measure(in: image)
            result.stars = normalizedStars(in: image, limit: mode == .center ? 100 : 120)
            result.note = mode == .center
                ? L10n.text("中心裁切 %@×%@", image.width, image.height)
                : L10n.text("1:1 裁切 %@×%@ 像素", image.width, image.height)
            result.histogram = histogram(of: image, bins: 64)
        case .corners:
            let regions = cornerCrops(width: image.width, height: image.height)
            var previews: [CGImage] = []
            var starCount = 0
            for (label, rect) in zip(["左上", "右上", "左下", "右下"], regions) {
                guard !Task.isCancelled,
                      let part = image.cropped(x: Int(rect.minX), y: Int(rect.minY),
                                               width: Int(rect.width), height: Int(rect.height)),
                      let preview = part.displayImage() else { return nil }
                previews.append(preview)
                let measurement = StarDetector.measure(in: part)
                starCount += measurement.starCount
                if measurement.isUsable { result.corners[label] = measurement.medianFWHM }
            }
            let widths = result.corners.values.sorted()
            let middle = widths.count / 2
            let median = widths.isEmpty ? 0 : (widths[middle] + widths[(widths.count - 1) / 2]) / 2
            result.preview = mosaic(previews)
            result.measurement = FocusMeasurement(medianFWHM: median, starCount: starCount,
                                                  medianEccentricity: 0)
            result.note = L10n.text("四角裁切，各 %@px", regions.first.map { Int($0.width) } ?? 0)
            result.histogram = histogram(of: image.downsampled(maxWidth: 800), bins: 64)
        }
        return result
    }

    nonisolated private static func region(from image: LumaImage, mode: AnalysisCropMode) -> LumaImage? {
        guard mode == .center || mode == .hundred else { return image }
        let rect = nativeCropRect(for: mode, width: image.width, height: image.height)
        return image.cropped(x: Int(rect.minX), y: Int(rect.minY),
                             width: Int(rect.width), height: Int(rect.height))
    }

    nonisolated private static func normalizedStars(in image: LumaImage, limit: Int) -> [DetectedStar] {
        StarDetector.detect(in: image, maxStars: limit).map { star in
            var normalized = star
            normalized.x /= Double(image.width)
            normalized.y /= Double(image.height)
            return normalized
        }
    }
}
