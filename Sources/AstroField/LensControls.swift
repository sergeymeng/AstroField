import SwiftUI
import AstroFieldKit

/// The IRIS popover and AUTO panel edit the same plan, including when loading a preset.
struct LensControls: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.palette) private var palette
    var showElectronicFocalLength = true

    @ViewBuilder private var manualFields: some View {
        LensNumberField(label: L10n.text("光圈"), unit: "f/", value: $model.plan.aperture)
        LensNumberField(label: L10n.text("焦距"), unit: "mm", value: $model.plan.focalLengthMM)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Toggle(L10n.text("手动镜头"), isOn: Binding(
                get: { model.manualLens }, set: { model.setManualLens($0) }))
                .toggleStyle(.checkbox)
                .font(CinemaFont.label(12))
                .help(L10n.text("在镜头上调整光圈和焦点。软件只记录镜头参数。"))
            if model.manualLens {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { manualFields }
                    VStack(spacing: 6) { manualFields }
                }
                Text(model.needsManualMetadata
                     ? L10n.text("星空 Auto 需要光圈和焦距。留空仍可试拍或开始序列。")
                     : L10n.text("在镜头上调整光圈和焦点。软件只记录镜头参数。"))
                    .font(CinemaFont.label(11))
                    .foregroundStyle(model.needsManualMetadata ? palette.amber : palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if showElectronicFocalLength {
                LensNumberField(label: L10n.text("焦距"), unit: "mm",
                                value: $model.plan.focalLengthMM, prompt: L10n.text("留空读 EXIF"))
            }
        }
        .disabled(!model.canEditPlan)
    }
}

private struct LensNumberField: View {
    @Environment(\.palette) private var palette
    let label: String
    let unit: String
    @Binding var value: Double?
    var prompt = "—"
    @State private var draft = ""
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 4) {
            Text(label).fixedSize()
            if unit == "f/" { Text(unit) }
            TextField(label, text: $draft, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .frame(minWidth: 46, idealWidth: 56)
                .onSubmit { editing = false }
                .accessibilityLabel(Text("\(label) \(unit)"))
                .onChange(of: draft) { _, text in
                    guard editing else { return }
                    let number = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: ",", with: "."))
                    value = number.flatMap { $0.isFinite && $0 > 0 && $0 <= 100_000 ? $0 : nil }
                }
                .focused($editing)
                .onChange(of: value, initial: true) { _, _ in if !editing { refresh() } }
                .onChange(of: editing) { _, focused in if !focused { refresh() } }
            if unit != "f/" { Text(unit) }
        }
        .font(CinemaFont.label(11))
        .foregroundStyle(palette.text)
    }

    private func refresh() {
        draft = value?.formatted(.number.grouping(.never).precision(.fractionLength(0...3))) ?? ""
    }
}
