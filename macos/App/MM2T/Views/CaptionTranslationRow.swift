import AppKit
import MM2TApp
import MM2TCore
import MM2TLocal
import SwiftUI
import Translation

struct TranslationEnableRow: View {
    let app: AppController

    var body: some View {
        let enabled = Binding(get: { app.settings.settings.translationEnabled }, set: { enabled in
            Task { await app.setTranslationEnabled(enabled) }
        })
        Toggle("Enable translation", isOn: enabled)
            .toggleStyle(SwitchStyle())
            .accessibilityRepresentation { Toggle("Enable translation", isOn: enabled).toggleStyle(.switch) }
    }
}

struct CaptionSourcePicker: View {
    let engine: CaptionEngine
    @Binding var selection: CaptionLanguage?
    @State private var appleSources: [CaptionLanguage] = []

    private var options: [DropdownOption<CaptionLanguage?>] {
        let languages = switch engine {
        case .firefox: CaptionTarget.all
        case .hyMT2: CaptionTarget.hyTargets
        case .apple: appleSources
        }
        return [DropdownOption(id: nil, title: String(localized: "Automatic"))] + languages.map {
            DropdownOption(id: Optional($0), title: $0.name)
        }
    }

    var body: some View {
        Dropdown(label: "Source language", options: options, selection: $selection)
            .task(id: engine) {
                guard engine == .apple else { return }
                let languages = await AppleCaptionTranslator.supportedLanguages()
                if !Task.isCancelled { appleSources = languages }
            }
    }
}

struct CaptionTranslationRow: View {
    let app: AppController
    var setupMeeting: MeetingID?
    var inlineTarget = false
    private var showsTargets: Bool { setupMeeting != nil || app.settings.settings.translationEnabled }
    @State private var appleLanguages: [AppleCaptionLanguage]?
    @State private var refresh = 0
    @State private var appleRequest: UUID?

    private struct CatalogRequest: Equatable {
        let engine: CaptionEngine?
        let revision: Int
        let source: CaptionLanguage?
    }

    private var engine: CaptionEngine { app.settings.settings.captionEngine }
    private var choice: CaptionTranslation { app.settings.settings.captionTranslation }
    private var appleSource: CaptionLanguage? {
        guard engine == .apple, let setupMeeting, setupMeeting == app.capture.captions.translationSession else { return nil }
        return app.capture.captions.sourceOverride ?? app.capture.captions.missingAppleSource
    }

    var body: some View {
        Group {
            if inlineTarget {
                targetPicker
                if engine == .firefox, let setupMeeting, app.capture.captions.missingFirefoxModel {
                    Button("Download") { Task { await app.setCaptionTranslation(choice, forRecording: setupMeeting) } }
                }
                if let setupMeeting, let appleSource,
                   appleLanguages?.first(where: { $0.target == choice.target })?.missingSources.isEmpty == false {
                    Button("Download") { MainNavigation.shared.openTranslationSettings(for: setupMeeting) }
                        .help(appleSource.name)
                }
            } else { settingsRows }
        }
        .task(id: CatalogRequest(engine: showsTargets ? engine : nil, revision: refresh, source: appleSource)) {
            if showsTargets && engine == .apple { await loadAppleLanguages() } else { appleLanguages = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if engine == .apple { refresh += 1 }
        }
    }

    private var settingsRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Translation model")
                Spacer()
                Dropdown(label: "Translation model", options: engineOptions,
                         selection: Binding(get: { engine }, set: { new in
                             appleRequest = new == .apple ? UUID() : nil
                             Task { await app.setCaptionEngine(new) }
                         }),
                         placeholder: String(localized: "Unavailable"))
            }
            if !AppleCaptionTranslator.isAvailable {
                Text("Apple Translation requires macOS 26 or later.")
                    .font(Typo.caption).foregroundStyle(Palette.secondary)
            }
            if showsTargets {
                HStack {
                    Text("Translate captions")
                    Spacer()
                    targetPicker
                }
            }
            if engine == .apple {
                if showsTargets, let language = appleLanguages?.first(where: { $0.target == choice.target }),
                   !language.missingSources.isEmpty, #available(macOS 26, *) {
                    if let appleRequest {
                        AppleModelDownload(language: language) {
                            refresh += 1
                            guard engine == .apple, choice.target == language.target else { return }
                            Task { await app.appleCaptionModelReady(for: language.target, meeting: setupMeeting) }
                        }.id(appleRequest)
                    } else {
                        Button("Download") {
                            Task {
                                if let setupMeeting { await app.setCaptionTranslation(choice, forRecording: setupMeeting) }
                                appleRequest = UUID()
                            }
                        }
                    }
                } else if appleLanguages?.isEmpty == true, AppleCaptionTranslator.isAvailable {
                    Text("No system translation languages available.").font(Typo.caption).foregroundStyle(Palette.secondary)
                }
            } else {
                modelDownload
            }
        }
    }

    private var targetPicker: some View {
        Dropdown(label: "Translate captions", options: targetOptions,
                 selection: Binding(get: { choice }, set: { new in
                     Task {
                         await app.setCaptionTranslation(new, forRecording: setupMeeting)
                         if engine == .apple, choice == new {
                             appleRequest = new == .off ? nil : UUID()
                             if inlineTarget, let setupMeeting, let target = new.target,
                                appleLanguages?.first(where: { $0.target == target })?.missingSources.isEmpty == false {
                                 MainNavigation.shared.openTranslationSettings(for: setupMeeting)
                             }
                         }
                     }
                 }),
                 placeholder: engine == .apple && appleLanguages == nil ? String(localized: "Checking…") : String(localized: "Unavailable"),
                 showsSelectedLeading: false)
            .disabled(engine == .apple && (appleLanguages == nil || !AppleCaptionTranslator.isAvailable))
    }

    private var engineOptions: [DropdownOption<CaptionEngine>] {
        CaptionEngine.allCases.compactMap { engine in
            let detail = app.setup.missingTranslationBytes(for: engine).map { "\(Int((Double($0) / 1_000_000).rounded())) MB" }
            return switch engine {
            case .apple: AppleCaptionTranslator.isAvailable ? DropdownOption(id: engine, title: "Apple Translation") : nil
            case .firefox: DropdownOption(id: engine, title: "Mozilla Firefox Translations", detail: detail)
            case .hyMT2: DropdownOption(id: engine, title: "Tencent Hy-MT2", detail: detail)
            }
        }
    }

    private var targetOptions: [DropdownOption<CaptionTranslation>] {
        let off = DropdownOption(id: CaptionTranslation.off, title: String(localized: "Off"))
        if engine == .apple {
            return [off] + (appleLanguages ?? []).map { language in
                DropdownOption(id: CaptionTranslation(language.target), leading: language.target.flag.isEmpty ? nil : language.target.flag,
                               title: language.target.name,
                               trailing: language.missingSources.isEmpty ? String(localized: "Installed") : String(localized: "Needs download"))
            }
        }
        return [off] + (engine == .firefox ? CaptionTarget.all : CaptionTarget.hyTargets).map {
            DropdownOption(id: CaptionTranslation($0), leading: $0.flag.isEmpty ? nil : $0.flag, title: $0.name)
        }
    }

    private func loadAppleLanguages() async {
        let languages = await AppleCaptionTranslator.languages(sources: appleSource.map { [$0] })
        guard !Task.isCancelled, engine == .apple else { return }
        appleLanguages = languages
        if appleSource == nil, !languages.isEmpty, let target = choice.target, !languages.contains(where: { $0.target == target }) {
            await app.setCaptionTranslation(.off)
        }
    }

    @ViewBuilder private var modelDownload: some View {
        let state = setupMeeting.flatMap { _ in choice.target }.map { app.setup.translationModelState(engine: engine, target: $0) }
        switch state ?? app.setup.translationModels {
        case .downloading(let fraction, let rate):
            DownloadRateLabel(rate: rate)
            Text("Downloading translation model… \(Int(fraction * 100))%")
                .font(Typo.caption).foregroundStyle(Palette.muted).monospacedDigit()
        case .failed:
            HStack {
                Text("Couldn't download the translation model.").font(Typo.caption).foregroundStyle(Palette.muted)
                Button("Retry") { Task { await app.setCaptionTranslation(choice, forRecording: setupMeeting) } }
            }
        case .notDownloaded:
            if showsTargets, engine == .firefox, choice != .off {
                Button("Download") { Task { await app.setCaptionTranslation(choice, forRecording: setupMeeting) } }
            }
        case .downloaded: EmptyView()
        }
    }
}

@available(macOS 26, *)
struct AppleModelDownload: View {
    let language: AppleCaptionLanguage
    let refresh: () -> Void
    @State private var pending: [String] = []
    @State private var failed = false

    var body: some View {
        HStack {
            if failed {
                Text("Couldn't download the translation model.").font(Typo.caption).foregroundStyle(Palette.muted)
                Button("Retry") { failed = false; pending = language.missingSources }
            }
            Spacer()
            if let source = pending.first {
                ProgressView().controlSize(.small)
                    .translationTask(source: .init(identifier: source), target: .init(identifier: language.identifier)) { @Sendable session in
                        do {
                            try await session.prepareTranslation()
                            await MainActor.run {
                                guard !Task.isCancelled, pending.first == source else { return }
                                pending.removeFirst()
                                if pending.isEmpty { refresh() }
                            }
                        } catch {
                            await MainActor.run {
                                guard !Task.isCancelled, pending.first == source else { return }
                                pending = []
                                failed = true
                            }
                        }
                    }
                    .id(source)
            }
        }
        .onAppear { pending = language.missingSources }
    }
}
