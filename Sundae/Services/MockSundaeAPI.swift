import Foundation

/// In-memory backend with seeded friends, dumps, tags and follow requests.
///
/// It enforces the same rules the real server will: the Sunday gate on every social read
/// and write, one dump per week, the end-of-Sunday lock, the photo and tag caps, and the
/// "only follows can tag" rule. Swapping in the live client should not change app behavior.
actor MockSundaeAPI: SundaeAPI {
    private var clock: SundayClock
    private static let meID = "u_me"
    private let meID = MockSundaeAPI.meID

    private struct SeedData {
        var users: [ID: User]
        var follows: [Follow]
        var dumps: [ID: Dump]
        var comments: [ID: [Comment]]
    }

    private var users: [ID: User] = [:]
    private var follows: [Follow] = []
    private var dumps: [ID: Dump] = [:]
    private var comments: [ID: [Comment]] = [:]
    /// Comment id to the people who liked it. Seeded likes live in `likeCount` on the comment.
    private var commentLikes: [ID: Set<ID>] = [:]
    private var done: [SuggestionDone] = []
    private var blocked: Set<ID> = []
    private var settings = AccountSettings()
    private var signedInUserID: ID?

    private static let avatarKey = "mock.avatarData"

    init(clock: SundayClock) {
        self.clock = clock
        var seed = Self.makeSeed(clock: clock)
        // A profile photo chosen in an earlier run comes back, so the demo feels saved.
        if let data = UserDefaults.standard.data(forKey: Self.avatarKey), var me = seed.users[Self.meID] {
            me.avatar = .data(data)
            Self.propagate(me, users: &seed.users, dumps: &seed.dumps, comments: &seed.comments)
        }
        users = seed.users
        follows = seed.follows
        dumps = seed.dumps
        comments = seed.comments
    }

    /// Every copy of a user (authors, likers, tagged people, commenters) takes the new value.
    private static func propagate(_ user: User, users: inout [ID: User], dumps: inout [ID: Dump], comments: inout [ID: [Comment]]) {
        users[user.id] = user
        for (id, var dump) in dumps {
            if dump.author.id == user.id { dump.author = user }
            dump.likedBy = dump.likedBy.map { $0.id == user.id ? user : $0 }
            dump.photos = dump.photos.map { photo in
                var photo = photo
                photo.tags = photo.tags.map { tag in
                    var tag = tag
                    if tag.taggedUser.id == user.id { tag.taggedUser = user }
                    return tag
                }
                photo.reactions = photo.reactions.map { $0.user.id == user.id ? PhotoReaction(emoji: $0.emoji, user: user) : $0 }
                return photo
            }
            dumps[id] = dump
        }
        for (id, list) in comments {
            comments[id] = list.map { comment in
                var comment = comment
                if comment.author.id == user.id { comment.author = user }
                return comment
            }
        }
    }

    /// The debug "pretend it's Sunday" switch moves the mock's clock too, so the gate agrees with the UI.
    func setClock(_ clock: SundayClock) {
        self.clock = clock
        let seed = Self.makeSeed(clock: clock)
        users = seed.users
        follows = seed.follows
        dumps = seed.dumps
        comments = seed.comments
        blocked = []
    }

    // MARK: - Guards

    private func latency() async throws {
        try await Task.sleep(for: .milliseconds(120))
    }

    private func requireSignedIn() throws -> User {
        guard let id = signedInUserID, let me = users[id] else { throw SundaeError.notAuthorized }
        return me
    }

    private func requireSunday() throws {
        guard clock.isSunday() else { throw SundaeError.sundayClosed }
    }

    private func isFollowing(_ follower: ID, _ followee: ID) -> Bool {
        follows.contains { $0.followerID == follower && $0.followeeID == followee && $0.status == .accepted }
    }

    /// As the server: the author, a public author, someone following, or someone tagged in it whose
    /// tag is waiting or approved.
    private func canRead(_ dump: Dump, as viewer: ID) -> Bool {
        if blocked.contains(dump.author.id) { return false }
        return dump.author.id == viewer || dump.author.isPublic || isFollowing(viewer, dump.author.id)
            || isTagged(viewer, in: dump, statuses: [.pending, .approved])
    }

    private func isTagged(_ viewer: ID, in dump: Dump, statuses: Set<Tag.Status>) -> Bool {
        dump.photos.contains { photo in photo.tags.contains { $0.taggedUser.id == viewer && statuses.contains($0.status) } }
    }

    private func relationship(of viewer: ID, to target: ID) -> Relationship {
        if viewer == target { return .me }
        if blocked.contains(target) { return .blocked }
        if let f = follows.first(where: { $0.followerID == viewer && $0.followeeID == target }) {
            return f.status == .accepted ? .following : .requested
        }
        return .notFollowing
    }

    // MARK: - Session

    func signIn(_ method: SignInMethod) async throws -> SignInOutcome {
        try await latency()
        if case .phone(_, let code) = method, code.count != 6 { throw SundaeError.invalidCode }
        // Demo data always starts as someone new, so every onboarding step can be seen.
        return .newAccount(ticket: "mock-signup-ticket")
    }

    func createAccount(ticket: String, username: String, name: String?) async throws -> Session {
        try await latency()
        var me = users[meID]!
        if !username.isEmpty { me.username = username }
        if let name, !name.isEmpty { me.name = name }
        users[meID] = me
        signedInUserID = meID
        return Session(token: "mock-session-token", user: me)
    }

    func restoreSession(token: String) async throws -> User? {
        guard token == "mock-session-token" else { return nil }
        signedInUserID = meID
        return users[meID]
    }

    func signOut() async throws {
        signedInUserID = nil
    }

    func updateProfile(name: String, username: String, bio: String) async throws -> User {
        var me = try requireSignedIn()
        me.name = name
        me.username = username
        me.bio = bio
        Self.propagate(me, users: &users, dumps: &dumps, comments: &comments)
        return me
    }

    func updateAvatar(_ photo: ProcessedPhoto) async throws -> User {
        var me = try requireSignedIn()
        me.avatar = .data(photo.data)
        Self.propagate(me, users: &users, dumps: &dumps, comments: &comments)
        UserDefaults.standard.set(photo.data, forKey: Self.avatarKey)
        return me
    }

    func accountSettings() async throws -> AccountSettings {
        _ = try requireSignedIn()
        return settings
    }

    func updateAccountSettings(_ patch: AccountSettingsPatch) async throws {
        var me = try requireSignedIn()
        settings = patch.applied(to: settings)
        me.isPublic = settings.isPublic
        users[me.id] = me
        // Going public says yes to everyone waiting, as on the server.
        if me.isPublic {
            for i in follows.indices where follows[i].followeeID == me.id && follows[i].status == .requested {
                follows[i].status = .accepted
            }
        }
    }

    func deleteAccount() async throws {
        let me = try requireSignedIn()
        dumps = dumps.filter { $0.value.author.id != me.id }
        for (id, var dump) in dumps {
            dump.photos = dump.photos.map { photo in
                var p = photo
                p.tags.removeAll { $0.taggedUser.id == me.id }
                return p
            }
            dumps[id] = dump
        }
        signedInUserID = nil
    }

    // MARK: - Feed and dumps

    func feed(olderThan: Date?, limit: Int) async throws -> [Dump] {
        let me = try requireSignedIn()
        try requireSunday()
        try await latency()
        return dumps.values
            .filter { dump in
                // A week with a photo of you once you said yes to it, as on the server.
                !blocked.contains(dump.author.id) && (dump.author.id == me.id || dump.author.isPublic
                    || isFollowing(me.id, dump.author.id) || isTagged(me.id, in: dump, statuses: [.approved]))
            }
            .filter { dump in olderThan.map { dump.createdAt < $0 } ?? true }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(limit)
            .map { $0 }
    }

    func dump(id: ID) async throws -> Dump {
        let me = try requireSignedIn()
        try requireSunday()
        guard let dump = dumps[id] else { throw SundaeError.notFound }
        guard canRead(dump, as: me.id) else { throw SundaeError.notAuthorized }
        return dump
    }

    func myDump(weekStart: Date) async throws -> Dump? {
        let me = try requireSignedIn()
        return dumps.values.first { $0.author.id == me.id && $0.weekStart == weekStart }
    }

    func saveDump(_ draft: DumpDraft, weekStart: Date) async throws -> Dump {
        let me = try requireSignedIn()
        // Monday morning is for the week that just ended, for anyone who missed its Sunday.
        let late = weekStart == clock.lateWeekStart()
        if !late { try requireSunday() }
        guard (1...DumpDraft.maxPhotos).contains(draft.photos.count) else { throw SundaeError.tooManyPhotos }
        guard draft.clipCount <= PhotoVideo.maxClips else { throw SundaeError.tooManyClips }
        guard draft.photos.allSatisfy({ $0.taggedUsers.count <= DumpDraft.maxTagsPerPhoto }) else { throw SundaeError.tooManyTags }
        guard draft.caption.count <= DumpDraft.maxCaptionLength else { throw SundaeError.captionTooLong }
        guard late || weekStart == clock.weekStart() else { throw SundaeError.dumpLocked }
        try await latency()

        let taggable = Set(taggableIDs(for: me.id))
        let existing = dumps.values.first { $0.author.id == me.id && $0.weekStart == weekStart }
        if let existing, existing.isLocked, !late { throw SundaeError.dumpLocked }

        let dumpID = existing?.id ?? "d_\(UUID().uuidString)"
        let oldPhotos = Dictionary(uniqueKeysWithValues: (existing?.photos ?? []).map { ($0.id, $0) })

        let photos: [Photo] = draft.photos.enumerated().map { index, draftPhoto in
            let old = oldPhotos[draftPhoto.id] ?? draftPhoto.replaces.flatMap { oldPhotos[$0] }
            let tags: [Tag] = draftPhoto.taggedUsers.filter { taggable.contains($0.id) }.map { user in
                if let kept = old?.tags.first(where: { $0.taggedUser.id == user.id && $0.status != .declined && $0.status != .removed }) {
                    return kept
                }
                return Tag(id: "t_\(UUID().uuidString)", photoID: draftPhoto.id, taggerID: me.id,
                           taggedUser: user, status: .pending, respondedAt: nil)
            }
            return Photo(id: draftPhoto.id, dumpID: dumpID, order: index, source: draftPhoto.source,
                         width: draftPhoto.width, height: draftPhoto.height,
                         altText: draftPhoto.altText.isEmpty ? nil : draftPhoto.altText,
                         caption: draftPhoto.caption.isEmpty ? nil : draftPhoto.caption, tags: tags,
                         madeWithAI: draftPhoto.madeWithAI ? true : nil, reactions: old?.reactions ?? [],
                         video: draftPhoto.keepsMotion ? (Self.keep(draftPhoto.video) ?? old?.video) : nil)
        }

        let dump = Dump(id: dumpID, author: me, weekStart: weekStart, caption: draft.caption,
                        createdAt: existing?.createdAt ?? clock.now(), lockedAt: nil, photos: photos,
                        commentsEnabled: draft.commentsEnabled,
                        likedBy: existing?.likedBy ?? [], likedByMe: false,
                        commentCount: existing?.commentCount ?? 0, postedLate: existing?.postedLate ?? late)
        dumps[dumpID] = dump
        return dump
    }

    func setReaction(photoID: ID, emoji: String?) async throws -> Photo {
        let me = try requireSignedIn()
        try requireSunday()
        if let emoji, !PhotoReaction.choices.contains(emoji) { throw SundaeError.notFound }
        for (dumpID, var dump) in dumps {
            guard let p = dump.photos.firstIndex(where: { $0.id == photoID }) else { continue }
            guard canRead(dump, as: me.id) else { throw SundaeError.notFound }
            dump.photos[p].reactions.removeAll { $0.user.id == me.id }
            if let emoji { dump.photos[p].reactions.append(PhotoReaction(emoji: emoji, user: me)) }
            dumps[dumpID] = dump
            return dump.photos[p]
        }
        throw SundaeError.notFound
    }

    func deleteDump(id: ID) async throws {
        let me = try requireSignedIn()
        guard let dump = dumps[id] else { throw SundaeError.notFound }
        guard dump.author.id == me.id else { throw SundaeError.notAuthorized }
        dumps[id] = nil
        comments[id] = nil
    }

    func setLike(dumpID: ID, liked: Bool) async throws -> Dump {
        let me = try requireSignedIn()
        try requireSunday()
        guard var dump = dumps[dumpID], canRead(dump, as: me.id) else { throw SundaeError.notFound }
        dump.likedBy.removeAll { $0.id == me.id }
        if liked { dump.likedBy.insert(me, at: 0) }
        dump.likedByMe = liked
        dumps[dumpID] = dump
        return dump
    }

    func comments(dumpID: ID) async throws -> [Comment] {
        let me = try requireSignedIn()
        try requireSunday()
        guard let dump = dumps[dumpID], canRead(dump, as: me.id) else { throw SundaeError.notFound }
        return (comments[dumpID] ?? []).sorted { $0.createdAt < $1.createdAt }.map { withLikes($0, viewer: me.id) }
    }

    private func withLikes(_ comment: Comment, viewer: ID) -> Comment {
        var comment = comment
        comment.likedByMe = commentLikes[comment.id]?.contains(viewer) ?? false
        return comment
    }

    private func locateComment(_ id: ID) -> (dumpID: ID, index: Int)? {
        for (dumpID, list) in comments {
            if let index = list.firstIndex(where: { $0.id == id }) { return (dumpID, index) }
        }
        return nil
    }

    func updateComment(id: ID, body: String) async throws -> Comment {
        let me = try requireSignedIn()
        try requireSunday()
        guard let located = locateComment(id) else { throw SundaeError.notFound }
        let (dumpID, index) = located
        guard comments[dumpID]![index].author.id == me.id else { throw SundaeError.notAuthorized }
        comments[dumpID]![index].body = body
        comments[dumpID]![index].editedAt = clock.now()
        return withLikes(comments[dumpID]![index], viewer: me.id)
    }

    func deleteComment(id: ID) async throws {
        let me = try requireSignedIn()
        try requireSunday()
        guard let located = locateComment(id), var dump = dumps[located.dumpID] else { throw SundaeError.notFound }
        let (dumpID, index) = located
        let comment = comments[dumpID]![index]
        guard comment.author.id == me.id || dump.author.id == me.id else { throw SundaeError.notAuthorized }
        // Its replies go with it, like on the server.
        let gone = comments[dumpID]!.filter { $0.id == id || $0.parentID == id }.map(\.id)
        comments[dumpID]!.removeAll { gone.contains($0.id) }
        _ = index
        for goneID in gone { commentLikes[goneID] = nil }
        dump.commentCount = max(0, dump.commentCount - gone.count)
        dumps[dumpID] = dump
    }

    func setCommentLike(id: ID, liked: Bool) async throws -> Comment {
        let me = try requireSignedIn()
        try requireSunday()
        guard let located = locateComment(id) else { throw SundaeError.notFound }
        let (dumpID, index) = located
        var likers = commentLikes[id] ?? []
        let was = likers.contains(me.id)
        if liked { likers.insert(me.id) } else { likers.remove(me.id) }
        commentLikes[id] = likers
        if liked && !was { comments[dumpID]![index].likeCount += 1 }
        if !liked && was { comments[dumpID]![index].likeCount = max(0, comments[dumpID]![index].likeCount - 1) }
        return withLikes(comments[dumpID]![index], viewer: me.id)
    }

    func addComment(dumpID: ID, body: String, replyingTo parentID: ID?) async throws -> Comment {
        let me = try requireSignedIn()
        try requireSunday()
        guard var dump = dumps[dumpID], canRead(dump, as: me.id) else { throw SundaeError.notFound }
        guard dump.commentsEnabled else { throw SundaeError.notAuthorized }
        // One level deep, like the server: a reply to a reply goes under the same comment.
        var parent: ID?
        if let parentID {
            guard let found = comments[dumpID]?.first(where: { $0.id == parentID }) else { throw SundaeError.notFound }
            parent = found.parentID ?? found.id
        }
        let comment = Comment(id: "c_\(UUID().uuidString)", dumpID: dumpID, author: me, body: body, createdAt: clock.now(),
                              parentID: parent)
        comments[dumpID, default: []].append(comment)
        dump.commentCount += 1
        dumps[dumpID] = dump
        return comment
    }

    // MARK: - Profiles

    func profile(userID: ID) async throws -> Profile {
        let me = try requireSignedIn()
        try requireSunday()
        guard let user = users[userID] else { throw SundaeError.notFound }
        try await latency()
        let rel = relationship(of: me.id, to: userID)
        let canSee = rel == .me || rel == .following || user.isPublic
        let starts = clock.recentWeekStarts(count: 12)
        var weeks: [ProfileWeek] = []
        if canSee {
            for start in starts {
                let own = dumps.values.first { $0.author.id == userID && $0.weekStart == start }
                let tagged: [TaggedPhoto] = dumps.values
                    .filter { $0.weekStart == start && $0.author.id != userID && canRead($0, as: me.id) }
                    .flatMap { dump in
                        dump.photos.compactMap { photo in
                            photo.tags.first { $0.taggedUser.id == userID && $0.status == .approved }
                                .map { TaggedPhoto(photo: photo, from: dump.author, tag: $0) }
                        }
                    }
                    .sorted { ($0.tag.respondedAt ?? .distantPast) < ($1.tag.respondedAt ?? .distantPast) }
                let week = ProfileWeek(weekStart: start, dump: own, tagged: tagged)
                // Other people's current week only shows once something is in it.
                if start == starts.first, rel != .me, week.isEmpty { continue }
                weeks.append(week)
            }
            // Trim leading empties older than the user's first activity so a new account isn't a wall of gaps.
            while let last = weeks.last, last.isEmpty, weeks.count > 1 { weeks.removeLast() }
        }
        let followers = follows.filter { $0.followeeID == userID && $0.status == .accepted }.count
        let following = follows.filter { $0.followerID == userID && $0.status == .accepted }.count
        return Profile(user: user, relationship: rel, weeks: weeks,
                       followerCount: canSee ? followers : nil,
                       followingCount: canSee ? following : nil)
    }

    func searchUsers(_ query: String) async throws -> [ListedPerson] {
        let me = try requireSignedIn()
        try requireSunday()
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        return users.values
            .filter { $0.id != me.id && !blocked.contains($0.id) }
            .filter { $0.username.lowercased().contains(q) || $0.name.lowercased().contains(q) }
            .sorted { $0.username < $1.username }
            .map { listed(withContext($0, viewer: me.id), viewer: me.id) }
    }

    private func listed(_ user: User, viewer: ID) -> ListedPerson {
        ListedPerson(user: user, relationship: relationship(of: viewer, to: user.id), followsYou: isFollowing(user.id, viewer))
    }

    /// Fills in "followed by" with the viewer's follows who follow this user.
    private func withContext(_ user: User, viewer: ID) -> User {
        let mine = Set(follows.filter { $0.followerID == viewer && $0.status == .accepted }.map(\.followeeID))
        let names = follows
            .filter { $0.followeeID == user.id && $0.status == .accepted && mine.contains($0.followerID) }
            .compactMap { users[$0.followerID]?.username }
            .sorted()
        var copy = user
        copy.followedBy = names
        return copy
    }

    func suggestedUsers() async throws -> [ListedPerson] {
        let me = try requireSignedIn()
        try requireSunday()
        let myFollows = Set(follows.filter { $0.followerID == me.id }.map(\.followeeID))
        let friendsOfFriends = follows
            .filter { myFollows.contains($0.followerID) && $0.status == .accepted }
            .map(\.followeeID)
        var seen = Set<ID>()
        return friendsOfFriends
            .filter { $0 != me.id && !myFollows.contains($0) && !blocked.contains($0) && seen.insert($0).inserted }
            .compactMap { users[$0] }
            .map { listed(withContext($0, viewer: me.id), viewer: me.id) }
    }

    func follow(userID: ID) async throws -> Relationship {
        let me = try requireSignedIn()
        try requireSunday()
        guard let target = users[userID], userID != me.id else { throw SundaeError.notFound }
        // Asking again changes nothing, except that a request waiting on someone who has since
        // gone public goes through.
        if let i = follows.firstIndex(where: { $0.followerID == me.id && $0.followeeID == userID }) {
            if target.isPublic { follows[i].status = .accepted }
            return follows[i].status == .accepted ? .following : .requested
        }
        let status: Follow.Status = target.isPublic ? .accepted : .requested
        follows.append(Follow(followerID: me.id, followeeID: userID, status: status))
        return status == .accepted ? .following : .requested
    }

    func unfollow(userID: ID) async throws {
        let me = try requireSignedIn()
        try requireSunday()
        follows.removeAll { $0.followerID == me.id && $0.followeeID == userID }
    }

    func followRequests() async throws -> [ListedPerson] {
        let me = try requireSignedIn()
        return follows
            .filter { $0.followeeID == me.id && $0.status == .requested && !blocked.contains($0.followerID) }
            .compactMap { users[$0.followerID] }
            .sorted { $0.username < $1.username }
            .map { ListedPerson(user: $0, relationship: relationship(of: me.id, to: $0.id), followsYou: false) }
    }

    func respondToFollowRequest(from userID: ID, accept: Bool) async throws {
        let me = try requireSignedIn()
        guard let index = follows.firstIndex(where: { $0.followerID == userID && $0.followeeID == me.id && $0.status == .requested }) else { return }
        if accept { follows[index].status = .accepted } else { follows.remove(at: index) }
    }

    private func taggableIDs(for userID: ID) -> [ID] {
        var ids = Set<ID>()
        for f in follows where f.status == .accepted {
            if f.followerID == userID { ids.insert(f.followeeID) }
            if f.followeeID == userID { ids.insert(f.followerID) }
        }
        return ids.subtracting(blocked).sorted()
    }

    func taggableUsers() async throws -> [User] {
        let me = try requireSignedIn()
        return taggableIDs(for: me.id).compactMap { users[$0] }.sorted { $0.displayName < $1.displayName }
    }

    func followers() async throws -> [User] {
        let me = try requireSignedIn()
        return follows
            .filter { $0.followeeID == me.id && $0.status == .accepted && !blocked.contains($0.followerID) }
            .compactMap { users[$0.followerID] }
            .sorted { $0.username < $1.username }
    }

    func following() async throws -> [User] {
        let me = try requireSignedIn()
        return follows
            .filter { $0.followerID == me.id && $0.status == .accepted && !blocked.contains($0.followeeID) }
            .compactMap { users[$0.followeeID] }
            .sorted { $0.username < $1.username }
    }

    func followList(of userID: ID, _ list: PeopleList) async throws -> [ListedPerson] {
        let me = try requireSignedIn()
        try requireSunday()
        guard let owner = users[userID] else { throw SundaeError.notFound }
        let rel = relationship(of: me.id, to: userID)
        guard rel != .blocked, rel == .me || rel == .following || owner.isPublic else { throw SundaeError.notFound }
        let ids = follows
            .filter { $0.status == .accepted && (list == .followers ? $0.followeeID == userID : $0.followerID == userID) }
            .map { list == .followers ? $0.followerID : $0.followeeID }
        return ids.compactMap { users[$0] }
            .filter { !blocked.contains($0.id) }
            .sorted { $0.username < $1.username }
            .map { ListedPerson(user: withContext($0, viewer: me.id), relationship: relationship(of: me.id, to: $0.id),
                                followsYou: isFollowing($0.id, me.id)) }
    }

    func removeFollower(userID: ID) async throws {
        let me = try requireSignedIn()
        follows.removeAll { $0.followerID == userID && $0.followeeID == me.id }
    }

    // MARK: - Tags (every day)

    func pendingTagRequests() async throws -> [TagRequest] {
        let me = try requireSignedIn()
        return dumps.values
            .filter { !blocked.contains($0.author.id) }
            .sorted { $0.createdAt > $1.createdAt }
            .flatMap { dump in
                dump.photos.flatMap { photo in
                    photo.tags
                        .filter { $0.taggedUser.id == me.id && $0.status == .pending }
                        .map { TagRequest(tag: $0, photo: photo, tagger: dump.author, weekStart: dump.weekStart) }
                }
            }
    }

    /// Built from the demo world as the server builds it: likes and comments on your weeks,
    /// replies to your comments, tags of you once answered, and new followers you have not
    /// followed back. All the way back, sixty at a time.
    func activity(before: Date?) async throws -> [ActivityItem] {
        let me = try requireSignedIn()
        let now = clock.now()
        var items: [ActivityItem] = []
        func item(_ kind: ActivityItem.Kind, _ actor: User, at: Date, dump: Dump? = nil, comment: Comment? = nil) {
            guard !blocked.contains(actor.id), actor.id != me.id else { return }
            items.append(ActivityItem(
                id: [kind.rawValue, actor.id, dump?.id, comment?.id].compactMap { $0 }.joined(separator: ":"),
                kind: kind, actor: actor, at: at, dumpID: dump?.id, weekStart: dump?.weekStart,
                photo: dump?.photos.min { $0.order < $1.order }?.source, commentID: comment?.id, commentBody: comment?.body,
                relationship: relationship(of: me.id, to: actor.id)))
        }
        for dump in dumps.values {
            let list = comments[dump.id] ?? []
            if dump.author.id == me.id {
                for (i, user) in dump.likedBy.enumerated() { item(.like, user, at: dump.createdAt.addingTimeInterval(Double(i + 1) * 420), dump: dump) }
                for comment in list { item(.comment, comment.author, at: comment.createdAt, dump: dump, comment: comment) }
            } else if canRead(dump, as: me.id) {
                let answered = dump.photos.flatMap(\.tags).filter { $0.taggedUser.id == me.id && $0.status != .pending }
                if !answered.isEmpty { item(.tag, dump.author, at: dump.createdAt, dump: dump) }
                let mine = Set(list.filter { $0.author.id == me.id }.map(\.id))
                for comment in list where comment.parentID.map(mine.contains) == true {
                    item(.reply, comment.author, at: comment.createdAt, dump: dump, comment: comment)
                }
            }
        }
        for follow in follows where follow.followeeID == me.id && follow.status == .accepted && relationship(of: me.id, to: follow.followerID) == .notFollowing {
            if let user = users[follow.followerID] { item(.follow, user, at: now.addingTimeInterval(-2 * 3600)) }
        }
        let end = min(now, before ?? now)
        return Array(items.filter { $0.at <= end }.sorted { $0.at > $1.at }.prefix(60))
    }

    /// The demo has no pictures to compare.
    func setFingerprints(_ fingerprints: [ID: String]) async throws {
        _ = try requireSignedIn()
    }

    private func updateTag(id: ID, _ change: (inout Tag) -> Void) throws {
        for (dumpID, var dump) in dumps {
            for p in dump.photos.indices {
                if let t = dump.photos[p].tags.firstIndex(where: { $0.id == id }) {
                    change(&dump.photos[p].tags[t])
                    dumps[dumpID] = dump
                    return
                }
            }
        }
        throw SundaeError.notFound
    }

    func respondToTag(id: ID, approve: Bool) async throws {
        let me = try requireSignedIn()
        let now = clock.now()
        try updateTag(id: id) { tag in
            guard tag.taggedUser.id == me.id else { return }
            tag.status = approve ? .approved : .declined
            tag.respondedAt = now
        }
    }

    func removeTaggedPhoto(tagID: ID) async throws {
        let me = try requireSignedIn()
        let now = clock.now()
        try updateTag(id: tagID) { tag in
            guard tag.taggedUser.id == me.id else { return }
            tag.status = .removed
            tag.respondedAt = now
        }
    }

    // MARK: - Suggestions, safety

    func suggestionsDone(weekStart: Date) async throws -> [SuggestionDone] {
        _ = try requireSignedIn()
        let end = clock.weekEnd(containing: weekStart)
        return done.filter { $0.doneOn >= weekStart && $0.doneOn < end }
    }

    func markSuggestionDone(id: String, on day: Date) async throws {
        _ = try requireSignedIn()
        done.removeAll { $0.suggestionID == id }
        done.append(SuggestionDone(suggestionID: id, doneOn: day))
    }

    // MARK: - Ideas near you (weekdays, anonymous)

    /// Three ideas for the cell and day, the same every time so the app and the widget agree.
    /// The mock knows no real streets, so the places are the kind every neighborhood has.
    func localIdeas(cell: String, day: Date) async throws -> [Suggestion] {
        guard !clock.isSunday(day) else { throw SundaeError.sundayClosed }
        guard cell.count >= 5 else { return [] }
        let parts = clock.calendar.dateComponents([.year, .month, .day], from: day)
        let dayString = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        var seed: UInt64 = 5381
        for byte in "\(cell):\(dayString)".utf8 { seed = (seed &* 33) &+ UInt64(byte) }

        struct Template { let slot: Suggestion.TimeOfDay; let place: String; let walk: Int; let text: String; let reason: String }
        let templates: [Template] = [
            Template(slot: .morning, place: "The corner bakery", walk: 6,
                     text: "Pick something you've never tried at the corner bakery.",
                     reason: "Take a photo of it before the first bite."),
            Template(slot: .morning, place: "The park down the street", walk: 9,
                     text: "Take an early walk in the park down the street.",
                     reason: "Low sun and long shadows. Take a photo of the wide view and one small detail."),
            Template(slot: .morning, place: "The café you always walk past", walk: 4,
                     text: "Get a drink you've never ordered at the café you always walk past.",
                     reason: "Take a photo of the cup before the first sip."),
            Template(slot: .afternoon, place: "The library branch", walk: 12,
                     text: "Spend an hour at your library branch.",
                     reason: "Pick a book you'd never choose. Take a photo of the cover."),
            Template(slot: .afternoon, place: "The market", walk: 8,
                     text: "Buy one thing you've never cooked at the market.",
                     reason: "Take a photo of it at home before you cook it."),
            Template(slot: .afternoon, place: "The record shop", walk: 11,
                     text: "Browse the records at the record shop.",
                     reason: "Pick the cover you like most. Snap a pic of it."),
            Template(slot: .evening, place: "The lookout", walk: 0,
                     text: "Watch the sunset from the lookout.",
                     reason: "Bring a friend. Take photos as the color changes."),
            Template(slot: .evening, place: "The restaurant on the corner", walk: 7,
                     text: "Take a friend to the restaurant on the corner.",
                     reason: "Order two things and share. Take a photo of the table."),
            Template(slot: .evening, place: "The pier", walk: 14,
                     text: "Watch the sky change from the pier.",
                     reason: "Stay for the color after sunset. Take photos every few minutes."),
        ]
        let slots: [Suggestion.TimeOfDay] = [.morning, .afternoon, .evening]
        return IdeaGuard.filter(slots.enumerated().map { index, slot in
            let options = templates.filter { $0.slot == slot }
            let pick = options[Int((seed >> UInt64(index * 8)) % UInt64(options.count))]
            return Suggestion(id: "\(Suggestion.nearbyPrefix)\(dayString):\(index)", text: pick.text, reason: pick.reason,
                              categories: [.local], timeOfDay: slot,
                              place: Suggestion.Place(name: pick.place,
                                                      walkMinutes: pick.walk > 0 ? pick.walk : nil,
                                                      distanceMeters: pick.walk > 0 ? Double(pick.walk * 80) : 18_500))
        })
    }

    func block(userID: ID) async throws {
        let me = try requireSignedIn()
        blocked.insert(userID)
        follows.removeAll { ($0.followerID == me.id && $0.followeeID == userID) || ($0.followerID == userID && $0.followeeID == me.id) }
        for (dumpID, var dump) in dumps {
            let authorID = dump.author.id
            for p in dump.photos.indices {
                dump.photos[p].tags.removeAll {
                    ($0.taggedUser.id == me.id && authorID == userID) || ($0.taggedUser.id == userID && authorID == me.id)
                }
                dump.photos[p].reactions.removeAll {
                    ($0.user.id == me.id && authorID == userID) || ($0.user.id == userID && authorID == me.id)
                }
            }
            dumps[dumpID] = dump
        }
    }

    func unblock(userID: ID) async throws {
        _ = try requireSignedIn()
        blocked.remove(userID)
    }

    func blockedUsers() async throws -> [User] {
        _ = try requireSignedIn()
        return blocked.compactMap { users[$0] }.sorted { $0.username < $1.username }
    }

    /// A draft's movie moved somewhere that outlasts the draft, as the server keeps it.
    private static func keep(_ video: PhotoVideo?) -> PhotoVideo? {
        guard var video else { return nil }
        guard case .draft(let name) = video.source else { return video }
        let folder = URL.cachesDirectory.appending(path: "DemoVideos", directoryHint: .isDirectory)
        let target = folder.appending(path: name)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: target.path) {
            try? FileManager.default.copyItem(at: video.url, to: target)
        }
        video.source = .remote(target)
        return video
    }

    /// The same shape the server sends, from the demo's own weeks.
    func exportData() async throws -> DataExport {
        func nullable(_ value: String?) -> Any { value.map { $0 as Any } ?? NSNull() }
        let me = try requireSignedIn()
        var bytes: [URL: Data] = [:]
        let iso = Date.ISO8601FormatStyle()
        let weeks: [[String: Any]] = dumps.values.filter { $0.author.id == me.id }
            .sorted { $0.weekStart > $1.weekStart }
            .map { dump in
                let photos: [[String: Any]] = dump.photos.map { photo in
                    var url: String?
                    switch photo.source {
                    case .remote(let remote): url = remote.absoluteString
                    case .data(let data):
                        let local = URL(string: "mock://photo/\(photo.id)")!
                        bytes[local] = data
                        url = local.absoluteString
                    case .placeholder: url = nil
                    }
                    var movie: String?
                    if let video = photo.video, case .remote(let remote) = video.source { movie = remote.absoluteString }
                    let entry: [String: Any] = [
                        "order": photo.order, "url": nullable(url), "width": photo.width, "height": photo.height,
                        "video_url": nullable(movie), "live": photo.video?.isLive == true,
                        "caption": nullable(photo.caption), "alt_text": nullable(photo.altText),
                        "tagged": photo.visibleTags.filter { !$0.isShared }.map(\.taggedUser.username),
                        "reactions": photo.reactions.map { ["emoji": $0.emoji, "by": $0.user.username] },
                    ]
                    return entry
                }
                let said: [[String: String]] = (comments[dump.id] ?? []).map {
                    ["by": $0.author.username, "body": $0.body, "created_at": iso.format($0.createdAt)]
                }
                let week: [String: Any] = [
                    "week_start": DTO.weekString(dump.weekStart), "shared_at": iso.format(dump.createdAt),
                    "caption": nullable(dump.caption.isEmpty ? nil : dump.caption), "photos": photos,
                    "liked_by": dump.likedBy.map(\.username), "comments": said,
                ]
                return week
            }
        let record: [String: Any] = [
            "exported_at": iso.format(clock.now()),
            "account": ["id": me.id, "username": me.username, "name": me.name, "bio": me.bio],
            "weeks": weeks,
            "following": follows.filter { $0.followerID == me.id && $0.status == .accepted }.compactMap { users[$0.followeeID]?.username }.sorted(),
            "followers": follows.filter { $0.followeeID == me.id && $0.status == .accepted }.compactMap { users[$0.followerID]?.username }.sorted(),
        ]
        let json = try JSONSerialization.data(withJSONObject: record)
        return try DataExport.decode(json, bytes: bytes)
    }

    func report(_ report: Report) async throws {
        _ = try requireSignedIn()
        // Reports go to the moderation queue on the server. Nothing to do locally.
    }

    // MARK: - Seed data

    /// Builds the seed world for a given clock. Static so the actor's init can call it.
    private static func makeSeed(clock: SundayClock) -> SeedData {
        var users: [ID: User] = [:]
        var follows: [Follow] = []
        var dumps: [ID: Dump] = [:]
        var comments: [ID: [Comment]] = [:]
        let meID = Self.meID

        let tz = TimeZone.current.identifier
        func avatar(_ n: Int) -> PhotoSource { .remote(URL(string: "https://i.pravatar.cc/300?img=\(n)")!) }
        func photo(_ seed: Int, _ size: (Int, Int)) -> PhotoSource {
            .remote(URL(string: "https://picsum.photos/seed/sundae\(seed)/\(size.0 / 2)/\(size.1 / 2)")!)
        }
        let me = User(id: meID, username: "jon", name: "Jon Moore", bio: "Sundays only.", avatar: avatar(12), isPublic: false, timezone: tz)
        let friendSpecs: [(ID, String, String, String)] = [
            ("u_maya", "maya", "Maya Chen", "Farmers market regular."),
            ("u_theo", "theo", "Theo Park", "Bikes, bread, bad puns."),
            ("u_priya", "priya", "Priya Nair", "Always the one holding the camera."),
            ("u_jonah", "jonah", "Jonah Reyes", ""),
            ("u_sam", "sam", "Sam Okafor", "Sunset collector."),
            ("u_lena", "lena", "Lena Fischer", "New in town. Show me around."),
        ]
        let avatarIDs = [47, 59, 32, 68, 25, 16]
        // Sam's birthday falls in the current week, so the tag picker and the feed can show it.
        let midweek = clock.calendar.date(byAdding: .day, value: 2, to: clock.weekStart()) ?? clock.weekStart()
        let parts = clock.calendar.dateComponents([.month, .day], from: midweek)
        let samBirthday = String(format: "%02d-%02d", parts.month ?? 1, parts.day ?? 1)
        let friends = friendSpecs.enumerated().map { i, s in
            User(id: s.0, username: s.1, name: s.2, bio: s.3, avatar: avatar(avatarIDs[i]), isPublic: false, timezone: tz,
                 birthday: i == 4 ? samBirthday : (i == 2 ? "03-14" : nil), invitedByMe: i == 5 ? true : nil)
        }
        let riley = User(id: "u_riley", username: "riley", name: "Riley Brooks", bio: "", avatar: avatar(36), isPublic: false, timezone: tz)
        let noor = User(id: "u_noor", username: "noor", name: "Noor Haddad", bio: "Street photos, mostly.", avatar: avatar(44), isPublic: true, timezone: tz)
        let dev = User(id: "u_dev", username: "dev", name: "Dev Patel", bio: "", avatar: avatar(53), isPublic: false, timezone: tz)
        for u in [me] + friends + [riley, noor, dev] { users[u.id] = u }

        for f in friends {
            follows.append(Follow(followerID: me.id, followeeID: f.id, status: .accepted))
            follows.append(Follow(followerID: f.id, followeeID: me.id, status: .accepted))
        }
        for (a, b) in [(friends[0], friends[1]), (friends[1], friends[2]), (friends[0], friends[2]), (friends[3], friends[4]), (friends[4], friends[5])] {
            follows.append(Follow(followerID: a.id, followeeID: b.id, status: .accepted))
            follows.append(Follow(followerID: b.id, followeeID: a.id, status: .accepted))
        }
        follows.append(Follow(followerID: riley.id, followeeID: me.id, status: .requested))
        // Noor, public, followed without asking; the demo's new follower to follow back.
        follows.append(Follow(followerID: noor.id, followeeID: me.id, status: .accepted))
        follows.append(Follow(followerID: friends[0].id, followeeID: dev.id, status: .accepted))
        follows.append(Follow(followerID: friends[1].id, followeeID: noor.id, status: .accepted))

        let captions = [
            "Bikes, a very long lunch, and the first cold morning.",
            "Mostly rain. Found the good bakery though.",
            "Lena's first week here. We showed her the bad view and the good one.",
            "Market haul, a hike that was mostly uphill, Sam's birthday.",
            "Quiet one. Lots of soup.",
            "Three sunsets, one sunrise, zero regrets.",
            "The week the car broke down and we walked everywhere. Recommended.",
            "Theo made bread. It was bread-shaped.",
            "Cold water swim. Never again. (Next week.)",
            "Golden hour every single evening somehow.",
        ]
        let sizes = [(1600, 1200), (1200, 1600), (1600, 1600), (2048, 1536), (1536, 2048)]
        let starts = clock.recentWeekStarts(count: 10)
        let sundayNow = clock.isSunday()
        var seedCounter = 100

        for (w, start) in starts.enumerated() {
            if w == 0 && !sundayNow { continue }
            let sunday = clock.sundayStart(forWeekContaining: start)
            let locked: Date? = w == 0 ? nil : clock.weekEnd(containing: start)

            for (i, friend) in friends.enumerated() {
                if (w + i) % 4 == 3 { continue }
                if w == 0 && i >= 4 { continue }
                let dumpID = "d_\(friend.username)_\(w)"
                let count = 3 + (w + i * 2) % 6
                var photos: [Photo] = []
                for n in 0..<count {
                    seedCounter += 1
                    let size = sizes[(n + i + w) % sizes.count]
                    let photoID = "\(dumpID)_p\(n)"
                    var tags: [Tag] = []
                    if n == 0 {
                        let status: Tag.Status = w <= 1 ? .pending : .approved
                        tags.append(Tag(id: "t_\(photoID)_me", photoID: photoID, taggerID: friend.id, taggedUser: me,
                                        status: status, respondedAt: status == .approved ? sunday.addingTimeInterval(3600 * 5) : nil))
                    }
                    if n == 1 {
                        let other = friends[(i + 1) % friends.count]
                        tags.append(Tag(id: "t_\(photoID)_\(other.username)", photoID: photoID, taggerID: friend.id, taggedUser: other,
                                        status: .approved, respondedAt: sunday.addingTimeInterval(3600 * 6)))
                    }
                    // A few reactions on some photos, so the corner pill shows in the demo.
                    let reactors = n % 2 == 0 ? Array(friends.filter { $0.id != friend.id }.prefix((w + i + n) % 4)) : []
                    let reactions = reactors.enumerated().map { k, user in
                        PhotoReaction(emoji: PhotoReaction.choices[(i + n + k * 2) % PhotoReaction.choices.count], user: user)
                    }
                    // This week each friend's first photo moves: a Live Photo for every other friend, a
                    // clip for the rest, so their badges show and the swipe past each is tested. The
                    // demo has no movies to play, so the photo stays still.
                    let live = w == 0 && n == 0
                        ? PhotoVideo(source: .remote(Bundle.main.bundleURL.appending(path: "demo-motion.mp4")),
                                     seconds: i % 2 == 0 ? 2.5 : 8, isLive: i % 2 == 0)
                        : nil
                    photos.append(Photo(id: photoID, dumpID: dumpID, order: n, source: photo(seedCounter, size),
                                        width: size.0, height: size.1, altText: nil, tags: tags, reactions: reactions, video: live))
                }
                let likers = friends.filter { $0.id != friend.id }.prefix((w + i) % 4 + (w == 0 ? 0 : 1)).map { $0 }
                let createdAt = sunday.addingTimeInterval(3600 * 8 + Double(i) * 1500)
                dumps[dumpID] = Dump(id: dumpID, author: friend, weekStart: start, caption: captions[(w + i) % captions.count],
                                     createdAt: createdAt, lockedAt: locked, photos: photos, commentsEnabled: true,
                                     likedBy: likers, likedByMe: false, commentCount: 0,
                                     isAuthorsFirst: i == 5 && w == 0 ? true : nil)
                if (w + i) % 3 == 0 {
                    let commenter = friends[(i + 2) % friends.count]
                    let replier = friends[(i + 4) % friends.count]
                    let body = [
                        "The third one is my favorite. You can tell the light was about to go and nobody wanted to leave yet. Put that one on the fridge.",
                        "Ok that view. I had no idea that was twenty minutes from your place. We are doing this next Sunday and I am bringing the good coffee.",
                        "We need to go back when the trees have turned. Also I am fairly sure that is the same bench from Theo's week, which is a little funny.",
                        "The bread looked great actually, do not let anyone tell you otherwise. Save me a slice if there is a next time and I will bring the butter.",
                    ][(w + i) % 4]
                    let reply = [
                        "Seconded on the fridge. Also whoever took the one of the bikes, that is the best photo any of us has taken this year.",
                        "Count me in for next Sunday. I will bring the folding chairs so nobody has to sit on the wet grass again.",
                        "The bench is definitely the same bench. We should start a bench tag.",
                        "I was there and I can confirm the bread was great. The crust alone.",
                    ][(w + i) % 4]
                    comments[dumpID] = [
                        Comment(id: "c_\(dumpID)", dumpID: dumpID, author: commenter, body: body,
                                createdAt: createdAt.addingTimeInterval(5400), likeCount: (w + i) % 5 + 2),
                        Comment(id: "c_\(dumpID)_2", dumpID: dumpID, author: replier, body: reply,
                                createdAt: createdAt.addingTimeInterval(9000), likeCount: (w + i) % 3),
                    ]
                    dumps[dumpID]?.commentCount = 2
                }
            }

            // My own past weeks, with gaps so the profile shows honest empty rows.
            if w != 0 && ![3, 6, 8, 9].contains(w) {
                let dumpID = "d_me_\(w)"
                let count = 4 + w % 4
                let photos: [Photo] = (0..<count).map { n in
                    seedCounter += 1
                    let size = sizes[(n + w) % sizes.count]
                    let photoID = "\(dumpID)_p\(n)"
                    var tags: [Tag] = []
                    if n == 0 || n == 2 {
                        let f = friends[(n + w) % friends.count]
                        tags.append(Tag(id: "t_\(photoID)_\(f.username)", photoID: photoID, taggerID: me.id, taggedUser: f,
                                        status: .approved, respondedAt: sunday.addingTimeInterval(3600 * 7)))
                    }
                    return Photo(id: photoID, dumpID: dumpID, order: n, source: photo(seedCounter, size),
                                 width: size.0, height: size.1, altText: nil, tags: tags)
                }
                dumps[dumpID] = Dump(id: dumpID, author: me, weekStart: start, caption: captions[(w + 3) % captions.count],
                                     createdAt: sunday.addingTimeInterval(3600 * 10), lockedAt: locked, photos: photos,
                                     commentsEnabled: true, likedBy: Array(friends.prefix(2 + w % 3)), likedByMe: false, commentCount: 0)
            }
        }
        // A year ago this week, so Sunday can open on "A year ago today" and the year grid has a far end.
        if let yearAgo = clock.calendar.date(byAdding: .day, value: -364, to: clock.weekStart()) {
            let dumpID = "d_me_year"
            let photos: [Photo] = (0..<4).map { n in
                seedCounter += 1
                let size = sizes[n % sizes.count]
                return Photo(id: "\(dumpID)_p\(n)", dumpID: dumpID, order: n, source: photo(seedCounter, size),
                             width: size.0, height: size.1, altText: nil, tags: [])
            }
            let sunday = clock.sundayStart(forWeekContaining: yearAgo)
            dumps[dumpID] = Dump(id: dumpID, author: me, weekStart: yearAgo, caption: "A year ago: the long way home, on purpose.",
                                 createdAt: sunday.addingTimeInterval(3600 * 10), lockedAt: clock.weekEnd(containing: yearAgo),
                                 photos: photos, commentsEnabled: true, likedBy: Array(friends.prefix(3)), likedByMe: false, commentCount: 0)
        }
        return SeedData(users: users, follows: follows, dumps: dumps, comments: comments)
    }
}
