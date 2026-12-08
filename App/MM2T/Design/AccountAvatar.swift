import AppKit
import SwiftUI

/// Loads each avatar once for the whole app. The download belongs to the loader, not to the view
/// that asked: a view that leaves or is rebuilt while the sidebar lays out at launch cancels its own
/// task, and `AsyncImage` then stayed empty until something recreated it. A failed download is
/// dropped, so the next appearance tries again.
@MainActor
enum AvatarImages {
    private static var loaded: [URL: NSImage] = [:]
    private static var loading: [URL: Task<NSImage?, Never>] = [:]

    static func cached(_ url: URL) -> NSImage? { loaded[url] }

    static func image(for url: URL) async -> NSImage? {
        if let image = loaded[url] { return image }
        let task = loading[url] ?? Task {
            var image: NSImage?
            for attempt in 0..<3 where image == nil {
                if attempt > 0 { try? await Task.sleep(for: .seconds(Double(attempt) * 2)) }
                if let (data, response) = try? await URLSession.shared.data(from: url),
                   (response as? HTTPURLResponse)?.statusCode == 200 { image = NSImage(data: data) }
            }
            if let image { loaded[url] = image }
            loading[url] = nil
            return image
        }
        loading[url] = task
        return await task.value
    }
}

private struct AvatarPhoto: View {
    let url: URL
    @State private var image: NSImage?

    init(url: URL) {
        self.url = url
        _image = State(initialValue: AvatarImages.cached(url))
    }

    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFill() }
        }
        .task(id: url) {
            image = AvatarImages.cached(url)
            if image == nil { image = await AvatarImages.image(for: url) }
        }
    }
}

struct AccountAvatar: View {
    let name: String?
    var avatarUrl: String? = nil
    let size: CGFloat

    private var initials: String {
        (name ?? "").split(whereSeparator: \.isWhitespace).prefix(2)
            .compactMap(\.first).map(String.init).joined().uppercased()
    }

    var body: some View {
        let initials = initials
        Circle()
            .fill(initials.isEmpty ? Palette.tonal : Palette.orangeSoft)
            .frame(width: size, height: size)
            .overlay {
                if initials.isEmpty {
                    Icon("user", size: size * 0.55).foregroundStyle(Palette.secondary)
                } else {
                    Text(verbatim: initials)
                        .font(Typo.captionStrong(size: size * 0.4))
                        .foregroundStyle(Palette.orange)
                }
            }
            .overlay {
                if let avatarUrl, let url = URL(string: avatarUrl), url.scheme == "https" {
                    AvatarPhoto(url: url)
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                }
            }
            .accessibilityHidden(true)
    }
}
