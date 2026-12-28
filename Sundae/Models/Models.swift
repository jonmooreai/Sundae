import Foundation

typealias ID = String

/// Where a photo's pixels come from. Remote URLs are short-lived signed URLs from the server.
/// `data` is a processed JPEG that has not been uploaded yet (or a mock photo).
/// `placeholder` draws a soft gradient and exists only for seed data and previews.
enum PhotoSource: Hashable, Codable, Sendable {
    case remote(URL)
    case data(Data)
    case placeholder(seed: Int)
}

struct User: Identifiable, Hashable, Codable, Sendable {
    var id: ID
    var username: String
    var name: String
    var bio: String
    var avatar: PhotoSource?
    var isPublic: Bool
    var timezone: String
    /// Usernames of people the viewer follows who follow this user. Search and suggestions only.
    var followedBy: [String]? = nil
    /// "MM-DD", shared with friends only when the user allows it. Never a year.
    var birthday: String? = nil
    /// True when this user joined from the viewer's invite link.
    var invitedByMe: Bool? = nil
    /// Only ever set on your own account, and only for admins (docs/SERVER.md).
    var isAdmin: Bool? = nil

    var displayName: String { name.isEmpty ? username : name }
    /// "@samdoe". Shown beside the name wherever someone asks for something, because a name
    /// can be copied and a username can't.
    var handle: String { "@\(username)" }
    /// "Bob Ewing • Followed by parker + 2", one line.
    var searchSubtitle: String {
        var parts: [String] = []
        if !name.isEmpty { parts.append(name) }
        if let followedBy, let first = followedBy.first {
            parts.append(followedBy.count > 1 ? "Followed by \(first) + \(followedBy.count - 1)" : "Followed by \(first)")
        }
        return parts.joined(separator: " \u{2022} ")
    }
    var firstName: String { displayName.split(separator: " ").first.map(String.init) ?? displayName }
    var initials: String {
        let parts = displayName.split(separator: " ").prefix(2)
        return parts.compactMap { $0.first.map(String.init) }.joined().uppercased()
    }
}

struct Tag: Identifiable, Hashable, Codable, Sendable {
    enum Status: String, Codable, Sendable { case pending, approved, declined, removed }
    var id: ID
    var photoID: ID
    var taggerID: ID
    var taggedUser: User
    var status: Status
    var respondedAt: Date?
    /// Shown here because the tagger posted this same picture and tagged this photo's author in
    /// theirs: their tag, on the author's own copy. Only for showing; never sent back as a tag.
    var shared: Bool? = nil

    var isShared: Bool { shared == true }
}

struct Photo: Identifiable, Hashable, Codable, Sendable {
    var id: ID
    var dumpID: ID
    var order: Int
    var source: PhotoSource
    var width: Int
    var height: Int
    var altText: String?
    /// A line or two under this photo. One idea's photos carry the same one.
    var caption: String? = nil
    var tags: [Tag]
    /// Whether the server has this photo's fingerprint. Nil from a server that does not say.
    var hasFingerprint: Bool? = nil
    /// The poster's phone found it was made with AI.
    var madeWithAI: Bool? = nil
    /// One a person, oldest first.
    var reactions: [PhotoReaction] = []
    /// A clip, or a Live Photo's movement; the photo is its first frame.
    var video: PhotoVideo? = nil

    /// What `userID` reacted with, if anything.
    func reaction(of userID: ID?) -> String? {
        reactions.first { $0.user.id == userID }?.emoji
    }

    var aspectRatio: CGFloat { height == 0 ? 1 : CGFloat(width) / CGFloat(height) }
    /// Tags that should be drawn: pending and approved. Declined and removed tags vanish everywhere.
    var visibleTags: [Tag] { tags.filter { $0.status == .pending || $0.status == .approved } }
}

/// The movement that goes with a photo: a clip of up to fifteen seconds, which plays on its own
/// without sound until tapped, or a Live Photo's few seconds, which play once as it comes into
/// view and again from its LIVE badge.
struct PhotoVideo: Hashable, Codable, Sendable {
    enum Source: Hashable, Codable, Sendable {
        case remote(URL)
        /// Made on this phone for a post not sent yet: a file in `PhotoVideo.draftFolder`, by
        /// name, since the app's folder moves between launches.
        case draft(String)
    }

    var source: Source
    var seconds: Double
    var isLive: Bool

    /// Clips a week can hold, the same as the server.
    static let maxClips = 3
    /// The longest clip, in seconds. A longer one keeps its first fifteen.
    static let maxClipSeconds: Double = 15
    /// A Live Photo moves for about three seconds; anything past this is left out.
    static let maxLiveSeconds: Double = 5

    var url: URL {
        switch source {
        case .remote(let url): url
        case .draft(let name): Self.draftFolder.appending(path: name)
        }
    }

    /// "0:12"
    var lengthLabel: String {
        let whole = max(Int(seconds.rounded()), 1)
        return "\(whole / 60):\(String(format: "%02d", whole % 60))"
    }

    /// Movies made for posts not sent yet. Kept until the post is sent or the draft is cleared.
    static var draftFolder: URL {
        URL.applicationSupportDirectory.appending(path: "DraftVideos", directoryHint: .isDirectory)
    }
}

/// One person's reaction to one photo.
struct PhotoReaction: Hashable, Codable, Sendable {
    var emoji: String
    var user: User

    /// The six a photo can have, the same as the server's.
    static let choices = ["❤️", "😂", "😮", "🥹", "🔥", "👏"]

    /// The different reactions on a photo, most given first, then in the order of `choices`.
    static func summary(_ reactions: [PhotoReaction]) -> [String] {
        var counts: [String: Int] = [:]
        for reaction in reactions { counts[reaction.emoji, default: 0] += 1 }
        return counts.keys.sorted { a, b in
            if counts[a] != counts[b] { return counts[a, default: 0] > counts[b, default: 0] }
            return (choices.firstIndex(of: a) ?? 99) < (choices.firstIndex(of: b) ?? 99)
        }
    }
}

extension Dump {
    /// This week with `user`'s reaction to one photo set to `emoji`, or taken off with nil.
    func reacting(photoID: ID, emoji: String?, as user: User) -> Dump {
        var dump = self
        guard let index = dump.photos.firstIndex(where: { $0.id == photoID }) else { return dump }
        dump.photos[index].reactions.removeAll { $0.user.id == user.id }
        if let emoji { dump.photos[index].reactions.append(PhotoReaction(emoji: emoji, user: user)) }
        return dump
    }

    /// This week with `photo` in place of its old copy.
    func replacing(_ photo: Photo) -> Dump {
        var dump = self
        if let index = dump.photos.firstIndex(where: { $0.id == photo.id }) { dump.photos[index] = photo }
        return dump
    }
}

struct Dump: Identifiable, Hashable, Codable, Sendable {
    var id: ID
    var author: User
    var weekStart: Date
    var caption: String
    var createdAt: Date
    var lockedAt: Date?
    var photos: [Photo]
    var commentsEnabled: Bool
    var likedBy: [User]
    var likedByMe: Bool
    var commentCount: Int
    /// True for the author's first week ever. Friends see a small card for it.
    var isAuthorsFirst: Bool? = nil
    /// Shared on the Monday morning after its Sunday, in the hours before noon.
    var postedLate = false

    var isLocked: Bool { lockedAt != nil }
    /// Everyone tagged anywhere in the dump, once each, for the "with Maya, Theo" line.
    var taggedUsers: [User] {
        var seen = Set<ID>()
        return photos.flatMap(\.visibleTags).map(\.taggedUser).filter { seen.insert($0.id).inserted }
    }
}

struct Comment: Identifiable, Hashable, Codable, Sendable {
    var id: ID
    var dumpID: ID
    var author: User
    var body: String
    var createdAt: Date
    var editedAt: Date?
    var likeCount: Int
    var likedByMe: Bool
    /// The comment this one answers. Replies are one level deep.
    var parentID: ID?

    init(id: ID, dumpID: ID, author: User, body: String, createdAt: Date,
         editedAt: Date? = nil, likeCount: Int = 0, likedByMe: Bool = false, parentID: ID? = nil) {
        self.id = id
        self.dumpID = dumpID
        self.author = author
        self.body = body
        self.createdAt = createdAt
        self.editedAt = editedAt
        self.likeCount = likeCount
        self.likedByMe = likedByMe
        self.parentID = parentID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(ID.self, forKey: .id)
        dumpID = try c.decode(ID.self, forKey: .dumpID)
        author = try c.decode(User.self, forKey: .author)
        body = try c.decode(String.self, forKey: .body)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        editedAt = try c.decodeIfPresent(Date.self, forKey: .editedAt)
        likeCount = try c.decodeIfPresent(Int.self, forKey: .likeCount) ?? 0
        likedByMe = try c.decodeIfPresent(Bool.self, forKey: .likedByMe) ?? false
        parentID = try c.decodeIfPresent(ID.self, forKey: .parentID)
    }
}

struct Follow: Hashable, Codable, Sendable {
    enum Status: String, Codable, Sendable { case requested, accepted }
    var followerID: ID
    var followeeID: ID
    var status: Status
}

enum Relationship: Hashable, Sendable {
    case me
    case following
    case requested
    case notFollowing
    case blocked
}

/// Someone in a followers or following list, with how the viewer stands with them.
struct ListedPerson: Identifiable, Hashable, Sendable {
    var user: User
    var relationship: Relationship
    /// They follow the viewer, so a Follow button says Follow back.
    var followsYou: Bool

    var id: ID { user.id }
}

/// A tag request as the tagged person sees it in Approvals.
struct TagRequest: Identifiable, Hashable, Sendable {
    var tag: Tag
    var photo: Photo
    var tagger: User
    var weekStart: Date
    var id: ID { tag.id }
}

/// Something that happened around you lately, for Notifications: a like, a comment, a new
/// follower. Each knows who did it, when, and what it was on.
struct ActivityItem: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable {
        /// On your week.
        case like, comment
        /// To your comment, or naming you, on someone else's week.
        case reply, mention
        case commentLike = "comment_like"
        /// Someone tagged you in a photo, once you have answered (a tag waiting for a yes is a
        /// tag request, at the top of Notifications).
        case tag
        /// A new follower who needed no yes.
        case follow
        /// Someone asked to follow you, and you said yes.
        case followRequest = "follow_request"
        /// Your request to follow someone, said yes to.
        case followAccepted = "follow_accepted"
        /// Someone you tagged said yes.
        case tagApproved = "tag_approved"
        /// A reaction on one of your photos.
        case reaction
    }

    var id: String
    var kind: Kind
    var actor: User
    var at: Date
    var dumpID: ID?
    var weekStart: Date?
    var photo: PhotoSource?
    var commentID: ID?
    var commentBody: String?
    /// How you stand with the actor, for the Follow back button on a new follower.
    var relationship: Relationship
    /// The reaction, for `.reaction`.
    var emoji: String? = nil
}

/// A photo that landed on someone's profile through an approved tag.
struct TaggedPhoto: Identifiable, Hashable, Sendable {
    var photo: Photo
    var from: User
    var tag: Tag
    var id: ID { tag.id }
}

struct ProfileWeek: Identifiable, Hashable, Sendable {
    var weekStart: Date
    var dump: Dump?
    var tagged: [TaggedPhoto]
    var id: Date { weekStart }
    var isEmpty: Bool { (dump?.photos.isEmpty ?? true) && tagged.isEmpty }
}

struct Profile: Hashable, Sendable {
    var user: User
    var relationship: Relationship
    var weeks: [ProfileWeek]
    /// Sent to whoever can see the profile, like its weeks; nil for anyone else. Each opens its list.
    var followerCount: Int?
    var followingCount: Int?
}

struct SuggestionDone: Hashable, Codable, Sendable {
    var suggestionID: String
    var doneOn: Date
}

/// A photo in the compose screen before it is posted.
struct DraftPhoto: Identifiable, Hashable, Codable, Sendable {
    var id: ID = UUID().uuidString
    var source: PhotoSource
    var width: Int
    var height: Int
    var taggedUsers: [User] = []
    var altText: String = ""
    var takenAt: Date?
    var caption: String = ""
    /// The photo as it was before the editor touched it, so it can be opened again from the
    /// start, changed, or put back. Nil for a photo never edited.
    var original: DraftOriginal? = nil
    /// What the editor did, to open it again where it was left.
    var edits: PhotoEdits? = nil
    /// The posted photo an edited one takes the place of, so its tags and their answers carry over.
    var replaces: ID? = nil
    /// The original file said it was made with AI. Friends see a quiet note on it.
    var madeWithAI: Bool = false
    /// A clip or a Live Photo's movement. Photos that move aren't edited.
    var video: PhotoVideo? = nil
    /// A Live Photo can go as a still instead: its movement stays on the phone.
    var keepsMotion = true

    /// The movement to post with it, if any.
    var postedVideo: PhotoVideo? { keepsMotion ? video : nil }
}

/// A photo's source and size before it was edited.
struct DraftOriginal: Hashable, Codable, Sendable {
    var source: PhotoSource
    var width: Int
    var height: Int
}

/// How a photo was changed in the editor. Applied in order: turned, then the light and color,
/// then cropped. Every value at zero (and the original shape) is the photo as it was.
struct PhotoEdits: Hashable, Codable, Sendable {
    enum Aspect: String, Codable, Sendable, CaseIterable {
        case original, square, portrait, landscape, wide

        var label: String {
            switch self {
            case .original: "Original"
            case .square: "Square"
            case .portrait: "4:5"
            case .landscape: "3:2"
            case .wide: "16:9"
            }
        }

        /// Width over height; nil keeps the photo's own.
        var ratio: CGFloat? {
            switch self {
            case .original: nil
            case .square: 1
            case .portrait: 4.0 / 5.0
            case .landscape: 3.0 / 2.0
            case .wide: 16.0 / 9.0
            }
        }
    }

    /// Quarter turns clockwise, 0 to 3.
    var quarterTurns = 0
    /// Fine turn after the quarter turns, in degrees, -15 to 15: right is clockwise. The photo
    /// grows just enough that no corner of the frame goes empty.
    var straighten: Double = 0
    var aspect: Aspect = .original
    /// 1 shows the whole of the chosen shape; more is closer in.
    var zoom: Double = 1
    /// Where the crop sits in the room it has to move, -1 to 1 each way: right and down are positive.
    var offsetX: Double = 0
    var offsetY: Double = 0
    /// Each -1 to 1, 0 untouched.
    var brightness: Double = 0
    var contrast: Double = 0
    var saturation: Double = 0
    var warmth: Double = 0

    var isUntouched: Bool { self == PhotoEdits() }

    static let straightenRange: ClosedRange<Double> = -15...15
}

extension PhotoEdits {
    /// Edits saved by a build with fewer of them still open: anything missing is untouched.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        quarterTurns = try c.decodeIfPresent(Int.self, forKey: .quarterTurns) ?? 0
        straighten = try c.decodeIfPresent(Double.self, forKey: .straighten) ?? 0
        aspect = try c.decodeIfPresent(Aspect.self, forKey: .aspect) ?? .original
        zoom = try c.decodeIfPresent(Double.self, forKey: .zoom) ?? 1
        offsetX = try c.decodeIfPresent(Double.self, forKey: .offsetX) ?? 0
        offsetY = try c.decodeIfPresent(Double.self, forKey: .offsetY) ?? 0
        brightness = try c.decodeIfPresent(Double.self, forKey: .brightness) ?? 0
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0
        warmth = try c.decodeIfPresent(Double.self, forKey: .warmth) ?? 0
    }
}

extension DraftPhoto {
    /// A draft saved before photos had captions or edits (a post waiting for the network) still opens.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(ID.self, forKey: .id)
        source = try container.decode(PhotoSource.self, forKey: .source)
        width = try container.decode(Int.self, forKey: .width)
        height = try container.decode(Int.self, forKey: .height)
        taggedUsers = try container.decodeIfPresent([User].self, forKey: .taggedUsers) ?? []
        altText = try container.decodeIfPresent(String.self, forKey: .altText) ?? ""
        takenAt = try container.decodeIfPresent(Date.self, forKey: .takenAt)
        caption = try container.decodeIfPresent(String.self, forKey: .caption) ?? ""
        original = try container.decodeIfPresent(DraftOriginal.self, forKey: .original)
        edits = try container.decodeIfPresent(PhotoEdits.self, forKey: .edits)
        replaces = try container.decodeIfPresent(ID.self, forKey: .replaces)
        madeWithAI = try container.decodeIfPresent(Bool.self, forKey: .madeWithAI) ?? false
        video = try container.decodeIfPresent(PhotoVideo.self, forKey: .video)
        keepsMotion = try container.decodeIfPresent(Bool.self, forKey: .keepsMotion) ?? true
    }
}

struct DumpDraft: Hashable, Codable, Sendable {
    static let maxPhotos = 15
    static let maxTagsPerPhoto = 10
    static let maxCaptionLength = 300
    static let maxPhotoCaptionLength = 200

    var photos: [DraftPhoto] = []
    var caption: String = ""
    var commentsEnabled: Bool = true

    var isEmpty: Bool { photos.isEmpty }
    var canAddMore: Bool { photos.count < Self.maxPhotos }
    var remainingSlots: Int { max(0, Self.maxPhotos - photos.count) }
    /// Clips in the week; Live Photos don't count.
    var clipCount: Int { photos.filter { $0.postedVideo?.isLive == false }.count }

    /// Movies made on this phone that this draft still needs.
    var draftVideoNames: Set<String> {
        Set(photos.compactMap { photo in
            guard case .draft(let name) = photo.video?.source else { return nil }
            return name
        })
    }
    var canAddClip: Bool { clipCount < PhotoVideo.maxClips && canAddMore }
}

struct Report: Hashable, Codable, Sendable {
    enum Target: String, Codable, Sendable { case photo, dump, comment, profile }
    enum Reason: String, Codable, Sendable, CaseIterable, Identifiable {
        case nudity, harassment, violence, spam, underage, other
        var id: String { rawValue }
        var label: String {
            switch self {
            case .nudity: "Nudity or sexual content"
            case .harassment: "Harassment or bullying"
            case .violence: "Violence or dangerous acts"
            case .spam: "Spam or scam"
            case .underage: "Someone under 16"
            case .other: "Something else"
            }
        }
    }
    var target: Target
    var targetID: ID
    var reason: Reason
    var note: String
}

/// Account-level settings that live on the server and follow the account across devices.
struct AccountSettings: Hashable, Codable, Sendable {
    var isPublic = false
    var autoApproveUserIDs: [ID] = []
    var commentsEnabled = true
    var hideChallenges = false
    var notifySundayReminder = true
    var notifyLastCall = true
    var notifyTags = true
    var notifyFollowRequests = true
    var notifyLikesAndComments = true
    var notifyTagApproved = false
    /// The first friend to share on Sunday, and a roundup of everyone at 6 pm.
    var notifyFriendsPosted = true

    /// The switches that need iOS's permission to show anything.
    private var notificationSwitches: [Bool] {
        [notifySundayReminder, notifyLastCall, notifyTags, notifyFollowRequests, notifyLikesAndComments, notifyTagApproved,
         notifyFriendsPosted]
    }

    var wantsAnyNotification: Bool { notificationSwitches.contains(true) }

    /// True when a notification switch is on here that was off in `old`: the moment to ask iOS,
    /// if it has never been asked.
    func turnedOnANotification(since old: AccountSettings) -> Bool {
        zip(notificationSwitches, old.notificationSwitches).contains { now, before in now && !before }
    }

    /// Auto-approved people who are not among `taggable`, the people who can tag you now: neither
    /// of you follows the other any more. Their old yes would count again if one of you followed.
    func autoApprovedIDs(notIn taggable: [User]) -> [ID] {
        let current = Set(taggable.map(\.id))
        return autoApproveUserIDs.filter { !current.contains($0) }
    }
}

/// Only the account settings that changed. Saving sends just these, so a copy of the settings
/// that went stale on another device or window can't undo what was saved there since.
struct AccountSettingsPatch: Hashable, Sendable {
    var isPublic: Bool?
    var autoApproveUserIDs: [ID]?
    var commentsEnabled: Bool?
    var hideChallenges: Bool?
    var notifySundayReminder: Bool?
    var notifyLastCall: Bool?
    var notifyTags: Bool?
    var notifyFollowRequests: Bool?
    var notifyLikesAndComments: Bool?
    var notifyTagApproved: Bool?
    var notifyFriendsPosted: Bool?

    init() {}

    /// The fields where `new` differs from `old`, with their new values.
    init(from old: AccountSettings, to new: AccountSettings) {
        if new.isPublic != old.isPublic { isPublic = new.isPublic }
        if new.autoApproveUserIDs != old.autoApproveUserIDs { autoApproveUserIDs = new.autoApproveUserIDs }
        if new.commentsEnabled != old.commentsEnabled { commentsEnabled = new.commentsEnabled }
        if new.hideChallenges != old.hideChallenges { hideChallenges = new.hideChallenges }
        if new.notifySundayReminder != old.notifySundayReminder { notifySundayReminder = new.notifySundayReminder }
        if new.notifyLastCall != old.notifyLastCall { notifyLastCall = new.notifyLastCall }
        if new.notifyTags != old.notifyTags { notifyTags = new.notifyTags }
        if new.notifyFollowRequests != old.notifyFollowRequests { notifyFollowRequests = new.notifyFollowRequests }
        if new.notifyLikesAndComments != old.notifyLikesAndComments { notifyLikesAndComments = new.notifyLikesAndComments }
        if new.notifyTagApproved != old.notifyTagApproved { notifyTagApproved = new.notifyTagApproved }
        if new.notifyFriendsPosted != old.notifyFriendsPosted { notifyFriendsPosted = new.notifyFriendsPosted }
    }

    var isEmpty: Bool { self == AccountSettingsPatch() }

    /// `settings` with these fields changed and every other field left as it was.
    func applied(to settings: AccountSettings) -> AccountSettings {
        var result = settings
        if let isPublic { result.isPublic = isPublic }
        if let autoApproveUserIDs { result.autoApproveUserIDs = autoApproveUserIDs }
        if let commentsEnabled { result.commentsEnabled = commentsEnabled }
        if let hideChallenges { result.hideChallenges = hideChallenges }
        if let notifySundayReminder { result.notifySundayReminder = notifySundayReminder }
        if let notifyLastCall { result.notifyLastCall = notifyLastCall }
        if let notifyTags { result.notifyTags = notifyTags }
        if let notifyFollowRequests { result.notifyFollowRequests = notifyFollowRequests }
        if let notifyLikesAndComments { result.notifyLikesAndComments = notifyLikesAndComments }
        if let notifyTagApproved { result.notifyTagApproved = notifyTagApproved }
        if let notifyFriendsPosted { result.notifyFriendsPosted = notifyFriendsPosted }
        return result
    }
}

struct Session: Hashable, Codable, Sendable {
    var token: String
    var user: User
}

enum SignInOutcome: Hashable, Sendable {
    /// An account already exists for this sign-in: everything set up before comes back.
    case signedIn(Session)
    /// Nobody has signed in this way before. The ticket creates their account, once.
    case newAccount(ticket: String)
}

enum SignInMethod: Hashable, Sendable {
    /// `nonce` is the one whose SHA-256 Apple signed into the token (AppleNonce).
    case apple(identityToken: String, fullName: String?, nonce: String)
    case phone(number: String, code: String)
    case demo
}

enum SundaeError: LocalizedError, Equatable {
    case sundayClosed
    case dumpLocked
    case tooManyPhotos
    case tooManyClips
    case tooManyTags
    case captionTooLong
    case notAuthorized
    case notFound
    case offline
    case invalidCode
    case invalidPhoto
    case usernameTaken
    case invalidUsername
    case signupsClosed
    case signInAgain
    /// The server refused to renew the session: it was revoked, ran out or was used elsewhere.
    case sessionExpired

    var errorDescription: String? {
        switch self {
        case .sundayClosed: "The feed opens on Sundae. See you then."
        case .dumpLocked: "Sundae has wrapped up, so this week is all set."
        case .invalidPhoto: "We couldn't open that photo. Want to try another?"
        case .tooManyPhotos: "A week holds up to \(DumpDraft.maxPhotos) photos. Pick your favorites."
        case .tooManyClips: "A week holds up to three clips. Pick the ones you love most."
        case .tooManyTags: "You can tag up to \(DumpDraft.maxTagsPerPhoto) people per photo."
        case .captionTooLong: "Captions fit up to \(DumpDraft.maxCaptionLength) characters."
        case .notAuthorized: "Sorry, that isn't something you can do here."
        case .notFound: "That's no longer here."
        case .offline: "You're offline. Your draft is safe with us."
        case .invalidCode: "That code didn't work. Want to try again?"
        case .usernameTaken: "Someone already has that username. Try another?"
        case .invalidUsername: "Usernames are 2 to 24 letters, numbers, dots or underscores."
        case .signupsClosed: "Sundae is invite only right now. Ask the person who invited you."
        case .signInAgain: "That took a while. Sign in with Apple once more to carry on."
        case .sessionExpired: "You've been signed out. Sign in again to carry on."
        }
    }
}

extension Error {
    /// A request given up because the screen that asked for it moved on: not something to show.
    var isCancellation: Bool {
        if self is CancellationError { return true }
        if let url = self as? URLError, url.code == .cancelled { return true }
        return false
    }
}
