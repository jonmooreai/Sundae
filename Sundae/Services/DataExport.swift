import Foundation

/// Everything someone has shared, as the server wrote it, with the photos that go with it.
/// Settings, Export my data turns it into one zip file (DataExporter).
struct DataExport: Sendable, Equatable {
    struct Week: Sendable, Equatable {
        /// YYYY-MM-DD, the Monday the week began.
        let weekStart: String
        let caption: String?
        let photos: [PhotoFile]
    }

    struct PhotoFile: Sendable, Equatable {
        /// Where it goes in the folder: photos/2026-10-19/01.jpg.
        let path: String
        /// Where to fetch it, or the picture itself when the phone already has it.
        let url: URL?
        var bytes: Data? = nil
        let caption: String?
        let altText: String?
        /// A clip, or a Live Photo's movement: photos/2026-10-19/01.mp4.
        var videoPath: String? = nil
        var videoURL: URL? = nil
        var isLive = false
    }

    /// One file to fetch into the folder.
    struct Download: Sendable, Equatable {
        let path: String
        let url: URL?
        var bytes: Data? = nil
    }

    /// The record itself, kept as data.json.
    let json: Data
    let username: String
    let weeks: [Week]

    var photos: [PhotoFile] { weeks.flatMap(\.photos) }

    /// Every photo, and every movie with one.
    var downloads: [Download] {
        photos.flatMap { photo -> [Download] in
            let picture = Download(path: photo.path, url: photo.url, bytes: photo.bytes)
            guard let videoPath = photo.videoPath else { return [picture] }
            return [picture, Download(path: videoPath, url: photo.videoURL)]
        }
    }

    private struct Record: Decodable {
        struct Account: Decodable { let username: String }
        struct Week: Decodable {
            let weekStart: String
            let caption: String?
            let photos: [Photo]
        }
        struct Photo: Decodable {
            let order: Int
            let url: URL?
            let caption: String?
            let altText: String?
            let videoUrl: URL?
            let live: Bool?
        }
        let account: Account
        let weeks: [Week]
    }

    /// From the server's record. `bytes` gives pictures the phone already has, by URL.
    static func decode(_ json: Data, bytes: [URL: Data] = [:]) throws -> DataExport {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let record = try decoder.decode(Record.self, from: json)
        let weeks = record.weeks.enumerated().map { index, week in
            let folder = safeDay(week.weekStart) ?? "week-\(index + 1)"
            let photos = week.photos.sorted { $0.order < $1.order }.enumerated().map { n, photo in
                let stem = "photos/\(folder)/\(String(format: "%02d", n + 1))"
                return PhotoFile(path: "\(stem).jpg", url: photo.url, bytes: photo.url.flatMap { bytes[$0] },
                                 caption: photo.caption, altText: photo.altText,
                                 videoPath: photo.videoUrl == nil ? nil : "\(stem).mp4", videoURL: photo.videoUrl,
                                 isLive: photo.live == true)
            }
            return Week(weekStart: folder, caption: week.caption, photos: photos)
        }
        return DataExport(json: json, username: record.account.username, weeks: weeks)
    }

    /// A day as YYYY-MM-DD, or nil for anything else, so a folder name can never climb out of
    /// the export.
    static func safeDay(_ text: String) -> String? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.map(\.count) == [4, 2, 2], parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else {
            return nil
        }
        return text
    }
}

/// Turns an export into one zip: data.json, a page to look through in any browser, and every
/// photo at the size it was shared.
struct DataExporter: Sendable {
    struct Archive: Sendable, Equatable {
        let zip: URL
        /// Photos that couldn't be fetched, even after a second try.
        let missing: Int
    }

    var fetch: @Sendable (URL) async throws -> Data = { url in
        // The demo's own movies are files on this phone.
        if url.isFileURL { return try Data(contentsOf: url) }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw SundaeError.notFound }
        return data
    }
    var directory: URL = FileManager.default.temporaryDirectory.appending(path: "Export", directoryHint: .isDirectory)
    /// Photos fetched at once.
    var parallel = 4

    /// "Sundae, Pat, 2026-12-22.zip"
    static func name(for username: String, on day: Date) -> String {
        let safe = String(username.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0) })
        return "Sundae, \(safe.isEmpty ? "you" : safe), \(DTO.weekString(day))"
    }

    func archive(_ export: DataExport, on day: Date, progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> Archive {
        let fm = FileManager.default
        let name = Self.name(for: export.username, on: day)
        try? fm.removeItem(at: directory)
        let folder = directory.appending(path: name, directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        try export.json.prettyJSON.write(to: folder.appending(path: "data.json"))
        try Data(Self.page(for: export, on: day).utf8).write(to: folder.appending(path: "Your weeks.html"))

        let files = export.downloads
        await progress(0, files.count)
        var done = 0
        var missing = 0
        await withTaskGroup(of: Bool.self) { group in
            var queue = files.makeIterator()
            for _ in 0..<max(parallel, 1) {
                if let file = queue.next() { group.addTask { await save(file, in: folder) } }
            }
            while let saved = await group.next() {
                done += 1
                if !saved { missing += 1 }
                await progress(done, files.count)
                if !Task.isCancelled, let file = queue.next() { group.addTask { await save(file, in: folder) } }
            }
        }
        try Task.checkCancellation()

        let zip = directory.appending(path: "\(name).zip")
        try Self.zip(folder, to: zip)
        try? fm.removeItem(at: folder)
        return Archive(zip: zip, missing: missing)
    }

    /// Everything made for an export, once it has been saved or shared.
    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// One file into its place, trying twice. False when it couldn't be had.
    private func save(_ file: DataExport.Download, in folder: URL) async -> Bool {
        let target = folder.appending(path: file.path)
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let bytes = file.bytes {
                try bytes.write(to: target)
                return true
            }
            guard let url = file.url else { return false }
            let data: Data
            do {
                data = try await fetch(url)
            } catch {
                if Task.isCancelled { return false }
                try await Task.sleep(for: .seconds(1))
                data = try await fetch(url)
            }
            try data.write(to: target)
            return true
        } catch {
            return false
        }
    }

    /// The folder as a zip, the way Files and Mail make one.
    private static func zip(_ folder: URL, to destination: URL) throws {
        var coordinated: NSError?
        var copied: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinated) { zipped in
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: zipped, to: destination)
            } catch {
                copied = error
            }
        }
        if let error = coordinated ?? copied { throw error }
    }

    /// A plain page of every week: its caption, then its photos with theirs.
    static func page(for export: DataExport, on day: Date) -> String {
        let when = day.formatted(date: .long, time: .omitted)
        var html = """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(export.username))'s weeks on Sundae</title>
        <style>
        :root { color-scheme: light dark; --bg: #FBF7EF; --text: #2B2A26; --muted: #7A7468; --card: #FFFFFF; }
        @media (prefers-color-scheme: dark) { :root { --bg: #1E1D1A; --text: #F2EEE6; --muted: #A9A294; --card: #2A2925; } }
        body { margin: 0; background: var(--bg); color: var(--text); font: 16px/1.5 -apple-system, system-ui, sans-serif; }
        main { max-width: 760px; margin: 0 auto; padding: 32px 16px 64px; }
        h1, h2 { font-family: ui-serif, Georgia, serif; font-weight: 600; }
        h1 { font-size: 32px; margin: 0 0 4px; }
        h2 { font-size: 22px; margin: 0 0 4px; }
        .lede, figcaption { color: var(--muted); }
        .lede { margin: 0 0 36px; }
        section { margin: 0 0 44px; }
        .caption { margin: 0 0 12px; white-space: pre-wrap; }
        .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(220px, 1fr)); gap: 10px; }
        figure { margin: 0; background: var(--card); border-radius: 14px; overflow: hidden; }
        img, video { display: block; width: 100%; height: auto; }
        figcaption { padding: 8px 12px 10px; font-size: 14px; white-space: pre-wrap; }
        </style>
        </head>
        <body>
        <main>
        <h1>Your weeks on Sundae</h1>
        <p class="lede">Everything you shared, as of \(escape(when)). The details, with comments and reactions, are in data.json.</p>

        """
        if export.weeks.isEmpty {
            html += "<p>No weeks shared yet. When you share one, it will be here.</p>\n"
        }
        for week in export.weeks {
            let title = DataExport.safeDay(week.weekStart).map { DTO.weekDate($0).formatted(date: .long, time: .omitted) } ?? week.weekStart
            html += "<section>\n<h2>Week of \(escape(title))</h2>\n"
            if let caption = week.caption, !caption.isEmpty {
                html += "<p class=\"caption\">\(escape(caption))</p>\n"
            }
            html += "<div class=\"grid\">\n"
            for photo in week.photos {
                if let video = photo.videoPath, !photo.isLive {
                    html += "<figure><video src=\"\(escape(video))\" poster=\"\(escape(photo.path))\" controls playsinline preload=\"none\"></video>"
                } else {
                    html += "<figure><img src=\"\(escape(photo.path))\" alt=\"\(escape(photo.altText ?? photo.caption ?? ""))\" loading=\"lazy\">"
                }
                if let caption = photo.caption, !caption.isEmpty {
                    html += "<figcaption>\(escape(caption))</figcaption>"
                }
                html += "</figure>\n"
            }
            html += "</div>\n</section>\n"
        }
        html += "</main>\n</body>\n</html>\n"
        return html
    }

    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(character)
            }
        }
        return out
    }
}

private extension Data {
    /// The same JSON, laid out to read.
    var prettyJSON: Data {
        guard let object = try? JSONSerialization.jsonObject(with: self),
              let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return self }
        return pretty
    }
}
