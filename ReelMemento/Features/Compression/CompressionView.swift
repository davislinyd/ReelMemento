import AVFoundation
import Photos
import SwiftUI

/// Checks whether this device can encode a codec through AVAssetWriter (no silent fallback).
enum CodecSupport {
    static func isAvailable(_ codec: OutputCodec) -> Bool {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("codec-probe-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let settings = VideoTranscoder.videoSettings(codec: codec, size: CGSize(width: 1920, height: 1080),
                                                     bitrate: 6_000_000, fps: 30, format: nil)
        return writer.canApply(outputSettings: settings, forMediaType: .video)
    }
}

struct CompressionView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppSettings.self) private var settings
    @State private var profile: CompressionProfile = .default
    @State private var codecAvailable: [OutputCodec: Bool] = [:]
    @State private var preflight: [String: String] = [:]   // assetID → unsupported reason
    @State private var quality: [String: [QualityWarning]] = [:]   // assetID → expected quality issues
    @State private var qualityUnchecked = 0                        // originals only in iCloud
    @State private var confirmQuality = false

    private struct QualityKey: Equatable {
        var selection: Set<String>; var resolution: ResolutionPreset; var codec: OutputCodec; var quality: QualityLevel
    }

    var body: some View {
        Form {
            Section {
                if model.selection.isEmpty {
                    Text("Select videos in the Library tab.").foregroundStyle(.secondary)
                    Button("Go to Library") { model.selectedTab = .library }
                } else {
                    LabeledContent("Selected videos", value: "\(model.selection.count)")
                    if !preflight.isEmpty {
                        Label("\(preflight.count) will be skipped as unsupported.", systemImage: "nosign")
                            .foregroundStyle(.orange)
                        ForEach(preflight.sorted(by: { $0.key < $1.key }), id: \.key) { _, reason in
                            Text(reason).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if !quality.isEmpty {
                        Label("\(quality.count) videos may lose noticeable quality.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        ForEach(qualityLines, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
                    }
                    if qualityUnchecked > 0 {
                        Text("\(qualityUnchecked) videos are stored in iCloud; their quality can only be checked after download.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Clear Selection", role: .destructive) { model.selection.removeAll() }
                }
            } header: {
                Text("Selection")
            }

            Section {
                Picker("Resolution", selection: $profile.resolution) {
                    ForEach(ResolutionPreset.allCases) { Text($0.label).tag($0) }
                }
                Picker("Codec", selection: $profile.codec) {
                    ForEach(OutputCodec.allCases) { codec in
                        Text(codec.displayName).tag(codec)
                    }
                }
                Picker("Quality", selection: $profile.quality) {
                    ForEach(QualityLevel.allCases) { Text($0.label).tag($0) }
                }
                if codecAvailable[profile.codec] == false {
                    Label("\(profile.codec.displayName) encoding isn't available on this device.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Output")
            } footer: {
                Text("Videos are never upscaled and the aspect ratio is kept. Output is a QuickTime (.mov) file.")
            }

            Section {
                Toggle("Strict metadata verification", isOn: $profile.strictMode)
                Toggle("Keep favorite status", isOn: $profile.preserveFavorite)
                Toggle("Add to the same albums", isOn: $profile.preserveAlbums)
                LabeledContent("Original videos") {
                    Label("Always kept", systemImage: "lock.fill").foregroundStyle(.green)
                }
            } header: {
                Text("Metadata & Safety")
            } footer: {
                Text(profile.strictMode
                     ? "Strict: a job only counts as verified if capture date, GPS, camera make and model, orientation and duration are confirmed in the new file and the new Photos item."
                     : "Relaxed: missing optional metadata is reported as a warning. Audio, orientation, codec and resolution are always enforced.")
            }

            Section("Summary") {
                LabeledContent("Processing", value: String(localized: "On this iPhone, one video at a time"))
                LabeledContent("Result", value: String(localized: "New video in Photos"))
                Button {
                    if quality.isEmpty { start() } else { confirmQuality = true }
                } label: {
                    Label("Start Compression", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.selection.isEmpty || codecAvailable[profile.codec] == false)
            }
        }
        .navigationTitle("Compress")
        .alert("Quality may drop noticeably", isPresented: $confirmQuality) {
            Button("Compress Anyway") { start() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(qualityLines.joined(separator: "\n\n"))
        }
        .task(id: QualityKey(selection: model.selection, resolution: profile.resolution, codec: profile.codec,
                             quality: profile.quality)) {
            await refreshQuality()
        }
        .onAppear {
            profile = settings.profile
            refreshPreflight()
            if codecAvailable.isEmpty {
                for codec in OutputCodec.allCases { codecAvailable[codec] = CodecSupport.isAvailable(codec) }
            }
        }
        .onChange(of: model.selection) { refreshPreflight() }
    }

    private func refreshPreflight() {
        var result: [String: String] = [:]
        for id in model.selection {
            guard let p = model.library.photosProperties(for: id) else { continue }
            if let r = FormatInspector.unsupportedReason(mediaSubtypes: .init(rawValue: p.mediaSubtypesRawValue)) {
                result[id] = r
            } else if p.hasAdjustments {
                result[id] = ReelMementoError.editedAssetUnsupported.userMessage
            }
        }
        preflight = result
    }

    private var qualityLines: [String] {
        quality.sorted { $0.key < $1.key }.flatMap { id, warnings in
            let name = model.library.originalResourceInfo(for: id)?.filename ?? String(localized: "Video")
            return warnings.map { "\(name): \($0.message)" }
        }
    }

    /// Reads only locally available originals (no network); iCloud-only items are counted instead.
    private func refreshQuality() async {
        var result: [String: [QualityWarning]] = [:]
        var unchecked = 0
        for id in model.selection where preflight[id] == nil {
            guard let asset = await model.library.originalAVAsset(for: id),
                  let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let video = try? await MetadataReader.videoInfo(track) else {
                unchecked += 1
                continue
            }
            let warnings = QualityAdvisor.assess(video: video, profile: profile)
            if !warnings.isEmpty { result[id] = warnings }
        }
        guard !Task.isCancelled else { return }
        quality = result
        qualityUnchecked = unchecked
    }

    private func start() {
        let ids = Array(model.selection)
        var names: [String: String] = [:]
        for id in ids { names[id] = model.library.originalResourceInfo(for: id)?.filename }
        // Unsupported items are still queued so they show up with an explicit reason.
        model.queue.enqueue(assetIDs: ids, filenames: names, profile: profile)
        model.selection.removeAll()
        model.selectedTab = .activity
    }
}
