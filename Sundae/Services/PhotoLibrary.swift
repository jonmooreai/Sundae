import Foundation
import Photos
import UIKit

/// Read access to the camera roll for the "this week" default filter and the
/// "add Thursday's photos" prompt. PhotosPicker needs no permission, so this is only
/// requested when the user asks for the filter, and the picker keeps working without it.
@MainActor
@Observable
final class PhotoLibrary {
    private(set) var status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var assets: [PHAsset] = []
    private let manager = PHCachingImageManager()

    var isAuthorized: Bool { status == .authorized || status == .limited }
    var canAsk: Bool { status == .notDetermined }

    func refreshStatus() {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    func requestAccess() async {
        status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    /// Photos, and clips too where they can be picked.
    private static func kinds(clips: Bool) -> NSPredicate {
        clips ? NSPredicate(format: "mediaType == %d OR mediaType == %d",
                            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
              : NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
    }

    /// Photos taken in [start, end), and clips when asked, oldest first so the default order is
    /// chronological.
    func loadAssets(from start: Date, to end: Date, clips: Bool = false) {
        guard isAuthorized else {
            assets = []
            return
        }
        let options = PHFetchOptions()
        options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "creationDate >= %@ AND creationDate < %@", start as NSDate, end as NSDate),
            Self.kinds(clips: clips),
        ])
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let result = PHAsset.fetchAssets(with: options)
        var list: [PHAsset] = []
        list.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in list.append(asset) }
        assets = list
    }

    /// The whole library, newest first, capped so the grid stays quick.
    func loadAllAssets(limit: Int = 600, clips: Bool = false) {
        guard isAuthorized else {
            assets = []
            return
        }
        let options = PHFetchOptions()
        options.predicate = Self.kinds(clips: clips)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = limit
        let result = PHAsset.fetchAssets(with: options)
        var list: [PHAsset] = []
        list.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in list.append(asset) }
        assets = list
    }

    /// `scale` is the display's (`\.displayScale`): a phone with two displays has no one main screen.
    func thumbnail(for asset: PHAsset, side: CGFloat, scale: CGFloat) async -> UIImage? {
        let target = CGSize(width: side * scale, height: side * scale)
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            manager.requestImage(for: asset, targetSize: target, contentMode: .aspectFill, options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    /// Full-resolution bytes for one asset, handed straight to `PhotoProcessor`.
    func imageData(for asset: PHAsset) async -> Data? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .current
            manager.requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }
}
