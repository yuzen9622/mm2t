import AppKit
import MM2TApp
import SwiftUI
import UniformTypeIdentifiers

struct AccountAvatar: View {
    var photo: NSImage? = nil
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(Palette.tonal)
            .frame(width: size, height: size)
            .overlay {
                if let photo {
                    Image(nsImage: photo).resizable().scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(Circle())
                } else {
                    Icon("user", size: size * 0.55).foregroundStyle(Palette.secondary)
                }
            }
            .accessibilityHidden(true)
    }
}

/// A file selection is only a preview until the enclosing editor confirms it.
@MainActor @Observable
final class AccountAvatarDraft {
    private var owner: String?
    private var jpeg: Data?
    private var preview: NSImage?
    private(set) var crop: AvatarPhoto?
    private(set) var loading = false
    private(set) var error: String?
    var pending: Bool { owner != nil }
    var restoring: Bool { pending && jpeg == nil }

    func photo(_ account: CollabAccount) -> NSImage? {
        pending ? preview : account.avatar
    }

    func clear() {
        owner = nil
        jpeg = nil
        preview = nil
        crop = nil
        error = nil
    }

    func restore(owner: String) {
        clear()
        self.owner = owner
    }

    func edit(_ photo: AvatarPhoto, owner id: String, in editor: AvatarCropPresenter, selected: @escaping () -> Void) {
        editor.request = .init(owner: id, photo: photo) { [weak self] crop, data in
            guard let self else { return }
            self.owner = id
            self.crop = crop
            jpeg = data
            preview = NSImage(data: data)
            error = nil
            selected()
        }
    }

    func choose(for account: CollabAccount, in editor: AvatarCropPresenter, selected: @escaping () -> Void) {
        guard let id = account.user?.id, !loading else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.jpeg, .png, .heic, .heif, .tiff, .webP]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loading = true
        error = nil
        Task {
            defer { loading = false }
            do {
                let photo = try await Task.detached { try AvatarPhoto(url: url) }.value
                guard account.user?.id == id, !Task.isCancelled else { return }
                edit(photo, owner: id, in: editor, selected: selected)
            } catch {
                self.error = String(localized: "Can’t read this image. Choose another photo.")
            }
        }
    }

    func save(to account: CollabAccount?) async -> Bool {
        guard !loading else { return false }
        guard let owner else { return true }
        guard let account, account.user?.id == owner else {
            error = String(localized: "Sign in again to update your avatar.")
            return false
        }
        loading = true
        defer { loading = false }
        do {
            try await account.updateAvatar(jpeg: jpeg, owner: owner)
            clear()
            return true
        } catch {
            self.error = String(localized: "Couldn’t update your avatar. Try again.")
            return false
        }
    }
}

struct AccountAvatarActions: View {
    let account: CollabAccount
    let draft: AccountAvatarDraft
    var selected: () -> Void = {}
    @Environment(AvatarCropPresenter.self) private var editor

    var body: some View {
        HStack(spacing: 12) {
            Button("Custom Avatar…") { draft.choose(for: account, in: editor, selected: selected) }
            if let user = account.user, let crop = draft.crop {
                Button("Edit Crop") { draft.edit(crop, owner: user.id, in: editor, selected: selected) }
            } else if let user = account.user, account.hasCustomAvatar, !draft.restoring {
                Button("Restore Login Photo") {
                    draft.restore(owner: user.id)
                    selected()
                }
            }
            if draft.loading { ProgressView().controlSize(.small) }
        }
        .font(Typo.captionStrong)
        .buttonStyle(.plain)
        .foregroundStyle(Palette.orange)
        .disabled(account.busy || draft.loading)
    }
}
