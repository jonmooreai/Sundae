import SwiftUI

/// Full dump: photos, caption, tags, likes, and the one conversation per dump.
struct DumpDetailView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.sideBars) private var sideBars
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let dumpID: ID
    /// The photo to show first, when the dump was opened by tapping one.
    var photoID: ID? = nil

    @State private var dump: Dump?
    @State private var comments: [Comment] = []
    @State private var page = 0
    @State private var errorMessage: String?
    @State private var reporting = false
    @State private var confirmDelete = false
    @State private var confirmBlock: User?
    @State private var showFullScreen = false
    @State private var showComments = false
    @State private var focusComposer = false
    @State private var profileToOpen: ID?
    @State private var width: CGFloat = 393
    @State private var height: CGFloat = 852

    private var isOwn: Bool { dump?.author.id == model.currentUser?.id }

    /// A big screen wider than tall and lying flat (an iPhone Duo open on its side, an iPad on its
    /// side): the photos on the left and the conversation beside them on the right, the way a post
    /// reads on a wide screen. Regular both ways, so never a phone turned sideways.
    private var isWide: Bool {
        sizeClass == .regular && verticalSizeClass == .regular && width > height + 120
    }

    var body: some View {
        Group {
            if isWide, let dump, dump.commentsEnabled {
                HStack(spacing: 0) {
                    post
                    Rectangle()
                        .fill(Theme.hairline)
                        .frame(width: 0.5)
                        .padding(.vertical, 16)
                    CommentsSheet(dump: dump, inline: true, onCountChange: { count in
                        self.dump?.commentCount = count
                    }, onOpenProfile: { user in
                        profileToOpen = user.id
                    })
                    .id(dump.id)
                    .frame(width: min(440, max(320, width * 0.4)))
                }
            } else {
                post
            }
        }
        .background(Theme.background)
        .sideBarChrome { moreMenu }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            width = size.width
            height = size.height
        }
        .sheet(isPresented: $reporting) {
            ReportSheet(target: .dump, targetID: dumpID)
        }
        .confirmsBlock($confirmBlock) { user in
            Task {
                try? await model.api.block(userID: user.id)
                await model.feed.load(refresh: true)
                // Their week is out of reach now, so its page goes too.
                dismiss()
            }
        }
        .confirmationDialog("Delete this week's post?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task {
                    // The post is gone, so its page goes too.
                    if let dump, await model.deletePost(dump) { dismiss() }
                }
            }
        } message: {
            Text("Your photos and any tags on them are removed. Friends keep the photos they posted.")
        }
        .sheet(isPresented: $showComments, onDismiss: { Task { await reloadComments() } }) {
            if let dump {
                CommentsSheet(dump: dump, focusOnOpen: focusComposer, onCountChange: { count in
                    self.dump?.commentCount = count
                }, onOpenProfile: { user in
                    showComments = false
                    profileToOpen = user.id
                })
                .environment(model)
            }
        }
        .navigationDestination(item: $profileToOpen) { id in
            RouteView(route: .profile(id))
        }
        .fullScreenCover(isPresented: $showFullScreen) {
            if let dump, dump.photos.indices.contains(page) {
                FullScreenPhotoView(photo: dump.photos[page], caption: dump.caption)
            }
        }
        .task(id: dumpID) { await load() }
    }

    /// The photos, the caption and the likes, with a taste of the conversation under them where
    /// the conversation is not already beside them.
    private var post: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ScreenHeader(title: dump.map { model.clock.rangeLabel(weekStart: $0.weekStart) } ?? "", showsBack: true) {
                    moreMenu
                }
                if let dump {
                    content(dump)
                } else if let errorMessage {
                    ErrorBanner(message: errorMessage).padding(Theme.pagePadding)
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                }
            }
            .centeredColumn(Theme.postWidth)
            .padding(.bottom, 24)
        }
    }

    /// Report or block someone else's week, edit or delete your own. In the header on a phone,
    /// on the side strip on an iPhone Duo.
    @ViewBuilder
    private var moreMenu: some View {
        if let dump {
            ChromeMenu {
                if isOwn {
                    if model.canEdit(dump) {
                        Button { Task { await model.editThisWeek() } } label: {
                            Label { Text("Edit this week") } icon: { Glyph.edit.regular }
                        }
                    }
                    Button(role: .destructive) { confirmDelete = true } label: {
                        Label { Text("Delete this week") } icon: { Glyph.trash.regular }
                    }
                } else {
                    Button { reporting = true } label: { Label { Text("Report") } icon: { Glyph.flag.regular } }
                    Button(role: .destructive) { confirmBlock = dump.author } label: {
                        Label { Text("Block \(dump.author.firstName)") } icon: { Glyph.block.regular }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func content(_ dump: Dump) -> some View {
        HStack(spacing: 10) {
            NavigationLink(value: Route.profile(dump.author.id)) {
                HStack(spacing: 10) {
                    AvatarView(user: dump.author, size: 36)
                    Text(dump.author.displayName).font(.subheadline.weight(.semibold))
                }
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(.horizontal, Theme.pagePadding)

        PhotoCarousel(photos: dump.photos, index: $page, cornerRadius: PhotoCarousel.radius(sizeClass, sideBars: sideBars), onDoubleTap: {
            if !dump.likedByMe { Task { await toggleLike() } }
        }, tagsLinkToProfiles: true, me: model.currentUser?.id, onReact: reactHandler)
            .focusable()
            .onKeyPress(.leftArrow) { page = max(0, page - 1); return .handled }
            .onKeyPress(.rightArrow) { page = min(dump.photos.count - 1, page + 1); return .handled }
            // Pinching looks closer; Space opens full screen.
            .onKeyPress(.space) { showFullScreen = true; return .handled }

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                LikeButton(liked: dump.likedByMe, celebrates: dump.likedBy.count >= 10) {
                    Task { await toggleLike() }
                }
                if !isWide {
                    Button {
                        focusComposer = true
                        showComments = true
                    } label: {
                        Icon(Glyph.comment, size: 26).foregroundStyle(.primary)
                    }
                    .accessibilityLabel("Comments")
                    .disabled(!dump.commentsEnabled)
                }
                LikesLabel(dump: dump, meID: model.currentUser?.id)
                Spacer(minLength: 8)
                if dump.photos.count > 1 {
                    Text("\(page + 1) of \(dump.photos.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .buttonStyle(.plain)

            if !dump.caption.isEmpty {
                Text(dump.caption).fixedSize(horizontal: false, vertical: true)
            }

            if isOwn {
                SealRow(dump: dump)
            }
        }
        .padding(.horizontal, Theme.pagePadding)

        // The last two comments as a taste; the drawer has the whole conversation. Beside the
        // conversation on a wide screen there is nothing to tease.
        if !isWide {
        VStack(alignment: .leading, spacing: 12) {
            if !dump.commentsEnabled {
                Text("Comments are off for this week.").font(.footnote).foregroundStyle(.secondary)
            } else {
                Button {
                    focusComposer = comments.isEmpty
                    showComments = true
                } label: {
                    HStack(spacing: 8) {
                        Text(dump.commentCount == 0 ? "Add a comment"
                             : dump.commentCount == 1 ? "1 comment" : "\(dump.commentCount) comments")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Icon(Glyph.chevronRight, weight: .bold, size: 13).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                ForEach(comments.suffix(2)) { comment in
                    Button {
                        focusComposer = false
                        showComments = true
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            AvatarView(user: comment.author, size: 24)
                            (Text(comment.author.username).fontWeight(.semibold) + Text("  ") + Text(comment.body))
                                .font(.subheadline)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, Theme.pagePadding)
        .padding(.top, 8)
        }
    }

    private func reloadComments() async {
        comments = (try? await model.api.comments(dumpID: dumpID)) ?? comments
    }

    private func load() async {
        do {
            let loaded = try await model.api.dump(id: dumpID)
            if let photoID, let index = loaded.photos.firstIndex(where: { $0.id == photoID }) {
                page = index
            }
            dump = loaded
            comments = try await model.api.comments(dumpID: dumpID)
        } catch {
            if !error.isCancellation { errorMessage = error.localizedDescription }
        }
    }

    private var reactHandler: ((Photo, String?) -> Void)? {
        guard model.isSunday else { return nil }
        return { photo, emoji in Task { await react(photo, emoji) } }
    }

    /// Shown at once, put back if the server disagrees; the feed's copy follows.
    private func react(_ photo: Photo, _ emoji: String?) async {
        guard let current = dump, let me = model.currentUser else { return }
        dump = current.reacting(photoID: photo.id, emoji: emoji, as: me)
        do {
            let updated = try await model.api.setReaction(photoID: photo.id, emoji: emoji)
            dump = dump?.replacing(updated)
            model.feed.replacePhoto(updated)
        } catch {
            dump = current
            if !error.isCancellation { errorMessage = error.localizedDescription }
        }
    }

    private func toggleLike() async {
        guard let current = dump else { return }
        do {
            dump = try await model.api.setLike(dumpID: current.id, liked: !current.likedByMe)
            if let dump { model.feed.replace(dump) }
        } catch {
            if !error.isCancellation { errorMessage = error.localizedDescription }
        }
    }

}

/// Report is available on every photo, dump, comment and profile.
struct ReportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: Report.Target
    let targetID: ID

    @State private var reason: Report.Reason = .spam
    @State private var note = ""
    @State private var sent = false

    var body: some View {
        NavigationStack {
            SettingsScreen(title: "Report") {
                SettingsGroup(title: "Reason") {
                    ForEach(Report.Reason.allCases) { option in
                        RadioRow(title: option.label, isSelected: reason == option) { reason = option }
                    }
                }
                SettingsGroup(title: "Anything else?", footer: "They are not told who reported them.") {
                    SettingsFieldRow(label: "Note", text: $note, prompt: "Optional", multiline: true)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.textButtonTint() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        Task {
                            try? await model.api.report(Report(target: target, targetID: targetID, reason: reason, note: note))
                            dismiss()
                        }
                    }
                    .textButtonTint()
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
