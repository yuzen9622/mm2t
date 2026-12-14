import MM2TApp
import SwiftUI

/// Present over the whole window, including when the picker lives in a scrolling settings card.
@MainActor @Observable
final class AvatarCropPresenter {
    struct Request: Identifiable {
        let id = UUID()
        let owner: String
        let photo: AvatarPhoto
        let apply: (AvatarPhoto, Data) -> Void
    }

    var request: Request?
}

struct AvatarCropLayer: ViewModifier {
    @Environment(CollabAccount.self) private var account: CollabAccount?
    @State private var editor = AvatarCropPresenter()

    func body(content: Content) -> some View {
        content
            .environment(editor)
            .disabled(editor.request != nil)
            .accessibilityHidden(editor.request != nil)
            .overlay {
                if let request = editor.request {
                    ZStack {
                        Palette.backdrop.ignoresSafeArea().onTapGesture { }
                        AvatarCropEditor(photo: request.photo, cancel: { editor.request = nil }) { photo, data in
                            guard editor.request?.id == request.id, account?.user?.id == request.owner else { return }
                            request.apply(photo, data)
                            editor.request = nil
                        }
                        .id(request.id)
                        .shadow(color: Palette.shadow, radius: 24, y: 8)
                    }
                    .transition(.opacity)
                }
            }
            .motion(Motion.reveal, value: editor.request?.id)
            .onChange(of: account?.user?.id) { editor.request = nil }
    }
}

private struct AvatarCropEditor: View {
    @State var photo: AvatarPhoto
    let cancel: () -> Void
    let apply: (AvatarPhoto, Data) -> Void
    @State private var saving = false
    @State private var failed = false
    @GestureState private var translation: CGSize = .zero
    @GestureState private var magnification: CGFloat = 1
    @FocusState private var focused: Bool

    private var zoom: CGFloat {
        min(max(photo.zoom * magnification, AvatarPhoto.zoomRange.lowerBound), AvatarPhoto.zoomRange.upperBound)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Crop Avatar").font(Typo.title)
                    Spacer()
                    PillButton("Reset", icon: "refresh") { photo = photo.reset() }
                        .disabled(photo.isDefault)
                }
                Text("Drag to reposition. Pinch or use the slider to zoom.")
                    .font(Typo.caption).foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            GeometryReader { proxy in
                canvas(size: proxy.size)
            }
            .frame(minHeight: 180, idealHeight: 320, maxHeight: 320)
            .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            zoomControls
            if failed {
                Text("Couldn’t crop this photo. Try another image.")
                    .font(Typo.caption).foregroundStyle(Palette.danger)
            }
            HStack(spacing: 8) {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                PillButton("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                PillButton("Apply Crop", kind: .primary, action: render).keyboardShortcut(.defaultAction)
            }
        }
        .disabled(saving)
        .padding(22)
        .frame(width: 420)
        .background(Palette.card)
        .clipShape(RoundedRectangle(cornerRadius: Radius.dialog, style: .continuous))
        .padding(.vertical, 16)
        .onAppear { focused = true }
    }

    private func canvas(size: CGSize) -> some View {
        let diameter = max(1, min(size.width, size.height) - 28)
        let circle = CGRect(x: (size.width - diameter) / 2, y: (size.height - diameter) / 2,
                            width: diameter, height: diameter)
        let current = photo.adjusted(zoom: zoom, drag: translation, diameter: diameter)
        let image = current.imageFrame(diameter: diameter)
        return ZStack {
            Palette.window
            Image(decorative: current.image, scale: 1)
                .resizable().interpolation(.high)
                .frame(width: image.width, height: image.height)
                .background(.white)
                .position(x: circle.minX + image.midX, y: circle.minY + image.midY)
            Path { path in
                path.addRect(CGRect(origin: .zero, size: size))
                path.addEllipse(in: circle)
            }
            .fill(.black.opacity(0.55), style: FillStyle(eoFill: true))
            Circle()
                .strokeBorder(.white.opacity(0.94), lineWidth: 1.5)
                .shadow(color: .black.opacity(0.25), radius: 2)
                .frame(width: diameter, height: diameter)
            if translation != .zero || magnification != 1 {
                Path { path in
                    for position in [diameter / 3, 2 * diameter / 3] {
                        path.move(to: CGPoint(x: 0, y: position))
                        path.addLine(to: CGPoint(x: diameter, y: position))
                        path.move(to: CGPoint(x: position, y: 0))
                        path.addLine(to: CGPoint(x: position, y: diameter))
                    }
                }
                .stroke(.white.opacity(0.6), lineWidth: 0.8)
                .frame(width: diameter, height: diameter)
                .clipShape(Circle())
            }
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .updating($translation) { drag, state, _ in state = drag.translation }
            .onEnded { drag in
                focused = true
                photo = photo.adjusted(zoom: photo.zoom, drag: drag.translation, diameter: diameter)
            })
        .simultaneousGesture(MagnifyGesture()
            .updating($magnification) { pinch, state, _ in state = pinch.magnification }
            .onEnded { pinch in photo = photo.adjusted(zoom: photo.zoom * pinch.magnification) })
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
            let step: CGFloat = press.modifiers.contains(.shift) ? 12 : 2
            let movement: CGSize
            switch press.key {
            case .leftArrow: movement = CGSize(width: -step, height: 0)
            case .rightArrow: movement = CGSize(width: step, height: 0)
            case .upArrow: movement = CGSize(width: 0, height: -step)
            case .downArrow: movement = CGSize(width: 0, height: step)
            default: return .ignored
            }
            photo = photo.adjusted(zoom: photo.zoom, drag: movement, diameter: diameter)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Crop Preview")
        .accessibilityHint("Use the arrow keys to move the photo.")
    }

    private var zoomControls: some View {
        HStack(spacing: 10) {
            zoomButton("Zoom Out", symbol: "minus", step: -0.25)
            Slider(value: Binding(get: { zoom }, set: { photo = photo.adjusted(zoom: $0) }), in: AvatarPhoto.zoomRange)
                .tint(Palette.orange)
                .accessibilityLabel("Zoom")
                .accessibilityValue(Text(verbatim: zoomLabel))
            zoomButton("Zoom In", symbol: "plus", step: 0.25)
            Text(verbatim: zoomLabel).font(Typo.captionStrong).monospacedDigit()
                .foregroundStyle(Palette.secondary)
                .frame(minWidth: 44, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }

    private var zoomLabel: String { "\(Int((zoom * 100).rounded()))%" }

    private func zoomButton(_ label: LocalizedStringKey, symbol: String, step: CGFloat) -> some View {
        let next = photo.adjusted(zoom: photo.zoom + step)
        let enabled = next.zoom != photo.zoom
        return Button { photo = next } label: {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(Palette.tonal, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(Pressable())
        .accessibilityLabel(label)
        .help(Text(label))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }

    private func render() {
        guard !saving else { return }
        saving = true
        let selection = photo
        Task {
            defer { saving = false }
            do {
                let jpeg = try await Task.detached { try selection.jpeg() }.value
                apply(selection, jpeg)
            } catch { failed = true }
        }
    }
}
