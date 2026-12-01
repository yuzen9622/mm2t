import AppKit
import MM2TApp
import MM2TLocal
import SwiftUI

struct StorageSettings: View {
    let app: AppController
    @State private var usage: StorageUsage?
    @State private var revision = 0
    @State private var scanFailed = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("App data folder").font(Typo.bodyStrong)
                Spacer()
                PillButton("Show in Finder") { NSWorkspace.shared.open(app.paths.root) }
            }
            Text(verbatim: app.paths.root.path).font(Typo.caption).textSelection(.enabled)
            if let usage {
                bytes(Text("Recordings"), usage.recordings)
                bytes(Text("Models"), usage.models)
                bytes(Text("Total app data"), usage.total)
            } else if scanFailed { Text("Could not read storage usage.") }
            else { ProgressView().controlSize(.small) }
            PillButton("Refresh") { revision += 1 }
            Divider()
            Text(verbatim: ModelService.qwenASR.title).font(Typo.bodyStrong)
            switch app.setup.offlineModels[.qwenASR] ?? .notDownloaded {
            case .downloaded:
                if app.settings.settings.transcriptionService == .qwenASR { Text("Selected for transcription") }
                else { PillButton("Use for transcription") { app.setup.selectQwenASR() } }
            case .notDownloaded:
                Text(verbatim: "Hugging Face · " + LocalTranscriptChoice.qwen.availability(in: app)).font(Typo.caption)
                PillButton("Download") { app.setup.selectQwenASR() }
            case .downloading, .failed:
                OfflineModelView(model: .qwenASR, setup: app.setup)
            }
        }
        .onChange(of: app.setup.offlineModels[.qwenASR]) { _, state in
            if state == .downloaded { revision += 1 }
        }
        .task(id: revision) {
            let paths = app.paths
            do {
                let measured = try await Task.detached(priority: .utility) { try StorageUsage.measure(paths) }.value
                guard !Task.isCancelled else { return }
                usage = measured
                scanFailed = false
            } catch {
                guard !Task.isCancelled else { return }
                scanFailed = true
                usage = nil
            }
        }
    }

    private func bytes(_ label: Text, _ size: Int64) -> some View {
        let gigabytes = size >= 1_000_000_000
        let amount = Double(size) / (gigabytes ? 1_000_000_000 : 1_000_000)
        let value = amount.formatted(.number.precision(.fractionLength(0...2)))
        return HStack {
            label
            Spacer()
            Text(verbatim: value + (gigabytes ? " GB" : " MB"))
                .monospacedDigit().foregroundStyle(Palette.secondary)
        }
    }

}
