import AppKit
import MM2TApp
import MM2TLocal
import SwiftUI

struct StorageSettings: View {
    let app: AppController
    @State private var usage: StorageUsage?
    @State private var revision = 0
    @State private var scanFailed = false
    @State private var removing: ModelEntry?
    @State private var removalFailed = false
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
                ForEach(ModelCategory.allCases, id: \.self) { category in
                    // Loose files such as .DS_Store would otherwise show as a 0.01 MB "Other" row.
                    let size = usage.size(of: category)
                    if size > 0, category != .other || size >= 1_000_000 {
                        bytes(Text(name(category)), size).padding(.leading, 12)
                    }
                }
                if !usage.legacyModels.isEmpty {
                    Text("Unused models").font(Typo.bodyStrong)
                    ForEach(usage.legacyModels, id: \.path) { entry in
                        HStack {
                            Text(verbatim: entry.path).font(Typo.caption).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            sizeText(entry.size)
                            PillButton("Remove", kind: .danger) { removing = entry }
                        }
                    }
                }
                bytes(Text("Total app data"), usage.total)
            } else if scanFailed { Text("Could not read storage usage.") }
            else { ProgressView().controlSize(.small) }
            PillButton("Refresh") { revision += 1 }
        }
        .onChange(of: app.setup.offlineModels[.cohere]) { _, state in
            if state == .downloaded { revision += 1 }
        }
        .onChange(of: app.setup.offlineModels[.qwenASR]) { _, state in
            if state == .downloaded { revision += 1 }
        }
        .confirmationDialog("Remove this unused model?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                guard let entry = removing else { return }
                removing = nil
                do {
                    try StorageUsage.removeLegacyModel(entry.path, app.paths)
                } catch { removalFailed = true }
                revision += 1
            }
        } message: { Text(verbatim: removing?.path ?? "") }
        .alert("Couldn't remove the model", isPresented: $removalFailed) { Button("OK", role: .cancel) {} }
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

    private func name(_ category: ModelCategory) -> LocalizedStringKey {
        switch category {
        case .transcription: "Transcription"
        case .translation: "Translation"
        case .llm: "On-device LLM"
        case .speaker: "Speakers"
        case .other: "Other"
        }
    }

    private func bytes(_ label: Text, _ size: Int64) -> some View {
        HStack {
            label
            Spacer()
            sizeText(size)
        }
    }

    private func sizeText(_ size: Int64) -> some View {
        let gigabytes = size >= 1_000_000_000
        let amount = Double(size) / (gigabytes ? 1_000_000_000 : 1_000_000)
        let value = amount.formatted(.number.precision(.fractionLength(0...2)))
        return Text(verbatim: value + (gigabytes ? " GB" : " MB"))
            .monospacedDigit().foregroundStyle(Palette.secondary)
    }

}
