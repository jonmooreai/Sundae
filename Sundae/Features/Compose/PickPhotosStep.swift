import Photos
import PhotosUI
import SwiftUI

/// Step one: a grid of this week's photos, tap to pick up to 15, in the order you tap.
/// The Photos picker is always one tap away for anything the grid cannot show.
struct PickPhotosStep: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let library: PhotoLibrary
    @Binding var path: [ComposeStep]

    private enum Scope: Hashable {
        case week, all
    }

    @State private var scope: Scope = .week
    @State private var selected: [String] = []
    @State private var assetsByID: [String: PHAsset] = [:]
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var isPreparing = false
    @State private var showsCamera = false

    private var compose: ComposeStore { model.compose }
    private var total: Int { selected.count + compose.nonLibraryPhotoCount }
    private var remaining: Int { max(0, DumpDraft.maxPhotos - total) }

    var body: some View {
        VStack(spacing: 0) {
            FlowHeader(title: "Pick your photos", subtitle: model.clock.rangeLabel(weekStart: model.composeWeekStart),
                       isRoot: path.isEmpty, onClose: { compose.dismiss() }) { EmptyView() }
            if library.isAuthorized {
                ChipPicker(options: [(Scope.week, "This week"), (Scope.all, "All photos")], selection: $scope)
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.bottom, 8)
                grid
            } else {
                permission
            }
        }
        .centeredColumn()
        .background(Theme.background)
        .sideBarChrome(close: path.isEmpty ? { compose.dismiss() } : nil)
        .sideBarPrimaryAction("Next", isEnabled: library.isAuthorized && total > 0, isLoading: isPreparing) { Task { await next() } }
        .safeAreaInset(edge: .bottom) {
            if library.isAuthorized {
                FlowBottomBar(title: "Next", isEnabled: total > 0, isLoading: isPreparing) {
                    Task { await next() }
                } leading: {
                    Text(total == 0 ? "Pick up to \(DumpDraft.maxPhotos)" : "\(total) of \(DumpDraft.maxPhotos)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .overlay {
            if isPreparing {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Preparing \(selected.count == 1 ? "your photo" : "\(selected.count) photos")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            }
        }
        .task {
            library.refreshStatus()
            selected = compose.libraryAssetIDsInOrder
            reload()
        }
        .onChange(of: scope) { _, _ in reload() }
        .alert(compose.clipNote?.title ?? "", isPresented: Binding(get: { compose.clipNote != nil },
                                                                  set: { if !$0 { compose.clipNote = nil } })) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(compose.clipNote?.message ?? "")
        }
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                await compose.importPickerItems(items)
                pickerItems = []
            }
        }
    }

    // MARK: - Grid

    @ViewBuilder
    private var grid: some View {
        if library.assets.isEmpty {
            EmptyState(glyph: Glyph.photos, message: scope == .week ? "No photos from this week yet." : "No photos in your library.") {
                VStack(spacing: 4) {
                    if scope == .week {
                        Button("Show all photos") { scope = .all }
                            .buttonStyle(.pill(.secondary, size: .small))
                    }
                    otherAlbum
                }
            }
        } else {
            ScrollView {
                VStack(spacing: 10) {
                    // Three columns on a phone; across the Duo open, an even count, so the
                    // crease falls between two photos when the phone is part open.
                    FoldAwareGrid {
                        ForEach(library.assets, id: \.localIdentifier) { asset in
                            cell(asset)
                        }
                    }
                    otherAlbum
                }
            }
        }
    }

    /// The Photos picker, for anything the grid cannot show, and the camera.
    private var otherAlbum: some View {
        VStack(spacing: 0) {
            PhotosPicker(selection: $pickerItems, maxSelectionCount: remaining, selectionBehavior: .ordered,
                         matching: .any(of: [.images, .videos]), photoLibrary: .shared()) {
                HStack(spacing: 8) {
                    Icon(Glyph.photos, size: 18)
                    Text("Choose from another album")
                }
                .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.pill(.quiet))
            .disabled(remaining == 0)
            takePhoto
        }
        .padding(.vertical, 12)
    }

    /// The camera, when the phone has one. The photo taken joins the draft at once.
    @ViewBuilder
    private var takePhoto: some View {
        if CameraCapture.isAvailable {
            Button { showsCamera = true } label: {
                HStack(spacing: 8) {
                    Icon(Glyph.camera, size: 18)
                    Text("Take a photo")
                }
                .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.pill(.quiet))
            .disabled(remaining == 0)
            .cameraCapture(isPresented: $showsCamera, compose: compose)
        }
    }

    private func cell(_ asset: PHAsset) -> some View {
        let index = selected.firstIndex(of: asset.localIdentifier)
        return Button {
            toggle(asset)
        } label: {
            LibraryThumbnail(library: library, asset: asset)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if index != nil {
                        Rectangle().strokeBorder(Color.accentColor, lineWidth: 3)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if asset.mediaType == .video {
                        Text(PhotoVideo(source: .draft(""), seconds: asset.duration, isLive: false).lengthLabel)
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.5), radius: 2)
                            .padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    ZStack {
                        Circle()
                            .fill(index == nil ? Color.black.opacity(0.25) : Color.accentColor)
                        Circle()
                            .strokeBorder(.white, lineWidth: 1.5)
                        if let index {
                            Text("\(index + 1)")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 24, height: 24)
                    .padding(6)
                }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("library-cell")
        .accessibilityLabel(index.map { "Selected, number \($0 + 1)" } ?? (asset.mediaType == .video ? "Clip" : "Photo"))
    }

    // MARK: - Permission

    private var permission: some View {
        VStack(spacing: 20) {
            Spacer()
            PhotoStackIcon(size: 72)
            Text("Show this week's photos")
                .font(.title2.weight(.semibold))
            Text(library.canAsk
                 ? "Sundae reads your library to put Monday onward first. Nothing leaves your phone until you post it."
                 : "Photo access is off. Turn it on in Settings, or choose from Photos instead.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
            Spacer()
            if library.canAsk {
                PrimaryButton(title: "Show my photos") {
                    Task {
                        await library.requestAccess()
                        reload()
                    }
                }
            } else {
                Link(destination: URL(string: UIApplication.openSettingsURLString)!) {
                    Text("Open Settings")
                }
                .buttonStyle(.pill(.primary, fullWidth: true))
            }
            PhotosPicker(selection: $pickerItems, maxSelectionCount: remaining, selectionBehavior: .ordered,
                         matching: .any(of: [.images, .videos]), photoLibrary: .shared()) {
                Text("Choose from Photos instead")
            }
            .buttonStyle(.pill(.quiet, fullWidth: true))
            takePhoto
        }
        .padding(24)
    }

    // MARK: - Actions

    private func reload() {
        guard library.isAuthorized else { return }
        switch scope {
        case .week:
            library.loadAssets(from: model.composeWeekStart, to: model.clock.weekEnd(containing: model.composeWeekStart), clips: true)
        case .all:
            library.loadAllAssets(clips: true)
        }
        for asset in library.assets { assetsByID[asset.localIdentifier] = asset }
    }

    private func toggle(_ asset: PHAsset) {
        let id = asset.localIdentifier
        if let index = selected.firstIndex(of: id) {
            selected.remove(at: index)
        } else if asset.mediaType == .video, clipsPicked >= PhotoVideo.maxClips {
            compose.clipNote = .limit
        } else if remaining > 0 {
            selected.append(id)
            Haptics.light()
        }
    }

    /// Clips picked in the grid, and clips already in the week from anywhere else.
    private var clipsPicked: Int {
        selected.filter { assetsByID[$0]?.mediaType == .video }.count + compose.nonLibraryClipCount
    }

    /// Re-encodes what you picked, drops what you unpicked, keeps them in the order you tapped
    /// them, and moves on. A clip becomes a small movie and its first frame; a Live Photo keeps
    /// its few seconds of movement.
    private func next() async {
        isPreparing = true
        for assetID in compose.libraryPhotoIDs.keys where !selected.contains(assetID) {
            compose.removeLibraryAsset(assetID)
        }
        for assetID in selected where compose.libraryPhotoIDs[assetID] == nil {
            guard let asset = assetsByID[assetID] else { continue }
            if asset.mediaType == .video {
                guard let made = await VideoProcessor.clip(assetID: assetID) else {
                    compose.clipNote = .trouble
                    continue
                }
                compose.addLibraryClip(made, assetID: assetID, takenAt: asset.creationDate)
            } else {
                guard let data = await library.imageData(for: asset) else { continue }
                let motion = asset.mediaSubtypes.contains(.photoLive) ? await VideoProcessor.liveMotion(assetID: assetID) : nil
                await compose.importLibraryData(data, assetID: assetID, takenAt: asset.creationDate, video: motion)
            }
        }
        compose.orderLibraryPhotos(selected)
        isPreparing = false
        advance()
    }

    /// Back to the arrange step when it is already in the chain, otherwise forward to it.
    private func advance() {
        if compose.entry == .arrange, path == [.pick] {
            path.removeLast()
        } else if path.count >= 2, path[path.count - 2] == .arrange {
            path.removeLast()
        } else {
            path.append(.arrange)
        }
    }
}

/// One camera roll thumbnail, loaded on demand.
struct LibraryThumbnail: View {
    let library: PhotoLibrary
    let asset: PHAsset
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    var body: some View {
        Rectangle()
            .fill(Theme.surface)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipped()
            .task(id: asset.localIdentifier) {
                image = await library.thumbnail(for: asset, side: 160, scale: displayScale)
            }
    }
}
