import SwiftUI
import UIKit

/// The screen people see most. One suggestion, large type, nowhere else to go.
/// It should look like a nice postcard, not an error state.
struct WeekdayView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.sideBars) private var sideBars
    @State private var showSettings = false
    @State private var showLocationConsent = false
    @State private var showWeek = false
    @State private var showSavedIntro = false
    /// True for a moment after Save, for the line that says what happens next.
    @State private var justSaved = false
    /// The screen's size: the place card leaves out its picture where there is no room, and a wide
    /// screen lying flat puts the place beside the words.
    @State private var height: CGFloat = 852
    @State private var width: CGFloat = 393

    /// A big screen wider than tall and lying flat: an iPhone Duo open on its side, an iPad on its
    /// side. Regular both ways, so never a phone turned sideways.
    private var isWide: Bool {
        horizontalSizeClass == .regular && verticalSizeClass == .regular && width > height + 120
    }

    private var store: WeekdayStore { model.weekday }
    private var nearby: LocalIdeasStore { model.localIdeas }
    private var written: WrittenIdeasStore { model.writtenIdeas }
    private var saved: SavedIdeasStore { model.savedIdeas }
    private var tagRequests: [TagRequest] { model.notifications.tagRequests }

    var body: some View {
        // The stack is what carries the Duo's side strip; everywhere else its bar stays hidden
        // and the page is as it was.
        // The chrome is declared inside the stack: a toolbar outside it has no bar to go to.
        NavigationStack {
            page.sideBarChrome { stripButtons }
        }
    }

    /// Your week and Settings, in the Duo's side strip under the clock. In the page's own top
    /// corners everywhere else (see `topBar`).
    @ViewBuilder
    private var stripButtons: some View {
        ChromeButton(glyph: Glyph.saved, title: weekLabel) { showWeek = true }
            .accessibilityIdentifier("your-week")
        ChromeButton(glyph: Glyph.settings, title: "Settings") { showSettings = true }
    }

    private var page: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                // The idea, then the buttons: below it upright, beside it on a phone turned on its
                // side, and on either side of the crease on an iPhone Duo held like a book or set
                // down like a laptop.
                FoldAwareLayout(primaryShare: 0.56) {
                    // Centered on the screen, and up to 640 wide: an iPhone Duo open is 669.
                    ZStack(alignment: .leading) {
                        suggestionBlock
                    }
                    .frame(maxWidth: isWide ? 812 : 640)
                    .frame(maxWidth: .infinity)
                    // Clipped so a shuffle slides in tidily, with room around it for the card's shadow.
                    .padding(20)
                    .clipped()
                    .padding(-20)
                } secondary: {
                    actions
                        .frame(maxWidth: Theme.actionsWidth)
                }
                .padding(.top, 12)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .padding(.top, 12)
            .centeredColumn(isWide ? 860 : Theme.columnWidth + 48)
            // Nothing here scrolls, so on an iPhone Duo closed the idea can take the whole width
            // of the screen, as Apple suggests for a surface like this: the words center on the
            // screen rather than on what is left of it beside the strip. The screen's two buttons
            // sit in that strip there, under the clock.
            .ignoresSafeArea(.container, edges: sideBars ? .horizontal : [])
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            height = size.height
            width = size.width
        }
        .goldenHour(calendar: model.clock.calendar)
        .birthdayPaper(calendar: model.clock.calendar)
        .task {
            store.load(clock: model.clock)
            await nearby.refresh(clock: model.clock)
        }
        .task {
            // Alongside the nearby ideas, never waiting on them: the model takes a few seconds a day.
            await written.refresh(clock: model.clock)
        }
        .task(id: model.phase) { await model.checkLateWeek() }
        .onChange(of: store.restUntil) { _, until in
            guard let until else { return }
            Task {
                try? await Task.sleep(for: .seconds(max(1, until.timeIntervalSinceNow)))
                store.endRest()
            }
        }
        .onChange(of: model.phase) { _, _ in store.load(clock: model.clock) }
        .onChange(of: nearby.ideas) { _, ideas in
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) {
                store.applyLocal(ideas, clock: model.clock)
            }
        }
        .onChange(of: written.ideas) { _, ideas in
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) {
                store.applyWritten(ideas, clock: model.clock)
            }
        }
        .onChange(of: nearby.isEnabled) { _, enabled in
            // Turned on from Settings, or here. The first look may show the iOS prompt.
            if enabled { Task { await nearby.refresh(clock: model.clock) } }
        }
        .onChange(of: scenePhase) { _, phase in
            // Coming back later in the day, maybe somewhere else.
            if phase == .active {
                Task { await nearby.refresh(clock: model.clock) }
                Task { await written.refresh(clock: model.clock) }
                Task { await model.checkLateWeek() }
            }
        }
        .onChange(of: store.current?.id) { _, _ in justSaved = false }
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView() }
                .presentationBackground(Theme.background)
        }
        .sheet(isPresented: $showLocationConsent) {
            LocationConsentSheet { nearby.enable() }
        }
        .sheet(isPresented: $showWeek) {
            YourWeekView()
        }
        .sheet(isPresented: Binding(get: { model.showsTagRequests }, set: { model.showsTagRequests = $0 })) {
            TagRequestsSheet()
                .environment(model)
        }
        .fullScreenCover(isPresented: Binding(get: { model.compose.isPresented && model.isSharingLate },
                                              set: { if !$0 { model.compose.dismiss() } }),
                         onDismiss: { model.finishedSharingLate() }) {
            ComposeFlow()
                .environment(model)
        }
        .sheet(isPresented: $showSavedIntro) {
            SavedIntroSheet {
                Task { await saved.findPhotos(clock: model.clock) }
            }
        }
    }

    // MARK: - Pieces

    /// The cherry in the middle; Your week up in the left corner and Settings in the right, out of
    /// its way. On the Duo's side strip those two move into the strip (`stripButtons`), and only
    /// the cherry stays.
    private var topBar: some View {
        ZStack(alignment: .top) {
            // Big enough to want to tap; smaller when a phone on its side has little height to spare.
            TiltingCherry(size: verticalSizeClass == .compact ? 64 : 96, image: model.pieceImage).wobbleOnTap()
                .padding(.top, 12)
                .frame(maxWidth: .infinity)

            if !sideBars {
                HStack {
                    IconButton(glyph: Glyph.saved, label: weekLabel, filled: true) { showWeek = true }
                        .overlay(alignment: .topTrailing) { savedBadge }
                        .accessibilityIdentifier("your-week")
                    Spacer()
                    IconButton(glyph: Glyph.settings, label: "Settings", filled: true) { showSettings = true }
                }
                .padding(.horizontal, -6)
            }
        }
        .foregroundStyle(.primary)
    }

    /// How many ideas are saved, on the Your week button.
    @ViewBuilder
    private var savedBadge: some View {
        let count = saved.ideas.count
        if count > 0 {
            Text("\(count)")
                .font(.caption2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .frame(minWidth: 18, minHeight: 18)
                .padding(.horizontal, count > 9 ? 3 : 0)
                .background(Color.accentColor, in: Capsule())
                .offset(x: 4, y: -2)
                .transition(.scale.combined(with: .opacity))
                .accessibilityHidden(true)
        }
    }

    private var weekLabel: String {
        switch saved.ideas.count {
        case 0: "Your week"
        case 1: "Your week, 1 saved idea"
        case let count: "Your week, \(count) saved ideas"
        }
    }

    @ViewBuilder
    private var suggestionBlock: some View {
        if let suggestion = store.current {
            Group {
                if isWide, let place = suggestion.place {
                    // A wide screen lying flat: the words on the left, the place on the right, with
                    // a bigger map and what Maps knows about it.
                    HStack(alignment: .center, spacing: 32) {
                        words(suggestion)
                        PlaceCard(place: place, distance: distanceLine(place), wide: true)
                            .frame(width: 340)
                            .transition(.opacity)
                    }
                } else {
                    // With a place card under them the words lead into it from the left. Without
                    // one, on a big screen (the Duo open, an iPad) they stand on their own,
                    // centered; on a phone-sized screen (the Duo closed, any iPhone) they stay
                    // left, where a short column reads best.
                    VStack(alignment: .leading, spacing: 18) {
                        words(suggestion, centered: suggestion.place == nil && horizontalSizeClass == .regular)
                        if let place = suggestion.place {
                            PlaceCard(place: place, distance: distanceLine(place),
                                      showsPicture: verticalSizeClass != .compact && height >= 740)
                                .padding(.top, 6)
                                .transition(.opacity)
                        }
                    }
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: store.isCurrentSaved)
            .id(suggestion.id)
            .transition(reduceMotion ? .opacity : .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .opacity
            ))
        } else {
            Text("Go enjoy your day.")
                .font(Theme.display(36))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
    }

    /// The day line, the idea and the why. They read as one; the card's buttons stay buttons of
    /// their own.
    private func words(_ suggestion: Suggestion, centered: Bool = false) -> some View {
        VStack(alignment: centered ? .center : .leading, spacing: 18) {
            HStack(spacing: 6) {
                if store.isCurrentSaved {
                    Icon(Glyph.saved, weight: .fill, size: 16)
                        .foregroundStyle(Color.accentColor)
                        .transition(.scale.combined(with: .opacity))
                }
                Text(store.isCurrentSaved ? "Saved for this week" : dayLine(nearby: suggestion.isNearby))
                    .textCase(.uppercase)
                    .tracking(0.8)
                    .contentTransition(.opacity)
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
            Text(suggestion.text)
                // The font's own tight leading sets the lines close, so a headline of two or
                // three lines reads as one, and still leaves room for a y or a comma to hang.
                .font(Theme.display(verticalSizeClass == .compact ? 28 : 36).leading(.tight))
                .minimumScaleFactor(0.6)
            Text(suggestion.reason)
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(centered ? .center : .leading)
        .accessibilityElement(children: .combine)
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
    }

    /// "8 min walk" close by, "32 mi" when it is worth the trip.
    private func distanceLine(_ place: Suggestion.Place) -> String? {
        if let minutes = place.walkMinutes { return "\(minutes) min walk" }
        if let meters = place.distanceMeters {
            return Measurement(value: meters, unit: UnitLength.meters)
                .formatted(.measurement(width: .abbreviated, usage: .road))
        }
        return nil
    }

    private var actions: some View {
        VStack(spacing: 14) {
            // Monday morning, for whoever missed Sunday.
            if model.lateWeekIsEmpty, model.lateWeekStart != nil {
                LateWeekNote { Task { await model.shareLateWeek() } }
                    .transition(.opacity)
            }
            // Tags from Sunday still waiting for a yes, answerable any day of the week.
            if !tagRequests.isEmpty {
                TagRequestsNote(requests: tagRequests) { model.showsTagRequests = true }
                    .transition(.opacity)
            }
            HStack(spacing: 12) {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) {
                        store.shuffle(clock: model.clock)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Icon(Glyph.shuffle, weight: .bold, size: 18)
                        Text("Shuffle")
                    }
                }
                .buttonStyle(.pill(.secondary, fullWidth: true))

                if store.isCurrentSaved {
                    // Saved already: this opens the week, where it can be taken off again.
                    Button {
                        showWeek = true
                    } label: {
                        HStack(spacing: 8) {
                            Icon(Glyph.saved, weight: .fill, size: 18)
                            Text("Saved")
                        }
                    }
                    .buttonStyle(.pill(.secondary, fullWidth: true))
                    .accessibilityHint("Opens your week")
                } else {
                    Button {
                        save()
                    } label: {
                        HStack(spacing: 8) {
                            Icon(Glyph.saved, weight: .bold, size: 18)
                            Text("Save")
                        }
                    }
                    .buttonStyle(.pill(.primary, fullWidth: true))
                    .disabled(!store.canSaveCurrent)
                }
            }
            Text(justSaved ? savedLine : countdown)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .contentTransition(.opacity)
            nearbyFooter
        }
        .animation(.default, value: nearby.status)
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: store.isCurrentSaved)
        .animation(.default, value: justSaved)
        .animation(.default, value: tagRequests.isEmpty)
    }

    /// Keeps the idea for the week. The first time, a drawer says where it went and what's next.
    private func save() {
        store.saveCurrent(clock: model.clock)
        justSaved = true
        if !saved.introShown {
            showSavedIntro = true
        } else {
            Task { await saved.findPhotos(clock: model.clock) }
        }
    }

    /// What happens to a saved idea, said once, just after saving it.
    private var savedLine: String {
        if store.current?.place != nil, PhotoFinder.isAuthorized {
            return "Photos you take there are added to it for you."
        }
        return "It's under the bookmark, top left."
    }

    /// One quiet line about ideas near you: the offer when it is off, the state when it is on.
    @ViewBuilder
    private var nearbyFooter: some View {
        switch nearby.status {
        case .off:
            Button {
                showLocationConsent = true
            } label: {
                HStack(spacing: 6) {
                    Icon(Glyph.pin, size: 15)
                    Text("Make today's idea local")
                }
            }
            .buttonStyle(.pill(.quiet, size: .small))
            .padding(.top, 2)
        case .waitingForPermission:
            footnote("iOS will ask about location the first time Sundae looks.")
        case .denied:
            VStack(spacing: 4) {
                footnote("Location is off for Sundae, so today's idea is one for anywhere.")
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Link("Open iOS Settings", destination: url)
                        .font(.footnote.weight(.medium))
                }
            }
        case .locating, .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Finding ideas near you")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .ready(let count):
            if count == 0 {
                footnote("Nothing nearby yet, so here's one for anywhere.")
            }
        case .offline:
            footnote("You're offline, so here's one for anywhere.")
        case .failed:
            footnote("We couldn't see what's near you today, so here's one for anywhere.")
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }

    // MARK: - Copy

    private func dayLine(nearby: Bool) -> String {
        let now = model.clock.now()
        let slot = Suggestion.TimeOfDay.current(for: now, calendar: model.clock.calendar)
        let day = model.clock.weekdayName(now)
        let line: String
        switch slot {
        case .morning: line = "An idea for \(day) morning"
        case .afternoon: line = "An idea for \(day) afternoon"
        case .evening: line = "An idea for \(day) evening"
        case .any: line = "An idea for \(day)"
        }
        return nearby ? "\(line), near you" : line
    }

    private var countdown: String {
        if store.isResting { return "Save comes back in a minute. So do you." }
        switch model.phase {
        case .sunday: return "It's Sundae."
        case .weekday(let days):
            switch days {
            case 1: return "Sundae is tomorrow. Charge your phone."
            case 2: return "2 days until Sundae. Make them count."
            case 4: return "4 days until Sundae. Halfway-ish."
            case 6: return "6 days until Sundae. No rush."
            default: return "\(days) days until Sundae"
            }
        }
    }
}
