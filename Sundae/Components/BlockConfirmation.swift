import SwiftUI

/// "Block Pat?" with what it does, before it happens. Blocking can be undone from Settings,
/// Blocked people, but what it removes (follows, tags, comments) stays removed.
struct BlockConfirmation: ViewModifier {
    @Binding var user: User?
    let block: (User) -> Void

    static func title(_ user: User) -> String { "Block \(user.firstName)?" }
    static let message = "You won't see each other's weeks, and any follows, tags and comments between you are taken away. You can unblock them later in Settings."

    func body(content: Content) -> some View {
        content.confirmationDialog(user.map { Self.title($0) } ?? "Block?",
                                   isPresented: Binding(get: { user != nil }, set: { if !$0 { user = nil } }),
                                   titleVisibility: .visible, presenting: user) { user in
            Button("Block", role: .destructive) { block(user) }
        } message: { _ in
            Text(Self.message)
        }
    }
}

extension View {
    /// Asks before blocking `user`, then calls `block`.
    func confirmsBlock(_ user: Binding<User?>, block: @escaping (User) -> Void) -> some View {
        modifier(BlockConfirmation(user: user, block: block))
    }
}
