import Photos
import SwiftUI

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var viewModel: LibraryViewModel?
    @State private var isSelecting = false

    var body: some View {
        Group {
            if let viewModel {
                content(viewModel)
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Library")
        .onAppear {
            if viewModel == nil {
                viewModel = LibraryViewModel(library: model.library, fixtureGuard: model.fixtureGuard)
            }
            viewModel?.onAppear()
        }
        .onChange(of: model.libraryRevision) { viewModel?.reload() }
    }

    @ViewBuilder
    private func content(_ vm: LibraryViewModel) -> some View {
        switch vm.authorization {
        case .notDetermined:
            PermissionExplainerView { Task { await vm.requestAccess() } }
        case .denied:
            AccessUnavailableView(restricted: false)
        case .restricted:
            AccessUnavailableView(restricted: true)
        default:
            grid(vm)
        }
    }

    private func grid(_ vm: LibraryViewModel) -> some View {
        @Bindable var vm = vm
        @Bindable var model = model
        let columns = [GridItem(.adaptive(minimum: 110), spacing: 2)]
        return ScrollView {
            if vm.authorization == .limited {
                LimitedAccessBanner { model.library.presentLimitedLibraryPicker() }
                    .padding(.horizontal)
            }
            if model.fixtureGuard.enabled {
                Label("Test mode: only synthetic test videos are shown.", systemImage: "testtube.2")
                    .font(.footnote).foregroundStyle(.orange).padding(.horizontal)
            }
            if vm.large4KCount > 0 {
                Text("\(vm.large4KCount) videos are 4K or larger.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
            }
            if vm.visibleAssets.isEmpty {
                ContentUnavailableView("No Videos", systemImage: "video.slash",
                                       description: Text("Videos you allow ReelMemento to access appear here."))
                    .padding(.top, 60)
            }
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(vm.visibleAssets) { asset in
                    cell(asset, selected: model.selection.contains(asset.id))
                }
            }
        }
        .navigationDestination(for: VideoAsset.self) { VideoDetailsView(asset: $0) }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Picker("Sort", selection: $vm.sort) {
                        Text("Newest first").tag(LibrarySort.newest)
                        Text("Oldest first").tag(LibrarySort.oldest)
                    }
                    Picker("Filter", selection: $vm.filter) {
                        Text("All videos").tag(LibraryFilter.all)
                        Text("4K and larger").tag(LibraryFilter.uhd4K)
                        Text("1080p").tag(LibraryFilter.fullHD)
                        Text("720p and lower").tag(LibraryFilter.hdOrLower)
                    }
                } label: {
                    Label("Sort and filter", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(isSelecting ? "Done" : "Select") {
                    isSelecting.toggle()
                }
            }
            if !model.selection.isEmpty {
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        model.selectedTab = .compress
                        isSelecting = false
                    } label: {
                        Label("Compress \(model.selection.count) Videos", systemImage: "arrow.down.right.and.arrow.up.left")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    @ViewBuilder
    private func cell(_ asset: VideoAsset, selected: Bool) -> some View {
        let thumb = VideoThumbnailCell(asset: asset, selected: selected)
        if isSelecting {
            Button {
                if selected { model.selection.remove(asset.id) } else { model.selection.insert(asset.id) }
            } label: { thumb }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            NavigationLink(value: asset) { thumb }
                .buttonStyle(.plain)
                .contextMenu {
                    Button(selected ? "Deselect" : "Select") {
                        if selected { model.selection.remove(asset.id) } else { model.selection.insert(asset.id) }
                    }
                }
        }
    }
}

struct VideoThumbnailCell: View {
    let asset: VideoAsset
    let selected: Bool
    @State private var image: UIImage?

    var body: some View {
        Color.secondary.opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipped()
            .overlay(alignment: .bottom) {
                HStack {
                    Text(asset.resolutionClass.label).bold()
                    Spacer()
                    Text(Formatters.duration(asset.duration))
                }
                .font(.caption2)
                .foregroundStyle(.white)
                .padding(4)
                .background(.black.opacity(0.45))
            }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3).foregroundStyle(.white, Color.accentColor).padding(4)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityIdentifier("videoCell")
            .task(id: asset.id) { image = await ThumbnailLoader.shared.thumbnail(for: asset.id, side: 220) }
    }

    private var accessibilityText: Text {
        let date = asset.creationDate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        return Text("Video, \(asset.resolutionClass.label), \(Formatters.duration(asset.duration)), \(date)")
    }
}

/// Small-thumbnail loader on top of PHCachingImageManager. Never loads full-size frames.
@MainActor
final class ThumbnailLoader {
    static let shared = ThumbnailLoader()
    private let manager = PHCachingImageManager()
    private let cache = NSCache<NSString, UIImage>()

    func thumbnail(for id: String, side: CGFloat) async -> UIImage? {
        if let hit = cache.object(forKey: id as NSString) { return hit }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        let scale = UIScreen.main.scale
        let image = await Self.request(manager, asset, CGSize(width: side * scale, height: side * scale), options)
        if let image { cache.setObject(image, forKey: id as NSString) }
        return image
    }

    /// `nonisolated`: the result handler must not assume MainActor isolation.
    private nonisolated static func request(_ manager: PHCachingImageManager, _ asset: PHAsset, _ size: CGSize,
                                            _ options: PHImageRequestOptions) async -> UIImage? {
        await withCheckedContinuation { continuation in
            manager.requestImage(for: asset, targetSize: size, contentMode: .aspectFill, options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }
}

struct PermissionExplainerView: View {
    let onContinue: () -> Void
    var body: some View {
        ContentUnavailableView {
            Label("Access Your Videos", systemImage: "photo.badge.checkmark")
        } description: {
            Text("ReelMemento needs access to the videos you want to compress. Everything is processed on this iPhone — nothing is uploaded. You can choose to share only selected videos.")
        } actions: {
            Button("Continue", action: onContinue).buttonStyle(.borderedProminent)
        }
    }
}

struct AccessUnavailableView: View {
    let restricted: Bool
    var body: some View {
        ContentUnavailableView {
            Label(restricted ? "Access Restricted" : "No Photos Access", systemImage: "lock.shield")
        } description: {
            Text(restricted
                 ? "Photos access is restricted on this device, for example by Screen Time."
                 : "Allow access in Settings to choose videos to compress.")
        } actions: {
            if !restricted, let url = URL(string: UIApplication.openSettingsURLString) {
                Link("Open Settings", destination: url).buttonStyle(.borderedProminent)
            }
        }
    }
}

struct LimitedAccessBanner: View {
    let onManage: () -> Void
    var body: some View {
        HStack {
            Label("You've allowed access to selected videos only.", systemImage: "info.circle")
                .font(.footnote)
            Spacer()
            Button("Manage", action: onManage).font(.footnote.bold())
        }
        .padding(10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}
