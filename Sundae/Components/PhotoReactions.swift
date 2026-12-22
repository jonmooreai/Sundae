import SwiftUI

/// The corner of a photo where reactions live: a small pill with the reactions it has (or a
/// smiley to add one), and above it, once tapped, the six to choose from.
struct ReactionCorner: View {
    let photo: Photo
    let me: ID?
    let isOpen: Bool
    let canReact: Bool
    let toggle: () -> Void
    let choose: (String) -> Void
    let showPeople: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if isOpen {
                ReactionBar(selected: photo.reaction(of: me), people: photo.reactions.map(\.user),
                            choose: choose, showPeople: showPeople)
                    .transition(.scale(scale: 0.6, anchor: .bottomTrailing).combined(with: .opacity))
            }
            if canReact || !photo.reactions.isEmpty {
                Button(action: canReact ? toggle : showPeople) {
                    ReactionPill(reactions: photo.reactions, isOpen: isOpen)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// "🥹🔥 3", or a smiley when there are none yet.
struct ReactionPill: View {
    let reactions: [PhotoReaction]
    var isOpen = false
    var size: CGFloat = 26

    var body: some View {
        Group {
            if reactions.isEmpty {
                Icon(Glyph.react, weight: isOpen ? .fill : .bold, size: size * 0.6)
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Color.black.opacity(0.55), in: Circle())
            } else {
                HStack(spacing: 3) {
                    Text(PhotoReaction.summary(reactions).prefix(3).joined())
                        .font(.system(size: size * 0.5))
                    if reactions.count > 1 {
                        Text("\(reactions.count)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .contentTransition(.numericText())
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: size)
                .background(Color.black.opacity(0.55), in: Capsule())
            }
        }
        .animation(.bouncy(duration: 0.35), value: reactions)
        .accessibilityLabel(Self.label(reactions))
    }

    static func label(_ reactions: [PhotoReaction]) -> String {
        guard !reactions.isEmpty else { return "React" }
        let summary = PhotoReaction.summary(reactions).joined(separator: " ")
        return reactions.count == 1 ? "1 reaction, \(summary)" : "\(reactions.count) reactions, \(summary)"
    }
}

/// The six reactions in a row, your own one ringed. Tapping yours again takes it back. When
/// anyone has reacted, their faces at the end open the list of who.
struct ReactionBar: View {
    let selected: String?
    let people: [User]
    let choose: (String) -> Void
    let showPeople: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(PhotoReaction.choices, id: \.self) { emoji in
                Button { choose(emoji) } label: {
                    Text(emoji)
                        .font(.system(size: 24))
                        .frame(width: 40, height: 40)
                        .background {
                            if selected == emoji { Circle().fill(Color.white.opacity(0.35)) }
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(ReactionPress())
                .accessibilityLabel(selected == emoji ? "Take back \(emoji)" : "React \(emoji)")
            }
            if !people.isEmpty {
                Button(action: showPeople) {
                    FacePile(users: Array(uniquePeople.prefix(2)), size: 24)
                        .frame(height: 40)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("See who reacted")
            }
        }
        .padding(.horizontal, 4)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
    }

    private var uniquePeople: [User] {
        var seen = Set<ID>()
        return people.reversed().filter { seen.insert($0.id).inserted }
    }
}

/// A reaction grows a little under the finger.
private struct ReactionPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 1.25 : 1)
            .animation(.bouncy(duration: 0.25), value: configuration.isPressed)
    }
}

/// Who reacted to a photo, and with what.
struct ReactionsSheet: View {
    let photo: Photo
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Reactions").font(Theme.display(26))
                Spacer()
                IconButton(glyph: Glyph.close, label: "Close", size: 20) { dismiss() }
                    .padding(.trailing, -8)
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.top, 20)
            .padding(.bottom, 8)
            if photo.reactions.isEmpty {
                Text("Nobody's reacted yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.pagePadding)
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(photo.reactions.reversed(), id: \.user.id) { reaction in
                            HStack {
                                UserRow(user: reaction.user, title: reaction.user.displayName, subtitle: "@\(reaction.user.username)")
                                Text(reaction.emoji).font(.system(size: 28))
                            }
                            .padding(.horizontal, Theme.pagePadding)
                            .padding(.vertical, 6)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.bottom, 24)
                }
            }
        }
        .background(Theme.background)
        .presentationBackground(Theme.background)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
