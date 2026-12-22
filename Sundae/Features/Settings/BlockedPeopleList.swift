import SwiftUI

/// Everyone you have blocked, each with Unblock. What a block took away (follows, tags,
/// comments) stays away; unblocking only lets you find each other again.
struct BlockedPeopleList: View {
    @Environment(AppModel.self) private var model
    /// Nil until they load, or when they couldn't.
    @State private var people: [User]?
    @State private var loadFailed = false
    @State private var unblocking: Set<ID> = []
    @State private var unblockFailed = false

    var body: some View {
        SettingsScreen(title: "Blocked people") {
            if let people {
                if people.isEmpty {
                    note("Nobody's blocked. If you ever block someone, they'll be here in case you change your mind.")
                } else {
                    SettingsGroup(footer: "Unblocking lets you find each other again. Follows, tags and comments from before stay gone.") {
                        ForEach(people) { user in
                            HStack(spacing: 12) {
                                AvatarView(user: user, size: 40)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(user.displayName).font(.body).lineLimit(1)
                                    Text("@\(user.username)").font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Button("Unblock") { Task { await unblock(user) } }
                                    .buttonStyle(.pill(.secondary, size: .small))
                                    .disabled(unblocking.contains(user.id))
                                    .accessibilityLabel("Unblock \(user.displayName)")
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .transition(.opacity)
                        }
                    }
                }
            } else if loadFailed {
                note("We couldn't load the people you've blocked. Check your connection and try again.")
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
            }
        }
        .task {
            guard people == nil else { return }
            do {
                people = try await model.api.blockedUsers()
            } catch {
                loadFailed = true
            }
        }
        .alert("Couldn't unblock just now", isPresented: $unblockFailed) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Check your connection and try again.")
        }
    }

    private func unblock(_ user: User) async {
        unblocking.insert(user.id)
        defer { unblocking.remove(user.id) }
        do {
            try await model.api.unblock(userID: user.id)
            Haptics.light()
            withAnimation(.snappy(duration: 0.2)) { people?.removeAll { $0.id == user.id } }
            model.followsChanged += 1
        } catch {
            if !error.isCancellation { unblockFailed = true }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.top, 40)
    }
}
