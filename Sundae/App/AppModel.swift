import SwiftUI
import UIKit
import WidgetKit
import Observation

enum DayPhase: Equatable {
    case sunday
    case weekday(daysUntilSunday: Int)
}

/// Debug-only time travel so the Sunday screens can be worked on during the week.
enum DebugDay: String, CaseIterable, Identifiable {
    case real, sunday, weekday
    var id: String { rawValue }
    var label: String {
        switch self {
        case .real: "Real time"
        case .sunday: "Pretend it's Sundae"
        case .weekday: "Pretend it's Wednesday"
        }
    }
    var shortLabel: String {
        switch self {
        case .real: "Real time"
        case .sunday: "Sundae"
        case .weekday: "Wednesday"
        }
    }
}

enum Route: Hashable {
    /// A dump, opened on a particular photo when one is given.
    case dump(ID, photo: ID? = nil)
    case profile(ID)
    /// Someone's followers or the people they follow, from the counts on their profile.
    case people(userID: ID, username: String, list: PeopleList)
}

enum PeopleList: Hashable {
    case followers, following
}

@MainActor
@Observable
final class AppModel {
    let api: any SundaeAPI
    private let mock: MockSundaeAPI?
    private(set) var clock: SundayClock
    let suggestions: SuggestionCatalog
    let shared = SharedDefaults()

    private(set) var phase: DayPhase = .weekday(daysUntilSunday: 6)
    private(set) var currentUser: User? {
        // A saved "Pretend it's Sunday" only counts for demo data or an admin.
        didSet {
            if !canChangeDay, debugDay != .real { setDebugDay(.real) }
            if !canChangeDay {
                holidayPreview = nil
                birthdayWeekPreview = false
            }
            // Saved ideas belong to whoever saved them. Set on sign-in and on a restored session alike.
            if let id = currentUser?.id, id != oldValue?.id { savedIdeas.signedIn(userID: id) }
        }
    }
    private(set) var isRestoringSession = true
    /// Signed in, with onboarding's last steps (ideas near you, reminders, friends) still to go.
    /// RootView keeps onboarding up until they are done.
    private(set) var isFinishingOnboarding = false
    /// The admin walking through onboarding again, to see it as someone new would. Signing in
    /// and choosing a name are only shown; a follow on the last step is real. Never saved, so
    /// closing the app ends it.
    private(set) var isPreviewingOnboarding = false
    /// On the heart tab: requests waiting on you, and activity you have not looked at yet.
    var notificationBadge: Int { notifications.badge }
    /// The account's settings as the server last sent or accepted them. Nil until it has
    /// answered, so nothing is shown, saved or scheduled from a guess.
    private(set) var accountSettings: AccountSettings?
    private(set) var appearance: Appearance
    private(set) var debugDay: DebugDay
    /// An admin's look at a holiday's week and Sunday on any day, until set back. Never saved.
    var holidayPreview: HolidaySunday? {
        didSet { syncWidgetPiece() }
    }
    /// An admin's look at their birthday week, until switched off. Never saved.
    var birthdayWeekPreview = false {
        didSet { syncWidgetPiece() }
    }
    /// Set by a view that wants the shell to switch tabs (the profile's "Post your week" card).
    var requestedTab: SundayTab?
    /// The photos waiting for your yes, open over the weekday screen: from its note, or from a
    /// tapped tag notification on a day without the Notifications tab.
    var showsTagRequests = false
    /// From a tapped notification until Sundae next leaves the screen: the Sunday prompt stays
    /// out of the way of what was tapped.
    private(set) var openedFromNotification = false
    /// Goes up when the user removes a follower or follows or unfollows someone, so a profile
    /// already on screen shows the new counts.
    var followsChanged = 0

    let feed: FeedStore
    let compose: ComposeStore
    let notifications: NotificationsStore
    let weekday: WeekdayStore
    let savedIdeas: SavedIdeasStore
    let localIdeas: LocalIdeasStore
    /// This week's ideas from the phone's own model, where it has one.
    let writtenIdeas: WrittenIdeasStore
    let network = NetworkMonitor()

    /// True when running against the in-memory mock instead of a server.
    var isUsingMock: Bool { mock != nil }
    /// An admin on the live server (docs/SERVER.md): the server opens Sunday to them any day.
    var isAdmin: Bool { currentUser?.isAdmin == true }
    /// The only times the day can be moved: demo data, or an admin testing the real server.
    var canChangeDay: Bool { isUsingMock || isAdmin }

    private var boundaryTask: Task<Void, Never>?
    /// Says when the server refused to renew the session (HTTPClient), and the watch on it.
    private let sessionEnded: AsyncStream<Void>
    private var sessionWatch: Task<Void, Never>?
    /// While Sundae is on screen, a look at the heart every half minute (watchNotifications).
    private var notificationWatch: Task<Void, Never>?
    private var isSigningOut = false

    private enum Keys {
        static let pushRegistered = "push.registered"
        static let pushRegisteredAt = "push.registered.at"
        static let appearance = "appearance"
        static let debugDay = "debugDay"
        static let session = "session.token"
        static let cachedUser = "session.user"
        /// The account whose onboarding is not finished yet, so a relaunch carries on with it.
        static let finishingOnboarding = "onboarding.finishingFor"
    }

    var isSunday: Bool { phase == .sunday }
    /// The user's own birthday week, from the day and month kept on this phone, or an admin's preview.
    var isBirthdayWeek: Bool {
        _ = birthdayRevision
        return (canChangeDay && birthdayWeekPreview) || MomentMemory.isBirthdayWeek(startingOn: currentWeekStart, calendar: clock.calendar)
    }

    /// Goes up when the birthday kept on this phone changes, so the birthday sundae comes or goes
    /// at once, here and on the widget.
    private(set) var birthdayRevision = 0

    /// The user's own birthday, "MM-DD", kept on this phone only; nil takes it away.
    func setBirthday(_ monthDay: String?) {
        guard MomentMemory.birthdayMonthDay != monthDay else { return }
        MomentMemory.birthdayMonthDay = monthDay
        birthdayRevision += 1
        syncWidgetPiece()
    }
    /// What stands in the cherry's place today: the birthday sundae all your birthday week, a
    /// holiday's felt piece in its week, or the cherry. The widget wears the same one.
    var pieceImage: String {
        if isBirthdayWeek { return CherryMark.birthday }
        return (isSunday ? holidayToday : holidayThisWeek)?.image ?? "Cherry"
    }

    /// Hands the piece to the widget, and has the widget redrawn when it changed.
    func syncWidgetPiece() {
        if shared.setPiece(pieceImage, forWeekStarting: currentWeekStart) {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// The holiday this week dresses up as, for the weekday screen: the real one, or an admin's preview.
    var holidayThisWeek: HolidaySunday? {
        if canChangeDay, let holidayPreview { return holidayPreview }
        return HolidaySunday.during(weekStartingOn: currentWeekStart, calendar: clock.calendar)
    }
    /// The holiday this Sunday dresses up as, if any: the real one, or an admin's preview.
    var holidayToday: HolidaySunday? {
        guard isSunday else { return nil }
        if canChangeDay, let holidayPreview { return holidayPreview }
        return HolidaySunday.on(clock.now(), calendar: clock.calendar)
    }
    var isSignedIn: Bool { currentUser != nil }
    var currentWeekStart: Date { clock.weekStart() }

    /// On Monday morning before noon, the week that just ended: it can still be shared until noon.
    var lateWeekStart: Date? { clock.lateWeekStart() }
    /// Set while compose is sharing the week that just ended, rather than this one.
    private(set) var sharingLateWeek: Date?
    var isSharingLate: Bool { sharingLateWeek != nil }
    /// The week compose shares: this one, or on Monday morning the one that ended at midnight.
    var composeWeekStart: Date { sharingLateWeek ?? currentWeekStart }
    /// True on Monday morning when the week that just ended has nothing in it yet.
    private(set) var lateWeekIsEmpty = false

    /// Looks for a week shared last Sunday, during the Monday-morning hours it can still be shared.
    func checkLateWeek() async {
        guard let week = lateWeekStart, isSignedIn else { lateWeekIsEmpty = false; return }
        if shared.postedWeekStart == week { lateWeekIsEmpty = false; return }
        do {
            lateWeekIsEmpty = try await api.myDump(weekStart: week) == nil
        } catch {
            // Offline, or a server older than Monday mornings: no card, rather than one that can't post.
            lateWeekIsEmpty = false
        }
    }

    /// Opens compose for the week that just ended.
    func shareLateWeek() async {
        guard let week = lateWeekStart else { lateWeekIsEmpty = false; return }
        sharingLateWeek = week
        await compose.load(weekStart: week)
        compose.present(compose.hasPosted ? .arrange : .pick)
    }

    /// Compose closed after sharing late: back to this week.
    func finishedSharingLate() {
        sharingLateWeek = nil
        Task { await checkLateWeek() }
    }

    init() {
        let defaults = UserDefaults.standard
        // A UI test launch starts from nothing on the phone: no saved ideas, no idea shuffled to, no
        // moment shown. The simulator keeps every store in these defaults (SharedStore falls back to
        // them unsigned), and the arguments a test passes (-debugDay, -appearance) live in the
        // arguments domain, which this leaves alone.
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-uiTestSignedIn") || arguments.contains("-uiTestSignedOut"),
           let bundle = Bundle.main.bundleIdentifier {
            defaults.removePersistentDomain(forName: bundle)
        }
        let appearance = Appearance(rawValue: defaults.string(forKey: Keys.appearance) ?? "") ?? .system
        let debugDay = DebugDay(rawValue: defaults.string(forKey: Keys.debugDay) ?? "") ?? .real
        let clock = Self.makeClock(for: debugDay)
        let catalog = SuggestionCatalog.bundled()

        let api: any SundaeAPI
        let mock: MockSundaeAPI?
        let (sessionEnded, onSessionEnded) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        if let baseURL = APIConfiguration.baseURL {
            api = LiveSundaeAPI(client: HTTPClient(baseURL: baseURL, onSessionExpired: onSessionEnded))
            mock = nil
        } else {
            let m = MockSundaeAPI(clock: clock)
            api = m
            mock = m
        }

        self.appearance = appearance
        self.debugDay = debugDay
        self.clock = clock
        self.mock = mock
        self.api = api
        self.sessionEnded = sessionEnded
        self.suggestions = catalog
        self.feed = FeedStore(api: api)
        self.compose = ComposeStore(api: api)
        self.notifications = NotificationsStore(api: api)
        let savedIdeas = SavedIdeasStore()
        let weekday = WeekdayStore(api: api, catalog: catalog, saved: savedIdeas)
        savedIdeas.onFirstPhoto = { [weak weekday] suggestion, day in
            Task { await weekday?.recordDone(suggestion, on: day) }
        }
        self.savedIdeas = savedIdeas
        self.weekday = weekday
        // Ideas near you come from Apple Maps on the phone in every build: the friends and family
        // server has no ideas service (docs/SERVER.md), and this keeps location off it entirely.
        self.localIdeas = LocalIdeasStore(api: api, onDevice: true)
        self.writtenIdeas = WrittenIdeasStore(catalog: catalog)
    }

    // MARK: - This week's post

    /// My own post for this week, until it locks: it can still be changed.
    func canEdit(_ dump: Dump) -> Bool {
        dump.author.id == currentUser?.id && dump.weekStart == currentWeekStart && !dump.isLocked
    }

    /// Opens this week's post in the editor, on its photos.
    func editThisWeek() async {
        await compose.load(weekStart: currentWeekStart)
        compose.present(compose.hasPosted ? .arrange : .pick)
    }

    /// Deletes one of my posts. True once it is gone; it stays where it was if the server says no.
    @discardableResult
    func deletePost(_ dump: Dump) async -> Bool {
        do {
            try await api.deleteDump(id: dump.id)
        } catch {
            return false
        }
        feed.remove(dumpID: dump.id)
        compose.reset()
        return true
    }

    // MARK: - Lifecycle

    func start() async {
        // Before the Keychain is read and before any await, so a second window can't race it.
        clearSessionLeftByAnEarlierInstall()
        refreshPhase()
        watchForEndedSession()
        listenForPush()
        network.onChange = { [weak self] online in
            guard online else { return }
            Task { await self?.networkReturned() }
        }
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-uiTestSignedOut") {
            Keychain.delete(Keys.session)
            cacheUser(nil)
        }
        if arguments.contains("-uiTestSignedIn") {
            UserDefaults.standard.removeObject(forKey: "sundayPrompt.dismissedWeekStart")
        }
        if arguments.contains("-uiTestSignedIn"), isUsingMock {
            try? await createAccount(ticket: "mock-signup-ticket", username: "jon", name: "Jon")
            finishOnboarding()
            isRestoringSession = false
            return
        }
        if let token = Keychain.string(for: Keys.session) {
            do {
                if let user = try await api.restoreSession(token: token) {
                    isFinishingOnboarding = UserDefaults.standard.string(forKey: Keys.finishingOnboarding) == user.id
                    currentUser = user
                    cacheUser(user)
                    await didSignIn()
                } else {
                    Keychain.delete(Keys.session)
                    cacheUser(nil)
                }
            } catch {
                // Offline at launch. Trust the cached identity until the server can be reached.
                if let cached = cachedUser() {
                    isFinishingOnboarding = UserDefaults.standard.string(forKey: Keys.finishingOnboarding) == cached.id
                    currentUser = cached
                }
            }
        }
        isRestoringSession = false
    }

    /// The Keychain outlives a deleted app. On a fresh install, tokens found there belong to
    /// whoever used this phone before, so they are cleared and never sent, not even to sign out.
    private func clearSessionLeftByAnEarlierInstall() {
        // Before first unlock UserDefaults can read as empty; check on a later launch instead.
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        guard FreshInstall.check(.standard, evidence: [Keys.cachedUser, Keys.appearance]) else { return }
        TokenStore().clear()
        Keychain.delete(Keys.session)
    }

    /// When the network returns on Sunday, post anything compose queued while offline.
    private func networkReturned() async {
        guard isSignedIn else { return }
        // After an offline launch the settings the reminders follow are still to come.
        if accountSettings == nil, await loadAccountSettings() != nil { scheduleReminders() }
        if let dump = await compose.retryQueuedPost(currentWeekStart: currentWeekStart, isSunday: isSunday, lateWeekStart: lateWeekStart) {
            feed.insertOwn(dump)
            shared.postedWeekStart = dump.weekStart
            scheduleReminders()
        }
    }

    private func cacheUser(_ user: User?) {
        let defaults = UserDefaults.standard
        if let user, let data = try? JSONEncoder().encode(user) {
            defaults.set(data, forKey: Keys.cachedUser)
        } else {
            defaults.removeObject(forKey: Keys.cachedUser)
        }
    }

    private func cachedUser() -> User? {
        UserDefaults.standard.data(forKey: Keys.cachedUser).flatMap { try? JSONDecoder().decode(User.self, from: $0) }
    }

    /// Recomputes Sunday vs weekday and arms a wake-up at the next midnight boundary.
    func refreshPhase() {
        // A new week clears last week's saved ideas before any screen reads them.
        if isSignedIn { savedIdeas.startWeek(currentWeekStart) }
        let next: DayPhase = clock.isSunday() ? .sunday : .weekday(daysUntilSunday: clock.daysUntilSunday())
        if next != phase { WidgetCenter.shared.reloadAllTimelines() }
        phase = next
        syncWidgetPiece()
        boundaryTask?.cancel()
        let interval = max(1, clock.nextBoundary().timeIntervalSince(clock.now()))
        boundaryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled else { return }
            self?.refreshPhase()
        }
    }

    func becameActive() async {
        refreshPhase()
        if isSignedIn, accountSettings == nil { await loadAccountSettings() }
        // iOS can hand out a new token any time; the server hears of it on each open.
        registerForPush()
        watchNotifications()
        // A week posted early skips its last call; a new week brings the weekly one back.
        if isSignedIn { scheduleReminders() }
        // Photos taken at saved places since the last look, matched on the phone.
        if isSignedIn { await savedIdeas.findPhotos(clock: clock) }
        await refreshPendingCount()
    }

    /// Signs out here once the server has refused to renew this session (docs/API.md), whichever
    /// request found out. Started once, however many windows call `start()`.
    private func watchForEndedSession() {
        guard sessionWatch == nil else { return }
        let ended = sessionEnded
        sessionWatch = Task { [weak self] in
            for await _ in ended {
                await self?.sessionDidEnd()
            }
        }
    }

    private func sessionDidEnd() async {
        guard isSignedIn else { return }
        await signOut()
    }

    // MARK: - Session

    /// Someone coming back is signed in here, and nil comes back. `keepOnboarding` holds the
    /// remaining steps on screen for them. Someone new gets the ticket for `createAccount` instead.
    func signIn(_ method: SignInMethod, keepOnboarding: Bool) async throws -> String? {
        switch try await api.signIn(method) {
        case .signedIn(let session):
            await adopt(session, keepOnboarding: keepOnboarding)
            return nil
        case .newAccount(let ticket):
            return ticket
        }
    }

    /// The new account, with the username they chose. Onboarding stays up for its last steps.
    func createAccount(ticket: String, username: String, name: String?) async throws {
        let session = try await api.createAccount(ticket: ticket, username: username, name: name)
        await adopt(session, keepOnboarding: true)
    }

    func finishOnboarding() {
        isFinishingOnboarding = false
        isPreviewingOnboarding = false
        UserDefaults.standard.removeObject(forKey: Keys.finishingOnboarding)
    }

    /// Onboarding from the start, for the admin (or the demo), over an account that already exists.
    func previewOnboarding() {
        guard canChangeDay, isSignedIn else { return }
        isPreviewingOnboarding = true
        isFinishingOnboarding = true
    }

    private func adopt(_ session: Session, keepOnboarding: Bool) async {
        // Before the user is set, so RootView never flashes the app on its way.
        isFinishingOnboarding = keepOnboarding
        if keepOnboarding {
            UserDefaults.standard.set(session.user.id, forKey: Keys.finishingOnboarding)
        } else {
            UserDefaults.standard.removeObject(forKey: Keys.finishingOnboarding)
        }
        Keychain.set(session.token, for: Keys.session)
        currentUser = session.user
        cacheUser(session.user)
        localIdeas.signedIn(userID: session.user.id)
        MomentMemory.signedIn(userID: session.user.id)
        await didSignIn()
    }

    private func didSignIn() async {
        // Nil when the server can't be reached: Settings asks again when it opens.
        accountSettings = try? await api.accountSettings()
        await refreshPendingCount()
        // Scheduling shows nothing until iOS has a yes. That question is asked only with its reason
        // on screen: in onboarding, or when a reminder is switched on in Settings.
        scheduleReminders()
        registerForPush()
        watchNotifications()
    }

    /// Keeps the heart up to date while Sundae is open: a follow request, a tag or a comment shows
    /// within half a minute without leaving the app, even when no push arrives (notifications
    /// turned off, or a push that never came). A push that does arrive refreshes it at once.
    /// Stops in the background, where pushes and the next open take over.
    func watchNotifications() {
        notificationWatch?.cancel()
        guard isSignedIn else { return }
        notificationWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self, self.isSignedIn else { return }
                await self.refreshPendingCount()
            }
        }
    }

    /// Sundae left the screen: no looks until it is back.
    func wentToBackground() {
        notificationWatch?.cancel()
        notificationWatch = nil
        openedFromNotification = false
    }

    // MARK: - Push notifications

    /// Asks iOS for this phone's push token once notifications are allowed, and sends it to the
    /// server, so tags, comments, likes and follows reach this phone. Nothing happens before iOS
    /// has a yes, and the demo data has no server to tell.
    func registerForPush() {
        guard isSignedIn, !isUsingMock else { return }
        Task {
            let status = await NotificationScheduler.authorizationStatus()
            guard status == .authorized || status == .provisional || status == .ephemeral else { return }
            UIApplication.shared.registerForRemoteNotifications()
            if let token = PushTokens.shared.token { await registerDevice(token) }
        }
    }

    private func listenForPush() {
        PushTokens.shared.onToken = { [weak self] token in Task { await self?.registerDevice(token) } }
        // One arriving while Sundae is open: the heart's count moves with it.
        PushTokens.shared.onArrived = { [weak self] _ in Task { await self?.refreshPendingCount() } }
        PushTokens.shared.onOpen = { [weak self] info in self?.open(info) }
        if let waiting = PushTokens.shared.takePendingOpen() { open(waiting) }
    }

    /// A tapped notification lands on the Notifications tab, where every kind of it is listed,
    /// in front of the Sunday prompt. On a weekday, a tag waiting for your yes opens over the
    /// weekday screen, so it can be answered without waiting for Sunday.
    private func open(_ info: PushInfo) {
        openedFromNotification = true
        guard isSunday else {
            Task {
                await refreshPendingCount()
                if info.kind == "tag", !notifications.tagRequests.isEmpty { showsTagRequests = true }
            }
            return
        }
        // A friend's week, or the 6 pm roundup of everyone's: the feed, fresh.
        if info.kind == "friend_posted" || info.kind == "friends_roundup" {
            requestedTab = .feed
            Task { await feed.load(refresh: true) }
            return
        }
        requestedTab = .notifications
        Task { await refreshPendingCount() }
    }

    /// The token goes up once a day for each account and token: iOS gives the same one on every
    /// launch, and the server keeps the day it last heard.
    private func registerDevice(_ token: String) async {
        guard isSignedIn, !isUsingMock, let userID = currentUser?.id else { return }
        let stamp = "\(userID):\(token):\(PushEnvironment.current)"
        let defaults = UserDefaults.standard
        if defaults.string(forKey: Keys.pushRegistered) == stamp,
           let at = defaults.object(forKey: Keys.pushRegisteredAt) as? Date,
           at >= Calendar.current.startOfDay(for: Date()) { return }
        do {
            try await api.registerDevice(token: token, environment: PushEnvironment.current)
            defaults.set(stamp, forKey: Keys.pushRegistered)
            defaults.set(Date(), forKey: Keys.pushRegisteredAt)
        } catch {
            // Offline, or a server older than this. The next open tries again.
        }
    }

    func scheduleReminders() {
        // Until the server's settings are in, whatever iOS already has scheduled stays.
        guard let settings = accountSettings else { return }
        let posted = shared.postedWeekStart == currentWeekStart
        NotificationScheduler.scheduleSundayReminders(reminder: settings.notifySundayReminder,
                                                      lastCall: settings.notifyLastCall,
                                                      postedUntil: posted ? clock.weekEnd() : nil)
    }

    /// Signs every device out, this one last. False when the server could not be reached, in which
    /// case nothing changes, so nobody believes their other devices are out when they are not.
    func signOutEverywhere() async -> Bool {
        do {
            try await api.signOutEverywhere()
        } catch {
            return false
        }
        await signOut()
        return true
    }

    func signOut() async {
        // One at a time: an ended session can arrive while a sign-out is already on its way.
        guard !isSigningOut else { return }
        isSigningOut = true
        defer { isSigningOut = false }
        localIdeas.signedOut(userID: currentUser?.id)
        MomentMemory.signedOut(userID: currentUser?.id)
        savedIdeas.signedOut()
        NotificationScheduler.cancelAll()
        wentToBackground()
        finishOnboarding()
        UserDefaults.standard.removeObject(forKey: Keys.pushRegistered)
        // The server drops this phone's push token with the session.
        try? await api.signOut()
        Keychain.delete(Keys.session)
        cacheUser(nil)
        currentUser = nil
        accountSettings = nil
        compose.reset()
        feed.reset()
        notifications.forget()
    }

    /// Signs out only once the server has deleted the account. False when it couldn't, and then
    /// nothing changes here, so nobody believes their weeks are gone when they are not.
    func deleteAccount() async -> Bool {
        do {
            try await api.deleteAccount()
        } catch SundaeError.notAuthorized, SundaeError.sessionExpired {
            // The session is gone with the account: an earlier try got through and its reply was lost.
        } catch {
            return false
        }
        localIdeas.disable()
        await signOut()
        // Nothing of a deleted account waits on this phone for it to come back.
        MomentMemory.signedOut(userID: nil)
        savedIdeas.forgetAll()
        return true
    }

    func updateProfile(name: String, username: String, bio: String) async throws {
        let user = try await api.updateProfile(name: name, username: username, bio: bio)
        currentUser = user
        cacheUser(user)
        feed.replaceUser(user)
    }

    /// Re-encodes the picked image to a 600 px square on device, then sends only that.
    func updateAvatar(_ data: Data) async throws {
        guard let photo = await PhotoProcessor.processAvatarInBackground(data) else { throw SundaeError.invalidPhoto }
        let user = try await api.updateAvatar(photo)
        currentUser = user
        cacheUser(user)
        feed.replaceUser(user)
    }

    /// The account's settings, fresh from the server. Nil when it can't be reached.
    @discardableResult
    func loadAccountSettings() async -> AccountSettings? {
        guard let fresh = try? await api.accountSettings() else { return nil }
        accountSettings = fresh
        return fresh
    }

    /// Sends only the fields where `wanted` differs from `base`, the server's values as the caller
    /// last had them. The app's copy, and Public or Private on the profile, change only once the
    /// server has the change. False when it didn't get it.
    func saveAccountSettings(from base: AccountSettings, to wanted: AccountSettings) async -> Bool {
        let patch = AccountSettingsPatch(from: base, to: wanted)
        guard !patch.isEmpty else { return true }
        do {
            try await api.updateAccountSettings(patch)
        } catch {
            return false
        }
        accountSettings = patch.applied(to: accountSettings ?? wanted)
        if let isPublic = patch.isPublic, var user = currentUser {
            user.isPublic = isPublic
            currentUser = user
            cacheUser(user)
        }
        scheduleReminders()
        return true
    }

    /// Follow requests, tags waiting on you and new activity, for the heart's badge.
    func refreshPendingCount() async {
        guard isSignedIn else { return }
        await notifications.load()
        shared.pendingApprovalCount = notifications.tagRequests.count + notifications.followRequests.count
    }

    // MARK: - Preferences

    func setAppearance(_ value: Appearance) {
        appearance = value
        UserDefaults.standard.set(value.rawValue, forKey: Keys.appearance)
        applyAppearance()
    }

    /// Light, dark or the system's, on every window and every sheet open in it, so Settings,
    /// where it is changed, changes at once with everything under it. A sheet is given its own look
    /// when it opens, which the window's does not reach, so each one is set too. Only on a change:
    /// at launch the root's preference is enough, and the intro film's light one is left alone.
    ///
    /// Back to the system's: windows follow the phone again, but a sheet that is already open
    /// keeps the look it had unless told one, so open sheets are given the phone's look now.
    private func applyAppearance() {
        let style = appearance.interfaceStyle
        let phone: UIUserInterfaceStyle = systemColorScheme == .dark ? .dark : .light
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene else { continue }
            for window in scene.windows {
                window.overrideUserInterfaceStyle = style
                var controller = window.rootViewController
                var isRoot = true
                while let shown = controller {
                    shown.overrideUserInterfaceStyle = style == .unspecified && !isRoot ? phone : style
                    controller = shown.presentedViewController
                    isRoot = false
                }
            }
        }
    }

    /// The phone's own light or dark, whatever this app is set to: the screen's, which no
    /// setting in the app changes.
    var systemColorScheme: ColorScheme {
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
        return screen?.traitCollection.userInterfaceStyle == .dark ? .dark : .light
    }

    /// The look a sheet should ask for: the one chosen, or the phone's when set to follow it.
    /// A sheet asking for none keeps whatever look it had before.
    var sheetColorScheme: ColorScheme {
        appearance.colorScheme ?? systemColorScheme
    }

    func setDebugDay(_ value: DebugDay) {
        debugDay = value
        UserDefaults.standard.set(value.rawValue, forKey: Keys.debugDay)
        clock = Self.makeClock(for: value)
        let clock = clock
        Task {
            await mock?.setClock(clock)
            refreshPhase()
            compose.reset()
            feed.reset()
            notifications.reset()
            await refreshPendingCount()
        }
    }

    /// Real time, or real time shifted so that "now" lands on this week's Sunday at noon
    /// (or the following Wednesday at noon). Only the offset moves, so the clock keeps ticking.
    nonisolated private static func makeClock(for debug: DebugDay) -> SundayClock {
        let real = SundayClock()
        switch debug {
        case .real:
            return real
        case .sunday:
            if real.isSunday() { return real }
            let target = real.sundayStart(forWeekContaining: nil).addingTimeInterval(12 * 3600)
            let offset = target.timeIntervalSince(real.now())
            return SundayClock(now: { Date().addingTimeInterval(offset) })
        case .weekday:
            if !real.isSunday() { return real }
            let target = real.weekEnd(containing: nil).addingTimeInterval((2 * 24 + 12) * 3600)
            let offset = target.timeIntervalSince(real.now())
            return SundayClock(now: { Date().addingTimeInterval(offset) })
        }
    }
}
