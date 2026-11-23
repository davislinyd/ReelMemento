import Photos
import SwiftUI

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var viewModel: LibraryViewModel?
    @State private var isSelecting = false
    @State private var showingFilters = false
    @State private var playback: Playback?
    @State private var highlightedID: String?
    @State private var revealMissing = false
    @State private var deletion: DeletionPlan?
    @State private var originalsDeletion: DeletionPlan?
    @State private var deleteError: String?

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
                viewModel = LibraryViewModel(settings: model.settings, library: model.library, sizeIndex: model.sizeIndex,
                                             copyIndex: model.copyIndex, fixtureGuard: model.fixtureGuard)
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
        return ScrollViewReader { proxy in
            ScrollView {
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
                let visible = vm.visibleAssets
                if vm.query.isFiltering {
                    Button { showingFilters = true } label: {
                        Text("\(visible.count) of \(vm.assets.count) videos match the filters.")
                            .font(.footnote)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal)
                }
                if model.sizeIndex.pending > 0 {
                    Label("Calculating file sizes: \(model.sizeIndex.pending) remaining", systemImage: "hourglass")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
                }
                if visible.isEmpty {
                    if vm.assets.isEmpty {
                        ContentUnavailableView("No Videos", systemImage: "video.slash",
                                               description: Text("Videos you allow ReelMemento to access appear here."))
                            .padding(.top, 60)
                    } else {
                        ContentUnavailableView("No Matching Videos", systemImage: "line.3.horizontal.decrease.circle",
                                               description: Text("Try a wider date range or a smaller minimum size."))
                            .padding(.top, 60)
                    }
                }
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(visible) { asset in
                        cell(asset, selected: model.selection.contains(asset.id))
                    }
                }
            }
            .navigationDestination(for: VideoAsset.self) { VideoDetailsView(asset: $0) }
            .sheet(isPresented: $showingFilters) { LibraryFilterSheet(query: $vm.query) }
            .sheet(item: $playback) { VideoPlaybackView(asset: $0.asset, library: model.library, streaming: $0.streaming) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showingFilters = true } label: {
                        Label("Sort and filter", systemImage: vm.query.isFiltering
                              ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isSelecting ? "Done" : "Select") {
                        isSelecting.toggle()
                    }
                    .accessibilityIdentifier("selectButton")
                }
            }
            // Not a .bottomBar toolbar: on iOS 26 the floating tab bar covers it.
            .safeAreaInset(edge: .bottom) {
                if !model.selection.isEmpty {
                    HStack {
                        Button("Deselect All") { model.selection.removeAll() }
                            .accessibilityIdentifier("deselectAll")
                            .fixedSize()
                        Spacer()
                        let plan = model.copyIndex.deletionPlan(for: model.selection)
                        // Icon and count only: with the full title "Compress N Videos" wraps on iPhone widths.
                        Button(role: .destructive) { deletion = plan } label: {
                            Label { Text(verbatim: "\(plan.ids.count)") } icon: { Image(systemName: "trash") }
                        }
                        .buttonStyle(.borderless)
                        .fixedSize()
                        .accessibilityLabel(Text("Delete \(plan.ids.count)"))
                        .disabled(plan.ids.isEmpty)
                        .accessibilityIdentifier("deleteSelected")
                        Button {
                            model.selectedTab = .compress
                            isSelecting = false
                        } label: {
                            Label("Compress \(model.selection.count) Videos", systemImage: "arrow.down.right.and.arrow.up.left")
                        }
                        .buttonStyle(.borderedProminent)
                        .layoutPriority(1)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                    .background(.bar)
                }
            }
            .onChange(of: model.revealAssetID, initial: true) { reveal(vm, proxy) }
            .alert("Compressed Copy Not Found", isPresented: $revealMissing) {} message: {
                Text("It may have been deleted from Photos.")
            }
            .alert(Text("Delete \(deletion?.ids.count ?? 0) videos?"), isPresented: isPresent($deletion),
                   presenting: deletion) { plan in
                Button("Delete", role: .destructive) {
                    // Originals get a second, separate confirmation.
                    if plan.originals.isEmpty { delete(plan, vm) } else { originalsDeletion = plan }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text(Self.deletionMessage($0)) }
            .alert(Text("Delete \(originalsDeletion?.originals.count ?? 0) originals?"),
                   isPresented: isPresent($originalsDeletion), presenting: originalsDeletion) { plan in
                Button("Delete Originals", role: .destructive) { delete(plan, vm) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("These are the uncompressed originals. Their compressed copies stay in Photos.")
            }
            .alert("Couldn't Delete", isPresented: isPresent($deleteError), presenting: deleteError) { _ in } message: {
                Text($0)
            }
        }
    }

    @ViewBuilder
    private func cell(_ asset: VideoAsset, selected: Bool) -> some View {
        let size = model.sizeIndex.sizes[asset.id]
        let thumb = VideoThumbnailCell(asset: asset, size: size, copyStatus: model.copyIndex.status[asset.id],
                                       selected: selected)
        Group {
            if isSelecting {
                Button {
                    toggle(asset.id, selected: selected)
                } label: { thumb }
                    .accessibilityAddTraits(selected ? .isSelected : [])
            } else {
                NavigationLink(value: asset) { thumb }
            }
        }
        .buttonStyle(.plain)
        .overlay {
            if highlightedID == asset.id {
                Rectangle().strokeBorder(Color.accentColor, lineWidth: 4).allowsHitTesting(false)
            }
        }
        .id(asset.id)
        .contextMenu {
            Button(selected ? "Deselect" : "Select") { toggle(asset.id, selected: selected) }
            // An estimated size means the original is not on this device.
            if size?.isEstimate == true {
                Button("Stream from iCloud", systemImage: "icloud.and.arrow.down") {
                    playback = Playback(asset: asset, streaming: true)
                }
            } else {
                Button("Play", systemImage: "play.fill") { playback = Playback(asset: asset, streaming: false) }
            }
        } preview: {
            VideoPreviewCard(asset: asset, size: size, library: model.library)
        }
    }

    private func isPresent<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding { value.wrappedValue != nil } set: { if !$0 { value.wrappedValue = nil } }
    }

    private static func deletionMessage(_ plan: DeletionPlan) -> String {
        var lines: [String] = []
        switch (plan.copies.count, plan.originals.count) {
        case (let copies, 0):
            lines.append(String(localized: "\(copies) compressed copies will be moved to Recently Deleted in Photos."))
        case (0, let originals):
            lines.append(String(localized: "\(originals) originals will be moved to Recently Deleted in Photos."))
        case let (copies, originals):
            lines.append(String(localized: "\(copies) compressed copies and \(originals) originals will be moved to Recently Deleted in Photos."))
        }
        if plan.lastVersionCopies > 0 {
            lines.append(String(localized: "\(plan.lastVersionCopies) copies are the only version ReelMemento can find of their video."))
        }
        if plan.keptOriginals > 0 {
            lines.append(String(localized: "\(plan.keptOriginals) originals are kept because all their copies are selected."))
        }
        if plan.ineligible > 0 {
            lines.append(String(localized: "\(plan.ineligible) selected videos have no compressed copy and are kept."))
        }
        return lines.joined(separator: "\n\n")
    }

    /// Deletes only what still qualifies now: the Library may have changed while the alerts were open.
    private func delete(_ plan: DeletionPlan, _ vm: LibraryViewModel) {
        let eligible = Set(model.copyIndex.deletionPlan(for: model.selection).ids)
        let ids = plan.ids.filter(eligible.contains)
        guard !ids.isEmpty else { return }
        Task {
            do {
                try await model.library.deleteAssets(ids)
                model.selection.subtract(ids)
                if model.selection.isEmpty { isSelecting = false }
                vm.reload()
            } catch let error as PHPhotosError where error.code == .userCancelled {
                // Cancelled in the iOS confirmation: nothing to report.
            } catch {
                deleteError = error.localizedDescription
            }
        }
    }

    private func toggle(_ id: String, selected: Bool) {
        if selected { model.selection.remove(id) } else { model.selection.insert(id) }
    }

    /// Scrolls to and briefly highlights the asset requested from Activity.
    private func reveal(_ vm: LibraryViewModel, _ proxy: ScrollViewProxy) {
        guard let id = model.revealAssetID else { return }
        model.revealAssetID = nil
        // The Photos change notification for a just-saved copy may not have arrived yet.
        if !vm.assets.contains(where: { $0.id == id }) { vm.reload() }
        guard vm.assets.contains(where: { $0.id == id }) else {
            revealMissing = true
            return
        }
        if !vm.visibleAssets.contains(where: { $0.id == id }) { vm.query = LibraryQuery() }
        highlightedID = id
        Task {
            // Let the grid lay out any reset filters before scrolling.
            try? await Task.sleep(for: .milliseconds(100))
            withAnimation { proxy.scrollTo(id, anchor: .center) }
            try? await Task.sleep(for: .seconds(2))
            if highlightedID == id { highlightedID = nil }
        }
    }
}

struct LibraryFilterSheet: View {
    @Binding var query: LibraryQuery
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Picker("Sort", selection: $query.sort) {
                    Text("Newest first").tag(LibrarySort.newest)
                    Text("Oldest first").tag(LibrarySort.oldest)
                    Text("Largest first").tag(LibrarySort.largest)
                    Text("Smallest first").tag(LibrarySort.smallest)
                }
                Section {
                    Picker("Date", selection: $query.dateRange) {
                        Text("Any date").tag(LibraryDateRange.all)
                        Text("Last 30 days").tag(LibraryDateRange.last30Days)
                        Text("Last 6 months").tag(LibraryDateRange.last6Months)
                        Text("Last year").tag(LibraryDateRange.lastYear)
                        Text("More than a year ago").tag(LibraryDateRange.olderThanOneYear)
                        Text("Custom range").tag(LibraryDateRange.custom)
                    }
                    if query.dateRange == .custom {
                        DatePicker("From", selection: $query.customStart, displayedComponents: .date)
                        DatePicker("To", selection: $query.customEnd, displayedComponents: .date)
                    }
                    Picker("File size", selection: $query.size) {
                        Text("Any size").tag(LibrarySizeFilter.any)
                        Text("100 MB or larger").tag(LibrarySizeFilter.atLeast100MB)
                        Text("500 MB or larger").tag(LibrarySizeFilter.atLeast500MB)
                        Text("1 GB or larger").tag(LibrarySizeFilter.atLeast1GB)
                        Text("2 GB or larger").tag(LibrarySizeFilter.atLeast2GB)
                    }
                    Picker("Resolution", selection: $query.resolution) {
                        Text("All videos").tag(LibraryFilter.all)
                        Text("4K and larger").tag(LibraryFilter.uhd4K)
                        Text("1080p").tag(LibraryFilter.fullHD)
                        Text("720p and lower").tag(LibraryFilter.hdOrLower)
                    }
                    Picker("Compressed copies", selection: $query.copies) {
                        Text("Any video").tag(LibraryCopyFilter.any)
                        Text("No compressed copy").tag(LibraryCopyFilter.noCopy)
                        Text("All compressed copies").tag(LibraryCopyFilter.allCopies)
                        Text("Original and copy both in Photos").tag(LibraryCopyFilter.originalPresent)
                        Text("Original deleted").tag(LibraryCopyFilter.originalDeleted)
                    }
                } header: {
                    Text("Filters")
                } footer: {
                    Text("All filters apply together. Sizes marked ≈ are estimates for originals stored in iCloud.")
                }
                Section {
                    Button("Reset", role: .destructive) { query = LibraryQuery() }
                        .disabled(query == LibraryQuery())
                }
            }
            .navigationTitle("Sort and filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct VideoThumbnailCell: View {
    let asset: VideoAsset
    let size: VideoSizeInfo?
    let copyStatus: CopyStatus?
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
                HStack(spacing: 4) {
                    Text(asset.resolutionClass.label).bold()
                    if let size = Formatters.size(size) { Text(size) }
                    Spacer(minLength: 0)
                    Text(Formatters.duration(asset.duration))
                }
                .lineLimit(1)
                .font(.caption2)
                .foregroundStyle(.white)
                .padding(4)
                .background(.black.opacity(0.45))
            }
            .overlay(alignment: .topLeading) {
                if let copyStatus { CopyBadge(status: copyStatus).padding(4) }
            }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3).foregroundStyle(.white, Color.accentColor).padding(4)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityValue(copyStatus?.label ?? "")
            .accessibilityIdentifier("videoCell")
            .task(id: asset.id) { image = await ThumbnailLoader.shared.thumbnail(for: asset.id, side: 220) }
    }

    private var accessibilityText: Text {
        let date = asset.creationDate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        guard let size = Formatters.size(size) else {
            return Text("Video, \(asset.resolutionClass.label), \(Formatters.duration(asset.duration)), \(date)")
        }
        return Text("Video, \(asset.resolutionClass.label), \(size), \(Formatters.duration(asset.duration)), \(date)")
    }
}

/// Thumbnail badge: every state has its own symbol, not just a color.
struct CopyBadge: View {
    let status: CopyStatus

    var body: some View {
        HStack(spacing: 2) {
            switch status {
            case .hasCopy:
                Image(systemName: "doc.on.doc")
            case .copy(let original):
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                switch original {
                case .present: Image(systemName: "checkmark")
                case .deleted: Image(systemName: "trash").foregroundStyle(.orange)
                case .unknown: Image(systemName: "questionmark")
                }
            }
        }
        .font(.caption2.bold())
        .foregroundStyle(.white)
        .padding(4)
        .background(.black.opacity(0.45), in: Capsule())
    }
}

extension CopyStatus {
    var label: String {
        switch self {
        case .hasCopy: String(localized: "Has a compressed copy")
        case .copy(.present): String(localized: "Compressed copy, original in Photos")
        case .copy(.deleted): String(localized: "Compressed copy, original deleted")
        case .copy(.unknown): String(localized: "Compressed copy, original unknown")
        }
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
            VStack(alignment: .leading, spacing: 4) {
                Label("You've allowed access to selected videos only.", systemImage: "info.circle")
                    .font(.footnote)
                // The system picker has no public option to start filtered to videos.
                Text("In the picker, tap the filter button at the bottom left to show only videos.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Manage", action: onManage).font(.footnote.bold())
                .accessibilityIdentifier("manageLimitedAccess")
        }
        .padding(10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}
