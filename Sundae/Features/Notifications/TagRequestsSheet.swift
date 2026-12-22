import SwiftUI

/// Photos you were tagged in, waiting for your yes. The same cards wherever they show: in
/// Notifications, and in the sheet that opens from the Sunday prompt, the feed and the weekday
/// screen, so a tag reaches you whether or not you post.
struct TagRequestList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Tag requests showing their "added to your week" moment before they leave.
    @State private var approved: Set<ID> = []

    private var store: NotificationsStore { model.notifications }

    var body: some View {
        VStack(spacing: 28) {
            ForEach(store.tagRequests) { request in
                TagRequestCard(request: request, isApproved: approved.contains(request.id)) { approve in
                    respond(to: request, approve: approve)
                }
                .transition(.asymmetric(insertion: .opacity, removal: .scale(scale: 0.94).combined(with: .opacity)))
            }
        }
    }

    /// Approve stamps the photo and shows the chip it will wear on your week, then the card
    /// folds away and the week it came from is in your feed. Decline just folds away.
    private func respond(to request: TagRequest, approve: Bool) {
        if approve {
            Haptics.success()
            withAnimation(reduceMotion ? nil : .bouncy(duration: 0.5)) { _ = approved.insert(request.id) }
        } else {
            Haptics.light()
        }
        Task {
            if approve, !reduceMotion {
                try? await Task.sleep(for: .milliseconds(1100))
            }
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.4)) { store.dismiss(request) }
            approved.remove(request.id)
            await store.submit(request, approve: approve)
            // The week it is from is in the feed now, and your profile shows the photo.
            if approve {
                await model.feed.load(refresh: true)
                model.followsChanged += 1
            }
        }
    }
}

/// Every photo waiting for your yes, over whatever you were looking at. Closes itself once the
/// last one is answered.
struct TagRequestsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Text("Tagged you")
                    .font(Theme.display(28))
                Spacer(minLength: 8)
                IconButton(glyph: Glyph.close, label: "Close", size: 22, filled: true) { dismiss() }
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.top, 20)
            .padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(TagRequestsNote.explanation)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Theme.pagePadding)
                    TagRequestList()
                }
                .padding(.bottom, 32)
                .centeredColumn()
            }
        }
        .background(Theme.background)
        .presentationBackground(Theme.background)
        .presentationDragIndicator(.visible)
        .task { await model.refreshPendingCount() }
        .onChange(of: model.notifications.tagRequests.isEmpty) { _, empty in
            if empty { dismiss() }
        }
    }
}

/// One quiet line saying who tagged you and in how many photos, with their faces. Tapping it
/// opens the photos. Shown only while something is waiting.
struct TagRequestsNote: View {
    let requests: [TagRequest]
    let open: () -> Void

    static let explanation = "Each one you approve joins that week on your profile, whether or not you posted."

    /// Who tagged you, newest first, once each.
    static func taggers(_ requests: [TagRequest]) -> [User] {
        var seen = Set<ID>()
        return requests.map(\.tagger).filter { seen.insert($0.id).inserted }
    }

    /// "Pat tagged you in a photo", "Pat and Sam tagged you in 3 photos",
    /// "Pat and 2 others tagged you in 5 photos".
    static func line(for requests: [TagRequest]) -> String {
        let people = taggers(requests)
        guard let first = people.first else { return "" }
        let who = switch people.count {
        case 1: first.firstName
        case 2: "\(first.firstName) and \(people[1].firstName)"
        default: "\(first.firstName) and \(people.count - 1) others"
        }
        let photos = requests.count == 1 ? "a photo" : "\(requests.count) photos"
        return "\(who) tagged you in \(photos)"
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                FacePile(users: Array(Self.taggers(requests).prefix(3)), size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(Self.line(for: requests))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Waiting for your yes")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Icon(Glyph.chevronRight, weight: .bold, size: 14)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 52)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the photos waiting for your yes")
        .accessibilityIdentifier("tag-requests-note")
    }
}

/// On Monday morning, for whoever missed Sunday: the week that just ended can still be shared
/// until noon.
struct LateWeekNote: View {
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                Icon(Glyph.photos, weight: .fill, size: 22)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Missed Sundae? Share last week")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("There's still time, until noon")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Icon(Glyph.chevronRight, weight: .bold, size: 14)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 52)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("late-week-note")
    }
}
