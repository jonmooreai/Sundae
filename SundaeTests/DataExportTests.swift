import Foundation
import Testing
@testable import Sundae

/// Settings, Export my data.
struct DataExportTests {
    private let record = """
    {"exported_at":"2026-12-20T12:00:00Z","account":{"username":"patdoe"},
     "weeks":[
       {"week_start":"2026-12-14","caption":"Snow & <soup>","photos":[
         {"order":1,"url":"https://example.com/b.jpg","caption":"Second","alt_text":null},
         {"order":0,"url":"https://example.com/a.jpg","caption":"First \\"one\\"","alt_text":"A bowl of soup"}]},
       {"week_start":"../../etc","caption":null,"photos":[{"order":0,"url":null,"caption":null,"alt_text":null}]}
     ]}
    """

    @Test func weeksAndPhotosGetTidyPlacesInTheFolder() throws {
        let export = try DataExport.decode(Data(record.utf8))
        #expect(export.username == "patdoe")
        #expect(export.weeks[0].photos.map(\.path) == ["photos/2026-12-14/01.jpg", "photos/2026-12-14/02.jpg"])
        #expect(export.weeks[0].photos[0].caption == "First \"one\"", "in their order, not the order sent")
        // A week that isn't a date never becomes a path out of the folder.
        #expect(export.weeks[1].photos[0].path == "photos/week-2/01.jpg")
        #expect(DataExport.safeDay("2026-12-14") == "2026-12-14")
        #expect(DataExport.safeDay("2026/12/14") == nil)
    }

    @Test func thePageShowsWordsAsWordsNeverAsMarkup() throws {
        let export = try DataExport.decode(Data(record.utf8))
        let page = DataExporter.page(for: export, on: Date(timeIntervalSince1970: 1_797_000_000))
        #expect(page.contains("Snow &amp; &lt;soup&gt;"))
        #expect(page.contains("First &quot;one&quot;"))
        #expect(page.contains("src=\"photos/2026-12-14/01.jpg\""))
        #expect(page.contains("alt=\"A bowl of soup\""))
        #expect(!page.contains("<soup>"))
        #expect(!page.contains("\u{2014}"))
        #expect(DataExporter.name(for: "pat/../doe", on: Date(timeIntervalSince1970: 1_797_000_000)).hasPrefix("Sundae, pat..doe, "))
    }

    @Test func theArchiveIsOneZipWithEveryPhotoItCouldGet() async throws {
        let export = try DataExport.decode(Data(record.utf8))
        let directory = FileManager.default.temporaryDirectory.appending(path: "ExportTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let exporter = DataExporter(fetch: { url in
            guard url.lastPathComponent == "a.jpg" else { throw SundaeError.offline }
            return Data([0xFF, 0xD8, 0xFF, 0xD9])
        }, directory: directory)
        let archive = try await exporter.archive(export, on: Date()) { _, _ in }
        // b.jpg failed twice, and the week with no address has nothing to fetch.
        #expect(archive.missing == 2)
        let zip = try Data(contentsOf: archive.zip)
        #expect(zip.prefix(2) == Data("PK".utf8))
        #expect(archive.zip.lastPathComponent.hasPrefix("Sundae, patdoe, "))
        exporter.cleanUp()
        #expect(!FileManager.default.fileExists(atPath: archive.zip.path))
    }

    @Test func theDemoExportsItsOwnWeeks() async throws {
        let api = MockSundaeAPI(clock: SundayClock(now: { Date(timeIntervalSince1970: 1_792_944_000) }, timeZone: TimeZone(identifier: "UTC")!))
        let me = try await api.createAccount(ticket: "mock-signup-ticket", username: "", name: nil).user
        let export = try await api.exportData()
        #expect(export.username == me.username)
        #expect(!export.weeks.isEmpty)
        #expect(export.weeks.allSatisfy { DataExport.safeDay($0.weekStart) != nil })
        let object = try JSONSerialization.jsonObject(with: export.json) as? [String: Any]
        #expect(object?["following"] is [String])
    }
}
