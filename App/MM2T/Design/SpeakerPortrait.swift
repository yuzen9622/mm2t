import SwiftUI

@MainActor enum SpeakerPortrait {
    enum Age: CaseIterable {
        case child, young, middle, older

        var label: LocalizedStringKey {
            switch self {
            case .child: "Children"
            case .young: "Young Adults"
            case .middle: "Middle Age"
            case .older: "Older Adults"
            }
        }
    }

    static let options: [(id: String, age: Age, label: LocalizedStringKey)] = [
        ("01-crop", .young, "Short crop"),
        ("02-wave", .young, "Long waves"),
        ("03-curls", .child, "Short curls"),
        ("04-frames", .middle, "Square glasses"),
        ("05-silver", .older, "Silver curls"),
        ("06-beard", .older, "Silver beard"),
        ("07-double-buns", .child, "Double buns"),
        ("08-buzz", .child, "Buzz cut"),
        ("09-ponytail", .young, "High ponytail"),
        ("10-locs", .young, "Tied curls"),
        ("11-bob", .middle, "Chin-length bob"),
        ("12-moustache", .middle, "Side part and mustache"),
        ("13-silver-bun", .older, "Silver bun"),
        ("14-bald", .older, "Bald with silver sides"),
        ("15-visor", .child, "Baseball cap"),
        ("16-cowlick", .child, "Cowlick"),
        ("17-bowl", .child, "Bowl cut"),
        ("18-braids", .child, "Twin braids"),
        ("19-bow", .child, "Side bow"),
        ("20-headband", .child, "Hairband"),
        ("21-pigtails", .child, "Pigtails"),
        ("22-undercut", .young, "Undercut"),
        ("23-topknot", .young, "Topknot"),
        ("24-shag", .young, "Shaggy fringe"),
        ("25-pixie", .young, "Pixie cut"),
        ("26-long-braid", .young, "Side braid"),
        ("27-ringlets", .young, "Long ringlets"),
        ("28-temples", .middle, "Silver temples"),
        ("29-crew", .middle, "Crew cut and beard"),
        ("30-flatcap", .middle, "Flat cap"),
        ("31-chignon", .middle, "Low chignon"),
        ("32-lob", .middle, "Shoulder-length layers"),
        ("33-scarf", .middle, "Headscarf"),
        ("34-pixie", .middle, "Textured crop and glasses"),
        ("35-silver-wave", .older, "Swept silver hair"),
        ("36-receding", .older, "Receding hair and specs"),
        ("37-newsboy", .older, "Newsboy cap"),
        ("38-roll", .older, "Rolled silver curls"),
        ("39-short-fringe", .older, "Silver fringe"),
        ("40-silver-plait", .older, "Silver side braid"),
    ]

    private static let images: [String: NSImage] = Dictionary(uniqueKeysWithValues: options.compactMap { option in
        guard let url = Bundle.main.url(forResource: option.id, withExtension: "svg"),
              let image = NSImage(contentsOf: url) else { return nil }
        return (option.id, image)
    })

    static func image(_ id: String?) -> NSImage? { id.flatMap { images[$0] } }
}

struct SpeakerPortraitPicker: View {
    let selected: String?
    let select: (String) -> Void
    let title: LocalizedStringKey

    @State private var age: SpeakerPortrait.Age

    init(selected: String?, title: LocalizedStringKey = "Choose Avatar", select: @escaping (String) -> Void) {
        self.title = title
        self.selected = selected
        self.select = select
        _age = State(initialValue: SpeakerPortrait.options.first { $0.id == selected }?.age ?? .young)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(Typo.heading)
            HStack(spacing: 2) {
                ForEach(SpeakerPortrait.Age.allCases, id: \.self) { item in
                    Button { age = item } label: {
                        Text(item.label).font(Typo.caption).lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: 26)
                            .background(age == item ? Palette.card : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(age == item ? .isSelected : [])
                }
            }
            .padding(2)
            .background(Palette.field, in: RoundedRectangle(cornerRadius: Radius.row))
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(50)), count: 5), spacing: 8) {
                ForEach(SpeakerPortrait.options.filter { $0.age == age }, id: \.id) { option in
                    choice(option.id, label: option.label)
                }
            }
        }
        .frame(width: 320)
        .padding(12)
    }

    private func choice(_ id: String, label: LocalizedStringKey) -> some View {
        let active = id == selected
        return Button { select(id) } label: {
            Image(nsImage: SpeakerPortrait.image(id) ?? NSImage())
                .resizable().scaledToFit().frame(width: 42, height: 42)
                .padding(4)
                .overlay { if active { Circle().strokeBorder(Palette.orange, lineWidth: 2) } }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(Text(label))
    }
}
