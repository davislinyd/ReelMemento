import AVFoundation
import Observation
import SwiftUI

@MainActor
@Observable
final class VideoDetailsViewModel {
    enum FileState {
        case loading
        case loaded(MetadataSnapshot)
        case notLocal          // original lives in iCloud; details never trigger a download
        case failed(String)
    }

    private(set) var photos: PhotosProperties?
    private(set) var resourceInfo: (filename: String, uti: String)?
    private(set) var file: FileState = .loading
    private(set) var unsupportedReason: String?

    @ObservationIgnored private let assetID: String
    @ObservationIgnored private let library: PhotoLibraryService

    init(assetID: String, library: PhotoLibraryService) {
        self.assetID = assetID
        self.library = library
    }

    func load() async {
        photos = library.photosProperties(for: assetID)
        resourceInfo = library.originalResourceInfo(for: assetID)
        if let p = photos {
            unsupportedReason = FormatInspector.unsupportedReason(mediaSubtypes: .init(rawValue: p.mediaSubtypesRawValue))
                ?? (p.hasAdjustments ? ReelMementoError.editedAssetUnsupported.userMessage : nil)
        }
        guard let avAsset = await library.originalAVAsset(for: assetID) else {
            file = .notLocal
            return
        }
        do {
            var snapshot = try await MetadataReader().read(asset: avAsset, sourceAssetIdentifier: assetID, photos: photos)
            if let urlAsset = avAsset as? AVURLAsset {
                snapshot.fileSize = FileManager.default.fileSize(at: urlAsset.url)
            }
            unsupportedReason = unsupportedReason ?? FormatInspector.unsupportedReason(snapshot: snapshot)
            file = .loaded(snapshot)
        } catch {
            file = .failed(error.localizedDescription)
        }
    }
}

struct VideoDetailsView: View {
    let asset: VideoAsset
    @Environment(AppModel.self) private var model
    @State private var viewModel: VideoDetailsViewModel?
    @State private var playback: Playback?

    var body: some View {
        List {
            if let reason = viewModel?.unsupportedReason {
                Section {
                    Label(reason, systemImage: "nosign").foregroundStyle(.orange)
                } footer: {
                    Text("This video will be skipped if you try to compress it.")
                }
            }
            if let status = model.copyIndex.status[asset.id] {
                copySection(status)
            }
            Section("Media Information") {
                row("Filename", viewModel?.resourceInfo?.filename ?? asset.id)
                switch viewModel?.file {
                case .loaded(let s)?:
                    if let v = s.video {
                        row("Resolution", "\(v.displayWidth) × \(v.displayHeight)")
                        row("Codec", v.codec)
                        row("Frame rate", String(format: "%.2f fps", v.nominalFrameRate))
                        row("Dynamic range", v.isDolbyVision ? "Dolby Vision" : (v.isHDR ? "HDR" : "SDR"))
                    }
                    row("Duration", Formatters.duration(s.durationSeconds))
                    row("File size", Formatters.bytes(s.fileSize))
                    row("Audio tracks", "\(s.audioTracks.count)")
                case .notLocal?:
                    row("Resolution", "\(asset.pixelWidth) × \(asset.pixelHeight)")
                    row("Duration", Formatters.duration(asset.duration))
                    Text("The original is stored in iCloud. Codec and file size appear after it has been downloaded for compression.")
                        .font(.footnote).foregroundStyle(.secondary)
                case .failed(let message)?:
                    Text(message).foregroundStyle(.red)
                default:
                    ProgressView()
                }
                switch viewModel?.file {
                case .loaded?:
                    Button("Play", systemImage: "play.fill") { playback = Playback(asset: asset, streaming: false) }
                case .notLocal?:
                    Button("Stream from iCloud", systemImage: "icloud.and.arrow.down") {
                        playback = Playback(asset: asset, streaming: true)
                    }
                default:
                    EmptyView()
                }
            }
            Section("Capture Information") {
                row("Capture date", asset.creationDate?.formatted(date: .long, time: .standard) ?? String(localized: "Not recorded"))
                if case .loaded(let s)? = viewModel?.file {
                    if let raw = s.captureDateRaw {
                        row("Recorded date string", raw)
                    }
                    row("Time zone offset", s.captureUTCOffsetSeconds.map(MetadataNormalizer.formatUTCOffset) ?? String(localized: "Not recorded"))
                    row("Camera make", s.make ?? String(localized: "Not recorded"))
                    row("Camera model", s.model ?? String(localized: "Not recorded"))
                    if let software = s.software { row("Software", software) }
                }
                // Only real coordinates are shown; no placeholder location is ever displayed.
                if let loc = viewModel?.photos?.location {
                    row("GPS location", MetadataValidator.describe(loc))
                } else {
                    row("GPS location", String(localized: "Not recorded"))
                }
            }
            if case .loaded(let s)? = viewModel?.file, !s.metadataItems.isEmpty {
                Section("All Metadata Items") {
                    ForEach(Array(s.metadataItems.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.identifier ?? "–").font(.caption.monospaced())
                            Text(MetadataValidator.describe(item)).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
                Button {
                    model.selection.insert(asset.id)
                    model.selectedTab = .compress
                } label: {
                    Label("Compress This Video", systemImage: "arrow.down.right.and.arrow.up.left")
                }
            }
        }
        .navigationTitle("Details")
        .sheet(item: $playback) { VideoPlaybackView(asset: $0.asset, library: model.library, streaming: $0.streaming) }
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let vm = VideoDetailsViewModel(assetID: asset.id, library: model.library)
            viewModel = vm
            await vm.load()
            if case .loaded(let snapshot) = vm.file, let bytes = snapshot.fileSize {
                model.sizeIndex.recordMeasured(bytes, for: asset.id)
            }
        }
    }

    @ViewBuilder
    private func copySection(_ status: CopyStatus) -> some View {
        switch status {
        case .copy(let original):
            let record = model.copyIndex.records[asset.id]
            Section {
                if let record {
                    row("Original filename", record.sourceFilename ?? String(localized: "Not recorded"))
                    if let date = record.completedAt {
                        row("Compressed on", date.formatted(date: .long, time: .shortened))
                    }
                }
                row("Original video", Self.describe(original))
                if original == .present, let record {
                    Button("Show Original", systemImage: "photo.on.rectangle") { model.showInLibrary(record.sourceAssetID) }
                }
            } header: {
                Text("Compressed Copy")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if record?.inferred == true {
                        Text("Linked to its original by filename and capture date.")
                    }
                    switch original {
                    case .present: EmptyView()
                    case .deleted: Text("Deleted videos stay in the Recently Deleted album in Photos for up to 30 days.")
                    case .unknown:
                        if record == nil {
                            Text("This video is named like a ReelMemento copy, but no video with the same name and capture date was found.")
                        } else {
                            Text("With access to selected videos only, ReelMemento can't tell whether the original was deleted or isn't selected.")
                        }
                    }
                }
            }
        case .hasCopy:
            Section("Compressed Copies") {
                ForEach(model.copyIndex.copies(of: asset.id), id: \.outputAssetID) { record in
                    Button { model.showInLibrary(record.outputAssetID) } label: {
                        if let date = record.completedAt {
                            LabeledContent("Show Compressed Copy", value: date.formatted(date: .abbreviated, time: .shortened))
                        } else {
                            Text("Show Compressed Copy")
                        }
                    }
                }
            }
        }
    }

    private static func describe(_ original: OriginalState) -> String {
        switch original {
        case .present: String(localized: "Still in Photos")
        case .deleted: String(localized: "Deleted")
        case .unknown: String(localized: "Can't check")
        }
    }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        LabeledContent(title) { Text(value).textSelection(.enabled).multilineTextAlignment(.trailing) }
    }
}
