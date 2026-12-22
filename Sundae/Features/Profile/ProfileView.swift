import SwiftUI
import PhotosUI

/// The Profile tab: your own archive.
struct ProfileScreen: View {
    @Environment(AppModel.self) private var model
    /// Taps on the tab while it shows: back to your profile, then to its top.
    var reselects = 0
    @State private var path: [Route] = []
    @State private var scrollSignal = 0

    var body: some View {
        NavigationStack(path: $path) {
            if let id = model.currentUser?.id {
                ProfileView(userID: id, isRoot: true)
                    .environment(\.scrollToTop, scrollSignal)
                    .navigationDestination(for: Route.self) { RouteView(route: $0) }
                    .aboveBottomBar()
                    .swipeBackEnabled()
            }
        }
        .onChange(of: reselects) { _, _ in
            if path.isEmpty { scrollSignal += 1 } else { path.removeAll() }
        }
    }
}

/// Header, then a vertical list of weeks, newest first. Each week is a horizontal strip of
/// the user's own photos followed by approved tagged photos with a "from Maya" chip.
struct ProfileView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let userID: ID
    var isRoot = false

    @State private var profile: Profile?
    @State private var errorMessage: String?
    @State private var showSettings = false
    @State private var showEdit = false
    @State private var reporting = false
    @State private var confirmUnfollow = false
    @State private var confirmBlock: User?

    private var isOwn: Bool { userID == model.currentUser?.id }

    var body: some View {
        let items = profile.map { ProfileRowItem.build(from: $0.weeks, currentWeekStart: model.currentWeekStart) } ?? []
        let showsWeeks = profile.map { !isLocked($0) && !items.isEmpty } ?? false
        ScrollView {
            VStack(spacing: 20) {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ScreenHeader(title: profile?.user.username ?? "", showsBack: !isRoot) { chrome }
                    .id(ScrollTop.id)
                    if let profile {
                        ProfileHeader(profile: profile, onFollow: { Task { await toggleFollow() } }, onEdit: { showEdit = true })
                            .padding(.horizontal, Theme.pagePadding)
                        if showsWeeks { weekRows(items) }
                    } else if let errorMessage {
                        ErrorBanner(message: errorMessage).padding(.horizontal, Theme.pagePadding)
                    }
                }
                if let profile {
                    if isLocked(profile) {
                        EmptyState("Private account", glyph: Glyph.lock,
                                   message: profile.relationship == .requested
                                   ? "Your request is waiting on \(profile.user.firstName)."
                                   : "Follow \(profile.user.firstName) to see their weeks.")
                    } else if items.isEmpty {
                        EmptyState("Nothing here yet", glyph: Glyph.calendar,
                                   message: isOwn ? "Your weeks will stack up here." : "No weeks posted yet.")
                    }
                } else if errorMessage == nil {
                    LoadingState()
                }
            }
            .padding(.vertical, 12)
            .centeredColumn()
            // Loading or empty: the state sits in the middle of the space under the header.
            .fillsVisibleHeight(!showsWeeks && (profile != nil || errorMessage == nil))
        }
        .scrollsToTopOnTabTap()
        .background(Theme.background)
        .sideBarChrome { chrome }
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView() }
                .presentationBackground(Theme.background)
        }
        .sheet(isPresented: $showEdit, onDismiss: { Task { await load() } }) {
            if let user = profile?.user { EditProfileSheet(user: user) }
        }
        .sheet(isPresented: $reporting) {
            ReportSheet(target: .profile, targetID: userID)
        }
        .confirmationDialog(profile.map { PeopleListView.unfollowTitle($0.user) } ?? "Unfollow?",
                            isPresented: $confirmUnfollow, titleVisibility: .visible) {
            Button("Unfollow", role: .destructive) { Task { await setFollowing(false) } }
        } message: {
            Text(profile?.user.isPublic ?? true
                 ? "Their weeks leave your feed. You can follow again any time."
                 : "Their weeks leave your feed. Their account is private, so following again is a new request.")
        }
        .confirmsBlock($confirmBlock) { user in
            Task {
                try? await model.api.block(userID: user.id)
                await load()
            }
        }
        .task(id: userID) { await load() }
        .refreshable { await load() }
        // Someone removed, followed or unfollowed from a list opened here: the counts follow.
        .onChange(of: model.followsChanged) { _, _ in Task { await load() } }
    }

    /// Settings on your own profile, Report and Block on someone else's. In the header on a
    /// phone, on the side strip on an iPhone Duo.
    @ViewBuilder
    private var chrome: some View {
        if isOwn {
            ChromeButton(glyph: Glyph.settings, title: "Settings") { showSettings = true }
                .accessibilityIdentifier("profile-settings")
        } else if let profile {
            ChromeMenu {
                Button { reporting = true } label: { Label { Text("Report") } icon: { Glyph.flag.regular } }
                Button(role: .destructive) { confirmBlock = profile.user } label: {
                    Label { Text("Block \(profile.user.firstName)") } icon: { Glyph.block.regular }
                }
            }
        }
    }

    /// A private account you don't follow: its weeks stay hidden.
    private func isLocked(_ profile: Profile) -> Bool {
        (profile.relationship == .notFollowing || profile.relationship == .requested) && !profile.user.isPublic
    }

    private func weekRows(_ items: [ProfileRowItem]) -> some View {
        ForEach(items) { item in
            switch item {
            case .week(let week):
                WeekRow(week: week, isOwn: isOwn, isCurrent: week.weekStart == model.currentWeekStart,
                        onRemoveTagged: { tagged in
                            Task {
                                try? await model.api.removeTaggedPhoto(tagID: tagged.tag.id)
                                await load()
                            }
                        })
            case .gap(let count, let newest):
                Text(count == 1 ? "\(model.clock.rangeLabel(weekStart: newest)) was a quiet one" : "\(count) quiet weeks")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.vertical, 2)
            }
        }
    }

    private func load() async {
        do {
            profile = try await model.api.profile(userID: userID)
            errorMessage = nil
        } catch {
            if !error.isCancellation { errorMessage = error.localizedDescription }
        }
    }

    /// Follow follows (or asks, on a private account); a request is simply taken back; Following
    /// asks first, since following a private account again is a new request.
    private func toggleFollow() async {
        switch profile?.relationship {
        case .notFollowing: await setFollowing(true)
        case .requested: await setFollowing(false)
        case .following: confirmUnfollow = true
        case .me, .blocked, nil: break
        }
    }

    private func setFollowing(_ follow: Bool) async {
        do {
            if follow {
                profile?.relationship = try await model.api.follow(userID: userID)
                Haptics.light()
            } else {
                try await model.api.unfollow(userID: userID)
                profile?.relationship = .notFollowing
            }
            // This profile and yours reload with the new counts, and tagging knows who is a friend.
            model.followsChanged += 1
            Task { await model.compose.refreshTaggable() }
        } catch {
            if !error.isCancellation { errorMessage = error.localizedDescription }
        }
    }
}

/// Weeks interleaved with collapsed gaps. Consecutive empty weeks collapse into one line.
enum ProfileRowItem: Identifiable {
    case week(ProfileWeek)
    case gap(count: Int, newest: Date)

    var id: Date {
        switch self {
        case .week(let w): w.weekStart
        case .gap(_, let newest): newest
        }
    }

    static func build(from weeks: [ProfileWeek], currentWeekStart: Date) -> [ProfileRowItem] {
        var items: [ProfileRowItem] = []
        var pendingGap: (count: Int, newest: Date)?
        for week in weeks {
            let isCurrent = week.weekStart == currentWeekStart
            if week.isEmpty && !isCurrent {
                if let gap = pendingGap {
                    pendingGap = (gap.count + 1, gap.newest)
                } else {
                    pendingGap = (1, week.weekStart)
                }
            } else {
                if let gap = pendingGap {
                    items.append(.gap(count: gap.count, newest: gap.newest))
                    pendingGap = nil
                }
                items.append(.week(week))
            }
        }
        if let gap = pendingGap { items.append(.gap(count: gap.count, newest: gap.newest)) }
        return items
    }
}

struct ProfileHeader: View {
    let profile: Profile
    let onFollow: () -> Void
    let onEdit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 24) {
                AvatarView(user: profile.user, size: 86)
                VStack(alignment: .leading, spacing: 4) {
                    Text(profile.user.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    if let followers = profile.followerCount, let following = profile.followingCount {
                        // Sent to whoever can see the profile, like its weeks. Each opens its list.
                        HStack(spacing: 18) {
                            NavigationLink(value: Route.people(userID: profile.user.id, username: profile.user.username, list: .followers)) {
                                stat(followers, followers == 1 ? "follower" : "followers")
                            }
                            NavigationLink(value: Route.people(userID: profile.user.id, username: profile.user.username, list: .following)) {
                                stat(following, "following")
                            }
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text("Sundaes only")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            if !profile.user.bio.isEmpty {
                Text(profile.user.bio)
                    .font(.subheadline)
                    .lineLimit(2)
            }
            if profile.relationship == .me {
                Button("Edit profile", action: onEdit)
                    .buttonStyle(.pill(.secondary, size: .small, fullWidth: true))
            } else if profile.relationship == .notFollowing {
                Button("Follow", action: onFollow)
                    .buttonStyle(.pill(.primary, size: .small, fullWidth: true))
            } else {
                Button(profile.relationship == .requested ? "Requested" : "Following", action: onFollow)
                    .buttonStyle(.pill(.secondary, size: .small, fullWidth: true))
            }
        }
    }

    private func stat(_ count: Int, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text("\(count)").font(.subheadline.weight(.semibold))
            Text(label).font(.subheadline)
        }
        .lineLimit(1)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows the list")
    }
}

struct EditProfileSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let user: User
    @State private var name = ""
    @State private var username = ""
    @State private var bio = ""
    @State private var error: String?
    @State private var avatarItem: PhotosPickerItem?
    @State private var isUploadingAvatar = false
    /// "MM-DD", from this phone; saved with the rest when Save is tapped.
    @State private var birthday: String?
    @State private var choosingBirthday = false

    var body: some View {
        NavigationStack {
            SettingsScreen(title: "Edit profile") {
                VStack(spacing: 12) {
                    AvatarView(user: model.currentUser ?? user, size: 96)
                        .overlay {
                            if isUploadingAvatar {
                                ZStack {
                                    Color.black.opacity(0.35)
                                    ProgressView().tint(.white)
                                }
                                .clipShape(Circle())
                            }
                        }
                    PhotosPicker(selection: $avatarItem, matching: .images) {
                        Text("Change photo")
                    }
                    .buttonStyle(.pill(.secondary, size: .small))
                    .disabled(isUploadingAvatar)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 8)

                SettingsGroup(footer: error) {
                    SettingsFieldRow(label: "Name", text: $name, prompt: "Your name")
                    SettingsFieldRow(label: "Username", text: $username, prompt: "username")
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SettingsFieldRow(label: "Bio", text: $bio, prompt: "A line about you", multiline: true)
                }

                SettingsGroup(footer: "Just the day and month, kept on this phone for a little surprise on your birthday week. Nobody else sees it.") {
                    SettingsActionRow(title: "Birthday", value: MomentMemory.spoken(birthday) ?? "Add") { choosingBirthday = true }
                        .accessibilityIdentifier("birthday")
                }
            }
            .sheet(isPresented: $choosingBirthday) {
                BirthdaySheet(birthday: $birthday)
            }
            .onChange(of: avatarItem) { _, item in
                guard let item else { return }
                Task { await changeAvatar(item) }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.textButtonTint() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            do {
                                // On this phone, so it is kept even when the rest can't reach Sundae.
                                model.setBirthday(birthday)
                                try await model.updateProfile(name: name, username: username.lowercased(), bio: bio)
                                dismiss()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    }
                    .disabled(username.trimmingCharacters(in: .whitespaces).isEmpty)
                    .textButtonTint()
                }
            }
            .onAppear {
                name = user.name
                username = user.username
                bio = user.bio
                birthday = MomentMemory.birthdayMonthDay
            }
        }
    }

    /// The new photo goes up as soon as it is picked; the avatar above shows it the moment it lands.
    private func changeAvatar(_ item: PhotosPickerItem) async {
        isUploadingAvatar = true
        defer {
            isUploadingAvatar = false
            avatarItem = nil
        }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else { throw SundaeError.invalidPhoto }
            try await model.updateAvatar(data)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// The month and day of your birthday, on two wheels. No year: Sundae never keeps one.
struct BirthdaySheet: View {
    @Binding var birthday: String?
    @Environment(\.dismiss) private var dismiss
    @State private var month = 1
    @State private var day = 1

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                HStack(spacing: 0) {
                    Picker("Month", selection: $month) {
                        ForEach(1...12, id: \.self) { Text(MomentMemory.monthName($0)).tag($0) }
                    }
                    Picker("Day", selection: $day) {
                        ForEach(1...MomentMemory.daysIn(month: month), id: \.self) { Text("\($0)").tag($0) }
                    }
                    .frame(width: 90)
                }
                .pickerStyle(.wheel)
                if birthday != nil {
                    Button("Remove my birthday", role: .destructive) {
                        birthday = nil
                        dismiss()
                    }
                    .buttonStyle(.pill(.quiet, size: .small))
                }
            }
            .padding(.horizontal, Theme.pagePadding)
            .navigationTitle("Your birthday")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.textButtonTint() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        birthday = MomentMemory.monthDay(month: month, day: day)
                        dismiss()
                    }
                    .textButtonTint()
                }
            }
            .onChange(of: month) { _, newMonth in
                // April has no 31st: the wheel keeps to the month's last day.
                day = min(day, MomentMemory.daysIn(month: newMonth))
            }
            .onAppear {
                let current = MomentMemory.monthAndDay(birthday)
                month = current?.month ?? Calendar.current.component(.month, from: Date())
                day = current?.day ?? Calendar.current.component(.day, from: Date())
            }
        }
        .presentationDetents([.height(340)])
        .presentationBackground(Theme.background)
    }
}
