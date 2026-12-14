import Foundation
import MM2TCore
import Observation

public struct PersonRow: Hashable, Sendable, Identifiable {
    public let id: PersonID
    public let name: String
    public let appearance: SpeakerAppearance
    public var portraitID: String? { appearance.portraitID }
    public let voiceprintCount: Int
    /// Where the stored vectors were heard; empty for vectors stored before this was recorded.
    public let channels: Set<VoiceChannel>
}

/// The local biometric database: view, rename, delete (stories 44, 45).
@MainActor @Observable
public final class VoiceprintsModel {
    public private(set) var rows: [PersonRow] = []
    public private(set) var errorMessage: String?

    @ObservationIgnored var onChanged: (() -> Void)?
    @ObservationIgnored private let store: VoiceprintStore

    public init(store: VoiceprintStore) {
        self.store = store
    }

    public func reload() async {
        rows = await store.allPersons()
            .map { PersonRow(id: $0.id, name: $0.name, appearance: SpeakerAppearance($0), voiceprintCount: $0.embeddings.count, channels: $0.channels) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func setPortrait(_ portraitID: String?, for id: PersonID) async {
        await perform { try await $0.setPortrait(portraitID, for: id) }
    }

    public func useAccountAvatar() async throws {
        guard let person = await store.user(), person.portraitID != nil else { return }
        try await store.setPortrait(nil, for: person.id)
        await reload()
        onChanged?()
    }

    public func editProfile(_ id: PersonID, name: String, portraitID: String?) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CocoaError(.validationMissingMandatoryProperty) }
        try await store.editProfile(id, name: name, portraitID: portraitID)
        errorMessage = nil
        await reload()
        onChanged?()
    }

    /// Removes the person and every vector from disk. Meetings keep the speaker, now unnamed.
    public func delete(_ id: PersonID) async {
        await perform { try await $0.delete(id) }
    }

    private func perform(_ change: (VoiceprintStore) async throws -> Void) async {
        do {
            try await change(store)
            errorMessage = nil
            onChanged?()
        } catch {
            errorMessage = String(describing: error)
        }
        await reload()
    }
}
