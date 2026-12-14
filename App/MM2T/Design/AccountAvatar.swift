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
        error = nil
    }

    func restore(owner: String) {
        clear()
        self.owner = owner
    }

    func choose(for account: CollabAccount, selected: @escaping () -> Void) {
        guard let id = account.user?.id, !loading else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.jpeg, .png, .heic, .heif, .tiff, .webP]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loading = true
        error = nil
        Task {
            defer { loading = false }
            do {
                let data = try await Task.detached { try AvatarPhoto.jpeg(from: url) }.value
                guard account.user?.id == id else { return }
                owner = id
                jpeg = data
                preview = NSImage(data: data)
                selected()
            } catch {
                clear()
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

    var body: some View {
        HStack(spacing: 12) {
            Button("Custom Avatar…") { draft.choose(for: account, selected: selected) }
            if let user = account.user, account.hasCustomAvatar, !draft.restoring {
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
