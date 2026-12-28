import SwiftUI

/// "We were all there": friends who posted this week and tagged each other, their photos of it
/// side by side. Found on the phone from the weeks already in the feed; nothing new is sent.
struct SharedMoment: Identifiable, Equatable {
    struct Shot: Identifiable, Equatable {
        let photo: Photo
        let author: User
        var id: ID { photo.id }
    }

    /// Everyone in it, you first, then by name.
    let people: [User]
    /// Their photos with each other in them, a few from each person in turn.
    let shots: [Shot]
    var id: String { people.map(\.id).sorted().joined(separator: ",") }

    static let maxShots = 12

    /// Moments in this week's posts: people who tagged one another, joined up (Pat tagged Sam and
    /// Sam tagged Lee is one moment), with photos from at least two of them. Each friend's week
    /// once, however many times the feed holds it.
    static func find(in dumps: [Dump], me: ID?) -> [SharedMoment] {
        var seen = Set<ID>()
        let weeks = dumps.filter { seen.insert($0.id).inserted }
        var weekOf: [ID: Dump] = [:]
        for dump in weeks where weekOf[dump.author.id] == nil { weekOf[dump.author.id] = dump }

        // Who is joined to whom, by a tag of someone who posted too.
        var parent: [ID: ID] = [:]
        func root(_ id: ID) -> ID {
            var id = id
            while let up = parent[id], up != id { id = up }
            return id
        }
        var involved = Set<ID>()
        func join(_ a: ID, _ b: ID) {
            involved.formUnion([a, b])
            let ra = root(a), rb = root(b)
            if ra != rb { parent[ra] = rb }
        }
        var shots: [ID: [Photo]] = [:]
        for (author, dump) in weekOf {
            for photo in dump.photos.sorted(by: { $0.order < $1.order }) {
                let others = photo.visibleTags.filter { !$0.isShared }.map(\.taggedUser.id)
                    .filter { $0 != author && weekOf[$0] != nil }
                guard !others.isEmpty else { continue }
                for other in others { join(author, other) }
                shots[author, default: []].append(photo)
            }
        }

        var groups: [ID: [ID]] = [:]
        for author in involved { groups[root(author), default: []].append(author) }
        let moments: [SharedMoment] = groups.values.compactMap { members in
            let withPhotos = members.filter { !(shots[$0] ?? []).isEmpty }
            guard members.count >= 2, withPhotos.count >= 2 else { return nil }
            let people = members.compactMap { weekOf[$0]?.author }.sorted { a, b in
                if (a.id == me) != (b.id == me) { return a.id == me }
                return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
            }
            // In turn: each person's first, then each one's second, so nobody's photos crowd out the rest.
            var picked: [Shot] = []
            var round = 0
            while picked.count < maxShots {
                var added = false
                for person in people {
                    guard let list = shots[person.id], round < list.count else { continue }
                    picked.append(Shot(photo: list[round], author: person))
                    added = true
                    if picked.count == maxShots { break }
                }
                if !added { break }
                round += 1
            }
            return SharedMoment(people: people, shots: picked)
        }
        return moments.sorted { $0.people.count > $1.people.count || ($0.people.count == $1.people.count && $0.id < $1.id) }
    }

    /// "You and Maya were both there", "Maya, Theo and Sam were all there",
    /// "You, Maya and 3 others were all there".
    func title(me: ID?) -> String {
        let names = people.map { $0.id == me ? "You" : $0.firstName }
        switch names.count {
        case 2: return "\(names[0]) and \(names[1]) were both there"
        case 3: return "\(names[0]), \(names[1]) and \(names[2]) were all there"
        default: return "\(names[0]), \(names[1]) and \(names.count - 2) others were all there"
        }
    }
}

/// The card for a shared moment: who, then their photos in a row, each with whose it is.
struct SharedMomentCard: View {
    let moment: SharedMoment
    let me: ID?
    let open: (SharedMoment.Shot) -> Void

    /// The width inside the card, measured. The card's width never depends on the photos, so
    /// this settles in one pass.
    @State private var stripWidth: CGFloat = 0

    /// More photos than three across can hold.
    private var moreThanFit: Bool { moment.shots.count > 3 }

    /// Three across fill the card; with more, a little of the fourth shows, to say there are
    /// more to swipe to.
    private var tile: CGFloat {
        guard stripWidth > 0 else { return 100 }
        let across: CGFloat = moreThanFit ? 3.4 : 3
        return max(64, ((stripWidth - 8 * (across.rounded(.up) - 1)) / across).rounded(.down))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                FacePile(users: Array(moment.people.prefix(4)), size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("We were all there")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                        .tracking(0.6)
                    Text(moment.title(me: me))
                        .font(Theme.display(20))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // Nothing runs past the card's edge.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(moment.shots) { shot in
                        Button { open(shot) } label: {
                            Color.clear
                                .frame(width: tile, height: tile)
                                .overlay { PhotoView(source: shot.photo.source) }
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(alignment: .bottomLeading) {
                                    Text(shot.author.id == me ? "yours" : "from \(shot.author.firstName)")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 4)
                                        .background(.regularMaterial, in: Capsule())
                                        .padding(6)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(shot.author.id == me ? "Your photo" : "Photo from \(shot.author.displayName)")
                    }
                }
            }
            .scrollDisabled(!moreThanFit)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stripWidth = $0 }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("shared-moment")
    }
}
