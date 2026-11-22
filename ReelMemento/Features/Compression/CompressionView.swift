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
    /// Each compression either follows the Settings defaults or uses one-off custom parameters.
    @State private var useDefaults = true
    @State private var custom: CompressionProfile = .default
    @State private var codecAvailable: [OutputCodec: Bool] = [:]
    @State private var preflight: [String: String] = [:]   // assetID → unsupported reason
    @State private var quality: [String: [QualityWarning]] = [:]   // assetID → expected quality issues
    @State private var qualityUnchecked = 0                        // originals only in iCloud
    /// Snapshot taken when the confirmation opens. Passed to the sheet as its item: state that only
    /// the sheet reads can still be stale when it first appears.
    @State private var confirmation: Confirmation?

    private struct Confirmation: Identifiable {
        let id = UUID()
        var items: [ConfirmVideoRow.Item]
        var repeats: RepeatCheck
    }

    /// Selected videos that would only produce another copy (checked when the confirmation opens).
    private struct RepeatCheck {
        var queued: Set<String> = []       // same settings already waiting: the queue does not add them twice
        var compressed: Set<String> = []   // a finished job already made a copy
        var copies: Set<String> = []       // the video is itself a ReelMemento output
        var isEmpty: Bool { queued.isEmpty && compressed.isEmpty && copies.isEmpty }
    }

    private struct QualityKey: Equatable {
        var selection: Set<String>; var resolution: ResolutionPreset; var codec: OutputCodec; var quality: QualityLevel
    }

    private var profile: CompressionProfile { useDefaults ? settings.profile : custom }

    /// Shows the effective value; edits only ever land in the custom profile (controls are disabled otherwise).
    private func binding<T>(_ keyPath: WritableKeyPath<CompressionProfile, T>) -> Binding<T> {
        Binding(get: { profile[keyPath: keyPath] }, set: { custom[keyPath: keyPath] = $0 })
    }

    var body: some View {
        Form {
            Section {
                if model.selection.isEmpty {
                    Text("Select videos in the Library tab.").foregroundStyle(.secondary)
                    Button("Go to Library") { model.selectedTab = .library }
                } else {
                    LabeledContent("Selected videos", value: "\(model.selection.count)")
                    Button {
                        confirmation = makeConfirmation()
                    } label: {
                        Text("Start Compression").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("startCompression")
                    .disabled(codecAvailable[profile.codec] == false)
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
                Picker("Parameters", selection: $useDefaults) {
                    Text("Settings defaults").tag(true)
                    Text("Custom").tag(false)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Parameters")
            } footer: {
                if useDefaults { Text("Change the defaults in Settings.") }
            }

            Section {
                Group {
                    Picker("Resolution", selection: binding(\.resolution)) {
                        ForEach(ResolutionPreset.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Codec", selection: binding(\.codec)) {
                        ForEach(OutputCodec.allCases) { codec in
                            Text(codec.displayName).tag(codec)
                        }
                    }
                    Picker("Quality", selection: binding(\.quality)) {
                        ForEach(QualityLevel.allCases) { Text($0.label).tag($0) }
                    }
                }
                .disabled(useDefaults)
                Text(profile.quality.summary).font(.footnote).foregroundStyle(.secondary)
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
                Group {
                    Toggle("Strict metadata verification", isOn: binding(\.strictMode))
                    Toggle("Keep favorite status", isOn: binding(\.preserveFavorite))
                    Toggle("Add to the same albums", isOn: binding(\.preserveAlbums))
                }
                .disabled(useDefaults)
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
            }
        }
        .navigationTitle("Compress")
        .sheet(item: $confirmation) { confirmationSheet($0) }
        .task(id: QualityKey(selection: model.selection, resolution: profile.resolution, codec: profile.codec,
                             quality: profile.quality)) {
            await refreshQuality()
        }
        .onChange(of: useDefaults) {
            if !useDefaults { custom = settings.profile }
        }
        .onAppear {
            refreshPreflight()
            if codecAvailable.isEmpty {
                for codec in OutputCodec.allCases { codecAvailable[codec] = CodecSupport.isAvailable(codec) }
            }
        }
        .onChange(of: model.selection) { refreshPreflight() }
    }

    /// Final review of the effective parameters; nothing is queued until the user confirms here.
    private func confirmationSheet(_ confirmation: Confirmation) -> some View {
        let repeats = confirmation.repeats
        return NavigationStack {
            Form {
                Section {
                    LabeledContent("Selected videos", value: "\(model.selection.count)")
                    LabeledContent("Parameter source") {
                        Text(useDefaults ? "Settings defaults" : "Custom")
                    }
                    if !preflight.isEmpty {
                        Label("\(preflight.count) will be skipped as unsupported.", systemImage: "nosign")
                            .foregroundStyle(.orange)
                    }
                }
                Section("Output") {
                    LabeledContent("Resolution") { Text(profile.resolution.label) }
                    LabeledContent("Codec", value: profile.codec.displayName)
                    LabeledContent("Quality") { Text(profile.quality.label) }
                }
                Section("Metadata & Safety") {
                    LabeledContent("Strict metadata verification") { Text(profile.strictMode ? "On" : "Off") }
                    LabeledContent("Keep favorite status") { Text(profile.preserveFavorite ? "On" : "Off") }
                    LabeledContent("Add to the same albums") { Text(profile.preserveAlbums ? "On" : "Off") }
                }
                if !quality.isEmpty {
                    Section {
                        Label("\(quality.count) videos may lose noticeable quality.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        ForEach(qualityLines, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
                    }
                }
                if !repeats.isEmpty {
                    Section {
                        if !repeats.queued.isEmpty {
                            Label("\(repeats.queued.count) videos are already waiting with these settings and won't be added twice.",
                                  systemImage: "arrow.triangle.2.circlepath")
                        }
                        if !repeats.compressed.isEmpty {
                            Label("\(repeats.compressed.count) videos were already compressed; this adds another copy.",
                                  systemImage: "square.on.square")
                        }
                        if !repeats.copies.isEmpty {
                            Label("\(repeats.copies.count) videos are ReelMemento copies; compressing them again lowers quality further.",
                                  systemImage: "exclamationmark.triangle")
                        }
                    }
                    .foregroundStyle(.orange)
                }
                // Every selected video, including ones the Library filters currently hide.
                Section("Videos") {
                    ForEach(confirmation.items) { item in
                        ConfirmVideoRow(item: item, notes: notes(for: item.id, repeats: repeats))
                    }
                }
            }
            .navigationTitle("Confirm Compression")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { self.confirmation = nil }
                        .accessibilityIdentifier("cancelConfirmation")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(quality.isEmpty && repeats.isEmpty ? "Start Compression" : "Compress Anyway") {
                        self.confirmation = nil
                        start()
                    }
                }
            }
        }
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

    private func notes(for id: String, repeats: RepeatCheck) -> [String] {
        var notes: [String] = []
        if let reason = preflight[id] { notes.append(reason) }
        if repeats.queued.contains(id) { notes.append(String(localized: "Already waiting with these settings; won't be added twice.")) }
        if repeats.compressed.contains(id) { notes.append(String(localized: "Already compressed before.")) }
        if repeats.copies.contains(id) { notes.append(String(localized: "This is a ReelMemento copy.")) }
        return notes
    }

    private func makeConfirmation() -> Confirmation {
        let items = model.library.fetchVideos(restrictTo: model.selection).map {
            ConfirmVideoRow.Item(asset: $0, filename: model.library.originalResourceInfo(for: $0.id)?.filename)
        }
        var r = RepeatCheck()
        for id in model.selection {
            if model.queue.hasPendingJob(assetID: id, profile: profile) { r.queued.insert(id) }
            if model.queue.hasCompletedJob(assetID: id) { r.compressed.insert(id) }
            if let name = model.library.originalResourceInfo(for: id)?.filename, VideoSaveService.isOutputFilename(name) {
                r.copies.insert(id)
            }
        }
        return Confirmation(items: items, repeats: r)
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
        useDefaults = true
        model.selectedTab = .activity
    }
}

/// One selected video in the confirmation: what will be compressed, and why it may only add a copy.
struct ConfirmVideoRow: View {
    struct Item: Identifiable {
        let asset: VideoAsset
        let filename: String?
        var id: String { asset.id }
    }

    let item: Item
    let notes: [String]
    @State private var image: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            Color.secondary.opacity(0.15)
                .frame(width: 56, height: 56)
                .overlay {
                    if let image { Image(uiImage: image).resizable().scaledToFill() }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.filename ?? String(localized: "Video")).font(.subheadline).lineLimit(1)
                Text(verbatim: [item.asset.creationDate?.formatted(date: .abbreviated, time: .shortened),
                                Formatters.duration(item.asset.duration)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("confirmVideo")
        // Same size as the Library grid, so the shared thumbnail cache serves both.
        .task(id: item.id) { image = await ThumbnailLoader.shared.thumbnail(for: item.id, side: 220) }
    }
}
