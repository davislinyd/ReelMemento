import AVFoundation
import AVKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class VideoPreviewModel {
    enum State { case loading, local, notLocal }

    private(set) var state: State = .loading
    private(set) var player: AVQueuePlayer?
    private(set) var video: VideoTrackInfo?
    private(set) var container: String?
    private(set) var filename: String?
    private(set) var thumbnail: UIImage?
    @ObservationIgnored private var looper: AVPlayerLooper?

    /// Never downloads: an original stored only in iCloud shows its thumbnail instead.
    func load(asset: VideoAsset, library: PhotoLibraryService) async {
        if let info = library.originalResourceInfo(for: asset.id) {
            filename = info.filename
            container = UTType(info.uti)?.preferredFilenameExtension?.uppercased()
        }
        thumbnail = await ThumbnailLoader.shared.thumbnail(for: asset.id, side: 220)
        guard let avAsset = await library.originalAVAsset(for: asset.id) else {
            state = .notLocal
            return
        }
        let url = (avAsset as? AVURLAsset)?.url
        let player = AVQueuePlayer()
        player.isMuted = true
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: avAsset))
        self.player = player
        state = .local
        player.play()
        if let url { video = await Self.videoInfo(url) }
    }

    /// AVFoundation assets and tracks are not Sendable, so the file is opened and read off the main actor.
    private nonisolated static func videoInfo(_ url: URL) async -> VideoTrackInfo? {
        guard let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first else { return nil }
        return try? await MetadataReader.videoInfo(track)
    }
}

/// Long-press preview in the Library: plays the original muted and lists its basic properties.
struct VideoPreviewCard: View {
    let asset: VideoAsset
    let size: VideoSizeInfo?
    let library: PhotoLibraryService
    @State private var model = VideoPreviewModel()

    private let width: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Color.black
                if let player = model.player {
                    PlayerLayerView(player: player)
                } else if let image = model.thumbnail {
                    Image(uiImage: image).resizable().scaledToFit()
                }
            }
            .frame(width: width, height: videoHeight)

            VStack(alignment: .leading, spacing: 6) {
                if model.state == .notLocal {
                    Label("The original is stored in iCloud. Playing it streams over the network.", systemImage: "icloud")
                        .font(.footnote).foregroundStyle(.orange)
                }
                row("Created", asset.creationDate?.formatted(date: .abbreviated, time: .shortened)
                    ?? String(localized: "Not recorded"))
                row("Format", format)
                row("Duration", Formatters.duration(asset.duration))
                row("Resolution", "\(asset.pixelWidth) × \(asset.pixelHeight)")
                if let v = model.video {
                    row("Frame rate", String(format: "%.2f fps", v.nominalFrameRate))
                    row("Dynamic range", v.isDolbyVision ? "Dolby Vision" : (v.isHDR ? "HDR" : "SDR"))
                }
                row("File size", sizeText)
                if let filename = model.filename { row("Filename", filename) }
            }
            .font(.footnote)
            .padding(12)
        }
        .frame(width: width)
        .task { await model.load(asset: asset, library: library) }
        .onDisappear { model.player?.pause() }
    }

    /// Display aspect ratio, capped so portrait videos leave room for the details.
    private var videoHeight: CGFloat {
        guard asset.pixelWidth > 0 else { return width * 9 / 16 }
        return min(width * CGFloat(asset.pixelHeight) / CGFloat(asset.pixelWidth), 360)
    }

    private var format: String {
        let parts = [model.video.map { Formatters.codecName($0.codec) }, model.container].compactMap { $0 }
        return parts.isEmpty ? String(localized: "Unknown") : parts.joined(separator: " · ")
    }

    private var sizeText: String {
        guard let text = Formatters.size(size) else { return String(localized: "Calculating…") }
        return size?.isEstimate == true ? String(localized: "\(text) (estimated)") : text
    }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        LabeledContent(title) { Text(value).multilineTextAlignment(.trailing) }
    }
}

/// Plain video surface without controls (context-menu previews are not interactive).
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        view.playerLayer.player = player
    }
}

/// Streams an iCloud original after the user explicitly asked for it, with a persistent notice.
struct StreamingPlayerView: View {
    let asset: VideoAsset
    let library: PhotoLibraryService
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Label("Streaming from iCloud. This uses network data.", systemImage: "icloud.and.arrow.down")
                    .font(.footnote).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                if let player {
                    VideoPlayer(player: player)
                } else if failed {
                    ContentUnavailableView("Can't Stream This Video", systemImage: "exclamationmark.icloud",
                                           description: Text("Check your network connection and try again."))
                } else {
                    ProgressView("Connecting to iCloud…").frame(maxHeight: .infinity)
                }
            }
            .navigationTitle(asset.creationDate?.formatted(date: .abbreviated, time: .omitted) ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task {
            guard let item = await library.streamingPlayerItem(for: asset.id) else {
                failed = true
                return
            }
            let player = AVPlayer(playerItem: item)
            self.player = player
            player.play()
        }
        .onDisappear { player?.pause() }
    }
}
