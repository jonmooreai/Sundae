import AVFoundation
import CoreTransferable
import Photos
import UIKit
import UniformTypeIdentifiers

/// Clips and Live Photos made ready to post: small MP4s (960 by 540 at most) with nothing in
/// them about where they were filmed, and the first frame, full size, as the photo.
enum VideoProcessor {
    struct Made: Sendable {
        let poster: ProcessedPhoto
        let video: PhotoVideo
    }

    /// A clip from the library: its first fifteen seconds, as edited in Photos.
    static func clip(assetID: String) async -> Made? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject,
              asset.mediaType == .video,
              let original = await original(of: asset, types: [.fullSizeVideo, .video]) else { return nil }
        defer { try? FileManager.default.removeItem(at: original) }
        return await clip(at: original)
    }

    /// A clip from a file, as the Photos picker hands one over.
    static func clip(at url: URL) async -> Made? {
        guard let poster = await poster(of: url),
              let video = await export(url, longest: PhotoVideo.maxClipSeconds, live: false) else { return nil }
        return Made(poster: poster, video: video)
    }

    /// A Live Photo's few seconds of movement, for a photo whose picture is made the usual way.
    static func liveMotion(assetID: String) async -> PhotoVideo? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject,
              asset.mediaSubtypes.contains(.photoLive),
              let original = await original(of: asset, types: [.fullSizePairedVideo, .pairedVideo]) else { return nil }
        defer { try? FileManager.default.removeItem(at: original) }
        return await export(original, longest: PhotoVideo.maxLiveSeconds, live: true)
    }

    /// Takes away a draft's movies once nothing needs them: after a post, or a draft let go.
    static func clearDrafts(keeping names: Set<String> = []) {
        let folder = PhotoVideo.draftFolder
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for file in files where !names.contains(file) {
            try? FileManager.default.removeItem(at: folder.appending(path: file))
        }
    }

    // MARK: - Steps

    /// The movie as Photos keeps it, copied to a file of its own.
    private static func original(of asset: PHAsset, types: [PHAssetResourceType]) async -> URL? {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = types.lazy.compactMap({ type in resources.first { $0.type == type } }).first else { return nil }
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mov")
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                continuation.resume(returning: error == nil ? url : nil)
            }
        }
    }

    /// Small enough to send quickly, H.264 so every phone plays it, the start kept up to
    /// `longest` seconds, and only the details safe to share.
    private static func export(_ input: URL, longest: Double, live: Bool) async -> PhotoVideo? {
        let asset = AVURLAsset(url: input)
        guard let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0,
              let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset960x540) else { return nil }
        let length = min(duration.seconds, longest)
        session.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: length, preferredTimescale: 600))
        // Only what Apple marks safe to share: never where it was filmed.
        session.metadata = []
        session.metadataItemFilter = .forSharing()
        session.shouldOptimizeForNetworkUse = true
        let folder = PhotoVideo.draftFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "\(UUID().uuidString).mp4"
        let output = folder.appending(path: name)
        do {
            try await session.export(to: output, as: .mp4)
        } catch {
            try? FileManager.default.removeItem(at: output)
            return nil
        }
        // The server checks again and would turn it away; better to know here.
        guard let made = try? Data(contentsOf: output, options: .mappedIfSafe),
              made.count <= maxBytes, !carriesPlace(made) else {
            try? FileManager.default.removeItem(at: output)
            return nil
        }
        return PhotoVideo(source: .draft(name), seconds: (length * 10).rounded() / 10, isLive: live)
    }

    /// Under the server's 20 MB, with room to spare.
    static let maxBytes = 19 * 1024 * 1024

    /// Whether a movie still says where it was filmed: a QuickTime location key, or the
    /// `©xyz` box, inside its `moov` box (the movie's description, not its pictures).
    static func carriesPlace(_ movie: Data) -> Bool {
        guard let moov = box("moov", in: movie) else { return false }
        return moov.range(of: Data([0xA9, 0x78, 0x79, 0x7A])) != nil
            || moov.range(of: Data("location.ISO6709".utf8)) != nil
    }

    /// A top-level box of an MP4, found by walking the boxes in order.
    static func box(_ type: String, in data: Data) -> Data? {
        let bytes = [UInt8](data)
        var offset = 0
        while offset + 8 <= bytes.count {
            func read(_ at: Int, _ count: Int) -> UInt64 {
                bytes[at..<at + count].reduce(0) { $0 << 8 | UInt64($1) }
            }
            var size = Int(clamping: read(offset, 4))
            var header = 8
            if size == 1 {
                guard offset + 16 <= bytes.count else { return nil }
                size = Int(clamping: read(offset + 8, 8))
                header = 16
            } else if size == 0 {
                size = bytes.count - offset
            }
            guard size >= header else { return nil }
            if String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self) == type {
                return Data(bytes[offset..<min(offset + size, bytes.count)])
            }
            guard size <= bytes.count - offset else { return nil }
            offset += size
        }
        return nil
    }

    /// The first frame, the right way up, made into a photo like any other.
    private static func poster(of url: URL) async -> ProcessedPhoto? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: PhotoProcessor.maxLongEdge, height: PhotoProcessor.maxLongEdge)
        guard let frame = try? await generator.image(at: .zero),
              let data = UIImage(cgImage: frame.image).jpegData(compressionQuality: 0.92) else { return nil }
        return await PhotoProcessor.processInBackground(data)
    }
}

/// A movie picked in the Photos picker, copied out before the picker takes its file back.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}
