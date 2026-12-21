import SwiftUI
import UniformTypeIdentifiers

struct StepHeader: View {
    let number: Int
    let title: String

    var body: some View {
        HStack(spacing: 14) {
            Text("\(number)")
                .font(.system(size: 23, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 42, height: 42)
                .background(Color.accentColor, in: Circle())
            Text(title).font(.largeTitle.bold())
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

struct CompressionSettingsView: View {
    let videoCount: Int
    @Binding var settings: CompressionSettings
    let onConfirm: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            StepHeader(number: 2, title: "Compression options")
            Form {
                Section {
                    Picker("Resolution", selection: $settings.resolution) {
                        ForEach(OutputResolution.allCases) { resolution in
                            Text(resolution.title).tag(resolution)
                        }
                    }
                    Picker("Frame rate", selection: $settings.frameRate) {
                        Text("Keep original").tag(nil as Int?)
                        ForEach([24, 25, 30, 50, 60], id: \.self) { fps in
                            Text("\(fps) fps").tag(Optional(fps))
                        }
                    }
                    Toggle("Use hardware encoding", isOn: $settings.hardwareEncoding)
                        .help("Use your Mac’s video encoder when available.")
                } footer: {
                    Text("Lower resolutions usually make smaller files. Videos keep their shape and won’t be enlarged.")
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text("\(videoCount) selected").foregroundStyle(.secondary)
                Spacer()
                Button("Continue", action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
    }
}

private func bytes(_ value: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
}

struct CompressionReviewView: View {
    let plan: CompressionPlan
    let finish: (ExportSummary) -> Void

    @State private var importIntoPhotos = false
    @State private var showDeletion = false
    @State private var confirmedDeletion = false
    @State private var showFolderPicker = false
    @State private var progress: CompressionProgress?
    @State private var result: CompressionResult?
    @State private var exportError: String?

    var body: some View {
        VStack(spacing: 0) {
            StepHeader(number: 3, title: result != nil ? "Check copies" : progress == nil ? "Start compression" : "Compressing videos")
            if let progress {
                Spacer()
                exportProgress(progress)
                    .padding(.horizontal, 40)
                Spacer()
            } else if result != nil {
                Spacer()
                ProgressView(confirmedDeletion ? "Checking videos before deletion…" : "Checking copies…")
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        let rate = plan.settings.frameRate.map { "\($0) fps" } ?? "Original frame rate"
                        Text("\(plan.videos.count) selected  ·  \(plan.settings.resolution.title)  ·  \(rate)")
                            .font(.headline)
                        HStack(spacing: 10) {
                            if let current = total(estimated: false) {
                                Text(current)
                                Image(systemName: "arrow.right")
                            }
                            if let estimate = total(estimated: true) {
                                Text("About \(estimate) after compression")
                            } else {
                                Text("Estimated size unavailable")
                            }
                        }
                        .foregroundStyle(.secondary)
                        Text("Choose where to save your videos. We’ll download them from Photos and make smaller copies.")
                        HStack(alignment: .top, spacing: 16) {
                            choice("Save to folder only", icon: "folder.fill", photos: false,
                                   detail: "Leave your Photos library unchanged.")
                            choice("Also add to Photos", icon: "photo.on.rectangle.angled", photos: true,
                                   detail: "Save to a folder and Photos. We’ll ask before deleting any originals.")
                        }
                        Text("Keep a backup. Compression can reduce quality and some details may be lost.")
                            .foregroundStyle(.secondary)
                        DisclosureGroup("Size estimates by video") {
                            Table(plan.videos) {
                                TableColumn("Video", value: \.filename)
                                TableColumn("Original") { video in
                                    Text(video.fileSizeBytes.map { bytes(Int64($0)) } ?? "Unknown")
                                }
                                TableColumn("Estimated copy") { video in
                                    Text(plan.settings.estimatedByteCount(for: video).map(bytes) ?? "Unknown")
                                }
                            }
                            .frame(height: 160)
                        }
                        if let exportError {
                            Text(exportError).foregroundStyle(.red).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: 740, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { selection in
            switch selection {
            case .success(let folder): export(to: folder)
            case .failure(let error): exportError = error.localizedDescription
            }
        }
        .sheet(isPresented: $showDeletion, onDismiss: resolveDeletion) {
            if let result {
                DeletionWarning(pairs: result.verified) {
                    confirmedDeletion = true
                    showDeletion = false
                }
            }
        }
    }

    private func choice(_ title: String, icon: String, photos: Bool, detail: String) -> some View {
        Button {
            guard CompressionPlan.ffmpegExecutable != nil else {
                exportError = CompressionPlan.ffmpegMissingMessage
                return
            }
            importIntoPhotos = photos
            exportError = nil
            showFolderPicker = true
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: icon).font(.title)
                    Spacer()
                    Image(systemName: "arrow.right").font(.headline)
                }
                .foregroundStyle(Color.accentColor)
                Text(title).font(.title3.bold())
                Text(detail).foregroundStyle(.secondary).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(DestinationButtonStyle())
    }

    private func total(estimated: Bool) -> String? {
        var sum: Int64 = 0
        for video in plan.videos {
            let size = estimated ? plan.settings.estimatedByteCount(for: video) : video.fileSizeBytes.map(Int64.init)
            guard let size else { return nil }
            let (next, overflow) = sum.addingReportingOverflow(size)
            guard !overflow else { return nil }
            sum = next
        }
        return bytes(sum)
    }

    private func exportProgress(_ update: CompressionProgress) -> some View {
        let action: String = switch update.stage {
        case .preparing: "Preparing"
        case .downloading: "Downloading"
        case .encoding: plan.settings.hardwareEncoding ? "Compressing" : "Compressing with CPU"
        case .cpuRetry: "Retrying with CPU"
        case .saving: "Saving"
        case .importing: "Adding to Photos"
        case .verifying: "Checking copy"
        case .finished: "Processed"
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(action) · \(update.fileIndex + 1) of \(plan.videos.count)").font(.headline)
                Spacer()
                if let fraction = update.fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                }
            }
            ProgressView(value: update.fraction).progressViewStyle(.linear)
            Text(plan.videos[update.fileIndex].filename).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private func export(to folder: URL) {
        progress = .init(fileIndex: 0, stage: .preparing)
        Task {
            do {
                let completed = try await plan.exportCopies(to: folder, importIntoPhotos: importIntoPhotos) { update in
                    await MainActor.run {
                        guard let progress, update.follows(progress) else { return }
                        self.progress = update
                    }
                }
                result = completed
                progress = nil
                if importIntoPhotos && !completed.verified.isEmpty {
                    showDeletion = true
                } else {
                    resolveDeletion()
                }
            } catch {
                progress = nil
                exportError = error.localizedDescription
            }
        }
    }

    private func resolveDeletion() {
        guard let result else { return }
        var summary = ExportSummary(result: result, selected: plan.videos.count, photos: importIntoPhotos)
        guard confirmedDeletion else { return finish(summary) }
        Task {
            do {
                try await VerifiedReplacement.deleteOriginals(result.verified)
                summary.deleted = true
            } catch {
                summary.deletionError = error.localizedDescription
            }
            finish(summary)
        }
    }
}

private struct DestinationButtonStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        configuration.label
            .background(Color.accentColor.opacity(configuration.isPressed ? 0.21 : hovered ? 0.14 : 0.06), in: shape)
            .overlay(shape.strokeBorder(Color.accentColor.opacity(hovered ? 0.85 : 0.35), lineWidth: 1.5))
            .onHover { hovered = $0 }
    }
}

private struct DeletionWarning: View {
    let pairs: [VerifiedReplacement]
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var checkedCloud = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Delete originals from Photos?", systemImage: "exclamationmark.triangle.fill")
                .font(.title.bold()).foregroundStyle(.red)
            Text("This removes \(pairs.count) originals from iCloud and all synced devices.").font(.headline)
            Text("We checked the copies on this Mac. Check each one on iCloud.com or another device before deleting. If you’re unsure, keep the originals.")
            List(pairs, id: \.importedName) { pair in
                VStack(alignment: .leading) {
                    Text("Delete \(pair.originalName)").fontWeight(.medium)
                    Text("Keep \(pair.importedName)").foregroundStyle(.secondary)
                }.textSelection(.enabled)
            }
            .frame(height: 130)
            Toggle("I checked every copy in iCloud and understand the originals will be deleted.", isOn: $checkedCloud)
                .toggleStyle(.checkbox)
            HStack {
                Button("Keep originals") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Delete originals", role: .destructive, action: confirm)
                    .disabled(!checkedCloud)
            }
        }
        .padding(24)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct ExportSummary {
    let result: CompressionResult
    let selected: Int
    let photos: Bool
    var deleted = false
    var deletionError: String?

    var issues: [String] { result.failures + [deletionError].compactMap { $0 } }
}

struct SuccessView: View {
    let summary: ExportSummary
    let startAgain: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        let result = summary.result
        let sizes = result.exported
        let success = summary.issues.isEmpty && sizes.count > 0
        VStack(spacing: 0) {
            Spacer(minLength: 12)
            Image(systemName: success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 54))
                .foregroundStyle(success ? Color.green : Color.orange)
                .scaleEffect(appeared || reduceMotion ? 1 : 0.6)
                .onAppear {
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.42).delay(0.2)) {
                        appeared = true
                    }
                }
            Text(success ? "Compression complete" : sizes.count == 0 ? "No videos saved" : "Finished with issues")
                .font(.largeTitle.bold()).padding(.top, 8)
            Text("\(sizes.count) of \(summary.selected) saved to \(result.folder.lastPathComponent)")
                .foregroundStyle(.secondary).padding(.top, 6).textSelection(.enabled)
            if sizes.count > 0 {
                HStack(spacing: 28) {
                    metric("Originals", bytes(sizes.original))
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    metric("Copies", bytes(sizes.compressed))
                    Divider().frame(height: 40)
                    metric(sizes.difference < 0 ? "Larger by" : "Size reduction", bytes(abs(sizes.difference)))
                }
                .padding(18)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
                .padding(.vertical, 16)
            }
            if summary.deleted {
                Text("\(result.verified.count) originals deleted. Replacements are \(bytes(result.verifiedSizes.difference)) smaller.")
            } else if summary.deletionError != nil {
                Text("Deletion couldn’t be confirmed. Check Photos.")
            } else if summary.photos {
                Text("\(result.verified.count) copies verified in Photos. All originals kept.")
            } else {
                Text("Photos is unchanged. All originals kept.")
            }
            if !summary.issues.isEmpty {
                ScrollView {
                    Text(summary.issues.joined(separator: "\n"))
                        .foregroundStyle(.secondary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 80).padding(.top, 10)
            }
            Spacer(minLength: 12)
            Button("Start again", action: startAgain)
                .buttonStyle(.borderedProminent).controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .padding(.bottom, 18)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func metric(_ label: String, _ amount: String) -> some View {
        VStack(spacing: 4) {
            Text(label).foregroundStyle(.secondary)
            Text(amount).font(.title2.bold()).monospacedDigit()
        }
    }
}
