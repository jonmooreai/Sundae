import SwiftUI

/// Settings, Export my data: a zip of every week you shared, each photo at the size it was
/// shared with its caption, a page to look through, and the details in data.json.
struct ExportDataView: View {
    @Environment(AppModel.self) private var model
    @State private var stage: Stage = .ready
    @State private var progress = ExportProgress()
    @State private var work: Task<Void, Never>?
    private let exporter = DataExporter()

    enum Stage: Equatable {
        case ready
        case gathering
        case fetching
        case finished(DataExporter.Archive)
        case failed
    }

    var body: some View {
        SettingsScreen(title: "Export my data") {
            Text("A copy of everything you've shared, to keep wherever you like: every week, each photo and clip with its caption, the comments and reactions on them, and who you follow. It all comes in one zip file, with a page you can open in any browser.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            switch stage {
            case .ready:
                PrimaryButton(title: "Make my export") { start() }
                    .accessibilityIdentifier("export-start")
            case .gathering:
                working("Gathering your weeks", value: nil)
            case .fetching:
                let done = progress.done, total = progress.total
                working(total == 0 || done == total ? "Putting it together" : "Saving your photos, \(done) of \(total)",
                        value: total == 0 ? nil : Double(done) / Double(total))
            case .finished(let archive):
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Your export is ready").font(Theme.display(22))
                        Text(archive.missing == 0
                             ? "Save it to Files, or send it somewhere safe."
                             : "\(archive.missing == 1 ? "One photo" : "\(archive.missing) photos") couldn't be fetched just now, so the export has everything else. You can make another one later to try again.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ShareLink(item: archive.zip) {
                        Text("Save or share").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.pill(.primary, fullWidth: true))
                    .accessibilityIdentifier("export-share")
                }
                .transition(.opacity)
            case .failed:
                VStack(alignment: .leading, spacing: 14) {
                    Text("We couldn't finish your export. Check your connection and try again.")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    PrimaryButton(title: "Try again") { start() }
                }
            }

            Text("It's made on this phone and goes only where you send it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .animation(.snappy(duration: 0.25), value: stage)
        .onDisappear {
            work?.cancel()
            exporter.cleanUp()
        }
    }

    private func working(_ text: String, value: Double?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let value {
                ProgressView(value: value).tint(.primary)
            } else {
                ProgressView().frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .contentTransition(.numericText())
        }
        .accessibilityElement(children: .combine)
    }

    private func start() {
        stage = .gathering
        let api = model.api
        let exporter = exporter
        let progress = progress
        let today = Date()
        work = Task {
            do {
                let export = try await api.exportData()
                progress.done = 0
                progress.total = export.downloads.count
                stage = .fetching
                let archive = try await exporter.archive(export, on: today) { [progress] done, total in
                    progress.done = done
                    progress.total = total
                }
                stage = .finished(archive)
                Haptics.success()
            } catch {
                if !Task.isCancelled { stage = .failed }
            }
        }
    }
}

/// How far an export has got, for the bar.
@MainActor @Observable
final class ExportProgress {
    var done = 0
    var total = 0
}
