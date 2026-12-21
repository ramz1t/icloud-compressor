import SwiftUI
import UniformTypeIdentifiers

struct CompressionSettingsView: View {
    let videoCount: Int
    @Binding var settings: CompressionSettings
    let onBack: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Output resolution", selection: $settings.resolution) {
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
                        .help("Prefer Apple VideoToolbox for HEVC. Retry with CPU encoding if unavailable.")
                } header: {
                    Text("Compression settings")
                } footer: {
                    Text("\(videoCount) selected. Videos keep their aspect ratio and are never upscaled.")
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Button("Back", action: onBack)
                Spacer()
                Button("Confirm", action: onConfirm)
                    .buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
    }
}

struct CompressionReviewView: View {
    let plan: CompressionPlan
    let onLibraryChanged: () -> Void
    let onBack: () -> Void

    @State private var showWarning = false
    @State private var pendingImportChoice: Bool?
    @State private var importIntoPhotos = false
    @State private var showDeletion = false
    @State private var deleting = false
    @State private var deleted = false
    @State private var showFolderPicker = false
    @State private var progress: CompressionProgress?
    @State private var result: CompressionResult?
    @State private var exportError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Review compression")
                    .font(.title2)
                    .fontWeight(.semibold)
                Text(plan.settings.resolution.title + " · " + frameRateLabel + (plan.settings.hardwareEncoding ? " · Hardware preferred" : " · CPU"))
                    .foregroundStyle(.secondary)
            }
            .padding(16)

            Table(plan.videos) {
                TableColumn("Video", value: \.filename)
                TableColumn("Current Size") { video in
                    byteCount(video.fileSizeBytes.map(Int64.init))
                }
                .width(min: 95, ideal: 120)
                TableColumn("Estimated New Size") { video in
                    byteCount(plan.settings.estimatedByteCount(for: video))
                }
                .width(min: 140, ideal: 165)
            }

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 20) {
                    LabeledContent("Current total") { byteCount(currentTotal) }
                    LabeledContent("Estimated new total") { byteCount(estimatedTotal) }
                }
                .fontWeight(.semibold)

                Text("Estimates use the target bitrate and duration. Actual sizes depend on the video and its audio tracks.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                if let progress {
                    exportProgress(progress)
                }
                if let result {
                    Text("Exported \(result.count) of \(plan.videos.count) to \(result.folder.lastPathComponent).")
                    if importIntoPhotos {
                        Text(deleted ? "Deleted \(result.verified.count) originals from Photos." :
                            "Verified locally: \(result.verified.count). Originals kept.")
                    }
                    if !result.failures.isEmpty {
                        ScrollView {
                            Text(result.failures.joined(separator: "\n"))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 75)
                    }
                }
                if deleting {
                    ProgressView("Rechecking originals and copies before deletion. Videos may download from iCloud.")
                }
                if let exportError {
                    Text(exportError)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                HStack {
                    if result != nil && importIntoPhotos {
                        Button("Return to Library", action: onLibraryChanged)
                    } else {
                        Button("Back", action: onBack)
                    }
                    Spacer()
                    if let result, importIntoPhotos {
                        if !deleted && !result.verified.isEmpty {
                            Button("Review Original Deletion…") { showDeletion = true }
                        }
                    } else {
                        Button("Export Compressed Copies…") {
                            if CompressionPlan.ffmpegExecutable != nil {
                                showWarning = true
                            } else {
                                exportError = CompressionPlan.ffmpegMissingMessage
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .disabled(progress != nil || deleting)
            }
            .padding(12)
        }
        .sheet(isPresented: $showWarning, onDismiss: {
            guard let choice = pendingImportChoice else { return }
            pendingImportChoice = nil
            importIntoPhotos = choice
            result = nil
            showFolderPicker = true
        }) {
            ExportWarning(count: plan.videos.count) { replace in
                pendingImportChoice = replace
                showWarning = false
            }
        }
        .sheet(isPresented: $showDeletion) {
            if let result {
                DeletionWarning(pairs: result.verified) {
                    showDeletion = false
                    deleting = true
                    exportError = nil
                    Task {
                        defer { deleting = false }
                        do {
                            try await VerifiedReplacement.deleteOriginals(result.verified)
                            deleted = true
                        } catch {
                            exportError = error.localizedDescription
                        }
                    }
                }
            }
        }
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { selection in
            switch selection {
            case .success(let folder):
                export(to: folder)
            case .failure(let error):
                exportError = error.localizedDescription
            }
        }
    }

    private var frameRateLabel: String {
        plan.settings.frameRate.map { "\($0) fps" } ?? "Original frame rate"
    }

    private var currentTotal: Int64? {
        total(plan.videos.map { $0.fileSizeBytes.map(Int64.init) })
    }

    private var estimatedTotal: Int64? {
        total(plan.videos.map { plan.settings.estimatedByteCount(for: $0) })
    }

    private func total(_ sizes: [Int64?]) -> Int64? {
        sizes.reduce(Int64(0)) { total, size in
            guard let total, let size else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(size)
            return overflow ? nil : sum
        }
    }

    @ViewBuilder
    private func byteCount(_ bytes: Int64?) -> some View {
        if let bytes {
            Text(bytes, format: .byteCount(style: .file))
        } else {
            Text("Unknown")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func exportProgress(_ update: CompressionProgress) -> some View {
        let count = update.fileIndex + 1
        let total = plan.videos.count
        let filename = plan.videos[update.fileIndex].filename
        let action: String = switch update.stage {
        case .preparing: "Preparing"
        case .downloading: "Reading from Photos"
        case .encoding: plan.settings.hardwareEncoding ? "Compressing with VideoToolbox" : "Compressing with CPU"
        case .cpuRetry: "Retrying with CPU"
        case .saving: "Saving"
        case .importing: "Importing into Photos"
        case .verifying: "Verifying"
        case .finished: "Processed"
        }

        if update.stage == .finished {
            Text("Processed \(count) of \(total) videos")
                .foregroundStyle(.secondary)
        } else {
            HStack {
                Text("\(action) video \(count) of \(total) · \(filename)")
                    .lineLimit(1)
                Spacer()
                if let fraction = update.fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                }
            }
            if let fraction = update.fraction {
                ProgressView(value: fraction)
                    .accessibilityLabel(action)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .accessibilityLabel(action)
            }
        }
    }

    private func export(to folder: URL) {
        progress = .init(fileIndex: 0, stage: .preparing)
        result = nil
        exportError = nil
        Task {
            defer { progress = nil }
            do {
                result = try await plan.exportCopies(to: folder, importIntoPhotos: importIntoPhotos) { update in
                    await MainActor.run {
                        guard let progress, update.follows(progress) else { return }
                        self.progress = update
                    }
                }
                if importIntoPhotos, let result, !result.verified.isEmpty {
                    showDeletion = true
                }
            } catch {
                exportError = error.localizedDescription
            }
        }
    }
}

private struct ExportWarning: View {
    let count: Int
    let chooseFolder: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("Replace videos in Photos?", systemImage: "exclamationmark.triangle.fill")
                .font(.title.bold()).foregroundStyle(.orange)
            Text("You selected \(count). Deleting originals affects every device using iCloud Photos.")
                .font(.headline)
            Text("1. Download each original from Photos to temporary storage on this Mac.")
            Text("2. Compress it with FFmpeg and save a local copy and metadata in the folder you choose. Compression can reduce quality.")
            Text("3. Import smaller, eligible copies into Photos. iCloud Photos uploads them when sync is enabled. Some metadata and album memberships may not transfer.")
            Text("4. Check playback compatibility, duration, audio tracks and the imported bytes. You’ll verify iCloud sync separately.")
            Text("5. Review the verified copies and confirm again before deleting their originals. You can keep both versions.")
            Text("Keep an independent backup of the originals. The exported files are compressed.")
                .fontWeight(.semibold)
            Divider()
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Export to Folder Only") { chooseFolder(false) }
                Button("Export and Import into Photos…") { chooseFolder(true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 580)
        .fixedSize(horizontal: false, vertical: true)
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
            Text("Originals marked for deletion: \(pairs.count). Deletion syncs to iCloud and all connected devices. Recovery in Recently Deleted is normally limited to 30 days.")
                .fontWeight(.semibold)
            Text("The app verified local imports. Check each compressed video on iCloud.com or a second synced device. While sync is pending, choose Keep Originals and leave the review screen open.")
            List(pairs, id: \.importedName) { pair in
                VStack(alignment: .leading) {
                    Text("Delete \(pair.originalName)").fontWeight(.medium)
                    Text("Keep \(pair.importedName)").foregroundStyle(.secondary)
                }.textSelection(.enabled)
            }
            .frame(height: 145)
            Toggle("I verified every compressed copy in iCloud and understand the originals will be deleted.", isOn: $checkedCloud)
                .toggleStyle(.checkbox)
            HStack {
                Button("Keep Originals") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Delete Originals", role: .destructive, action: confirm)
                    .disabled(!checkedCloud)
            }
        }
        .padding(24)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct RetryDeletionView: View {
    let onLibraryChanged: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var reviewing = false
    @State private var busy = false
    @State private var pairs: [VerifiedReplacement] = []
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Retry original deletion").font(.title2.bold())
            Text("Choose the Compressed Videos folder from your previous export. This checks the entire folder, regardless of which rows are selected.")
            Text("Videos may download from iCloud for verification. Nothing is compressed or imported again. You’ll review the pairs before deleting anything.")
            if busy {
                ProgressView("Checking videos in Photos…")
            }
            if let message {
                Text(message).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Choose Export Folder…") { picking = true }
                if !pairs.isEmpty {
                    Button("Review \(pairs.count) Pairs…") { reviewing = true }
                }
            }
            .disabled(busy)
        }
        .padding(24)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { selection in
            busy = true
            message = nil
            pairs = []
            Task {
                defer { busy = false }
                do {
                    pairs = try await VerifiedReplacement.recover(from: selection.get())
                    reviewing = true
                } catch {
                    message = error.localizedDescription
                }
            }
        }
        .sheet(isPresented: $reviewing) {
            DeletionWarning(pairs: pairs) {
                reviewing = false
                busy = true
                message = nil
                Task {
                    defer { busy = false }
                    do {
                        try await VerifiedReplacement.deleteOriginals(pairs)
                        onLibraryChanged()
                        dismiss()
                    } catch {
                        message = error.localizedDescription
                    }
                }
            }
        }
    }
}
