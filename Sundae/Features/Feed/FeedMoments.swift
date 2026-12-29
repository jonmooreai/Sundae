import SwiftUI

/// The small cards that sometimes sit above the feed: a holiday's hello, a year ago today, and
/// the Sunday wrap after dark. Each shows once and goes away on its own.
struct FeedMoments: View {
    @Environment(AppModel.self) private var model
    let open: (Route) -> Void

    @State private var anniversary: Dump?
    @State private var dismissedAnniversary = false
    @State private var dismissedWrap = false
    @State private var dismissedHoliday: HolidaySunday?

    private var feed: FeedStore { model.feed }

    /// Friends who tagged each other this week, on Sunday.
    private var sharedMoments: [SharedMoment] {
        guard model.isSunday, feed.hasLoaded else { return [] }
        return Array(SharedMoment.find(in: feed.thisWeek(model.currentWeekStart), me: model.currentUser?.id).prefix(2))
    }

    var body: some View {
        let wrap = wrapSummary
        let holiday = holidayToday
        let together = sharedMoments
        if anniversary != nil && !dismissedAnniversary || wrap != nil || holiday != nil || !together.isEmpty {
            VStack(spacing: 12) {
                if let holiday {
                    HolidayCard(holiday: holiday) {
                        if model.holidayPreview == nil { MomentMemory.holidayShownWeekStart = model.currentWeekStart }
                        withAnimation { dismissedHoliday = holiday }
                    }
                }
                if let anniversary, !dismissedAnniversary {
                    AnniversaryCard(dump: anniversary, rangeLabel: model.clock.rangeLabel(weekStart: anniversary.weekStart)) {
                        open(.dump(anniversary.id))
                    } onDismiss: {
                        MomentMemory.anniversaryShownWeekStart = model.currentWeekStart
                        withAnimation { dismissedAnniversary = true }
                    }
                }
                ForEach(together) { moment in
                    SharedMomentCard(moment: moment, me: model.currentUser?.id) { shot in
                        open(.dump(shot.photo.dumpID, photo: shot.photo.id))
                    }
                    .transition(.opacity)
                }
                if let wrap {
                    SundayWrapCard(summary: wrap) {
                        MomentMemory.wrapShownWeekStart = model.currentWeekStart
                        withAnimation { dismissedWrap = true }
                    }
                }
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.top, 14)
            .task { await loadAnniversary() }
        } else {
            Color.clear.frame(height: 0).task { await loadAnniversary() }
        }
    }

    /// A holiday Sunday's hello, until it is waved away. An admin's preview skips the once-a-week memory.
    private var holidayToday: HolidaySunday? {
        guard let holiday = model.holidayToday, holiday != dismissedHoliday else { return nil }
        if model.holidayPreview == nil, MomentMemory.holidayShownWeekStart == model.currentWeekStart { return nil }
        return holiday
    }

    /// After eight on Sunday evening, once, with tomorrow's idea at the end.
    private var wrapSummary: WrapSummary? {
        guard model.isSunday, !dismissedWrap, feed.hasLoaded else { return nil }
        let now = model.clock.now()
        guard model.clock.calendar.component(.hour, from: now) >= 20 else { return nil }
        if let shown = MomentMemory.wrapShownWeekStart, shown == model.currentWeekStart { return nil }
        let tomorrow = model.clock.calendar.date(byAdding: .day, value: 1, to: now) ?? now
        return WrapSummary(thisWeek: feed.thisWeek(model.currentWeekStart), me: model.currentUser?.id,
                           tomorrowsIdea: model.suggestions.suggestion(forDay: tomorrow, calendar: model.clock.calendar)?.text)
    }

    /// Your own week from exactly a year ago, if there was one, on Sunday only.
    private func loadAnniversary() async {
        guard model.isSunday, anniversary == nil else { return }
        if let shown = MomentMemory.anniversaryShownWeekStart, shown == model.currentWeekStart { return }
        guard let yearAgo = model.clock.calendar.date(byAdding: .day, value: -364, to: model.currentWeekStart) else { return }
        anniversary = try? await model.api.myDump(weekStart: yearAgo)
    }
}

struct WrapSummary: Equatable {
    let friendsPosted: Int
    let taggedIn: Int
    let firstLiker: String?
    let posted: Bool
    let tomorrowsIdea: String?

    init(friendsPosted: Int, taggedIn: Int, firstLiker: String?, posted: Bool, tomorrowsIdea: String?) {
        self.friendsPosted = friendsPosted
        self.taggedIn = taggedIn
        self.firstLiker = firstLiker
        self.posted = posted
        self.tomorrowsIdea = tomorrowsIdea
    }

    /// From this week's posts only, never the earlier weeks the feed has loaded, and each friend
    /// once: the feed can hold a friend's week more than once (a photo they shared with you shows
    /// on your week too), and a count of posts would count them twice.
    init(thisWeek dumps: [Dump], me: ID?, tomorrowsIdea: String?) {
        var seen = Set<ID>()
        let friends = dumps.filter { $0.author.id != me && seen.insert($0.author.id).inserted }
        let mine = dumps.first { $0.author.id == me }
        let taggers = Set(dumps.filter { dump in dump.author.id != me && dump.taggedUsers.contains { $0.id == me } }.map(\.author.id))
        self.init(friendsPosted: friends.count,
                  taggedIn: taggers.count,
                  firstLiker: mine?.likedBy.first { $0.id != me }?.firstName,
                  posted: mine != nil,
                  tomorrowsIdea: tomorrowsIdea)
    }

    var lines: [String] {
        var lines: [String] = []
        switch friendsPosted {
        case 0: lines.append("A quiet Sundae. Nobody you follow posted.")
        case 1: lines.append("One friend posted their week.")
        default: lines.append("\(friendsPosted) friends posted their weeks.")
        }
        if taggedIn > 0 {
            // "One of them" only reads right when there were several.
            if friendsPosted == 1 { lines.append("You were in it.") }
            else { lines.append(taggedIn == 1 ? "You were in one of them." : "You were in \(taggedIn) of them.") }
        }
        if let firstLiker { lines.append("\(firstLiker) was first to like yours.") }
        if !posted { lines.append("Yours is still open until midnight.") }
        return lines
    }
}

/// "Happy Halloween Sunday." with the jack-o'-lantern, or the day's own hello and felt piece, once.
struct HolidayCard: View {
    let holiday: HolidaySunday
    let onDismiss: () -> Void

    /// The felt piece on top, so the words get the card's full width.
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                HolidayPiece(holiday: holiday, size: 52)
                    .modifier(RiseIn(delay: 0.1))
                Spacer(minLength: 0)
                IconButton(glyph: Glyph.close, label: "Dismiss", size: 18, action: onDismiss)
                    .padding(.trailing, -10)
                    .padding(.top, -8)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(holiday.greeting).font(Theme.display(22))
                Text(holiday.note)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 16)
    }
}

/// The end-of-Sunday card: warm, not a dashboard, and it ends with Monday.
struct SundayWrapCard: View {
    let summary: WrapSummary
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("That was Sundae.").font(Theme.display(24))
                Spacer()
                IconButton(glyph: Glyph.close, label: "Dismiss", size: 18, action: onDismiss)
                    .padding(.trailing, -10)
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(summary.lines.enumerated()), id: \.offset) { index, line in
                    Text(line).font(.subheadline).modifier(RiseIn(delay: 0.1 + Double(index) * 0.1))
                }
            }
            if let idea = summary.tomorrowsIdea {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Monday's idea").font(.caption.weight(.medium)).foregroundStyle(.secondary).textCase(.uppercase).tracking(0.6)
                    Text(idea).font(.subheadline.weight(.medium))
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 16)
    }
}

/// "A year ago today": your week from 52 Sundays back, before the feed.
struct AnniversaryCard: View {
    let dump: Dump
    let rangeLabel: String
    let onOpen: () -> Void
    let onDismiss: () -> Void
    /// The row's width, measured, so three squares fill it: a square sized from a fixed height ran
    /// over the title and the caption on a wide card (an iPhone Duo open).
    @State private var rowWidth: CGFloat = 0

    /// A third of the row, whatever the screen; one or two photos keep the same size.
    private var tile: CGFloat {
        guard rowWidth > 0 else { return 100 }
        return max(64, ((rowWidth - 16) / 3).rounded(.down))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("A year ago today").font(Theme.display(24))
                Spacer()
                IconButton(glyph: Glyph.close, label: "Dismiss", size: 18, action: onDismiss)
                    .padding(.trailing, -10)
            }
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    ForEach(dump.photos.sorted { $0.order < $1.order }.prefix(3)) { photo in
                        Color.clear
                            .frame(width: tile, height: tile)
                            .overlay { PhotoView(source: photo.source) }
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
            }
            .buttonStyle(.plain)
            Text(dump.caption.isEmpty ? rangeLabel : "\(rangeLabel). \(dump.caption)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 14)
    }
}
