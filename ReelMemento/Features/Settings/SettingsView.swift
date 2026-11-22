import SwiftUI

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Defaults") {
                Picker("Resolution", selection: $settings.resolution) {
                    ForEach(ResolutionPreset.allCases) { Text($0.label).tag($0) }
                }
                Picker("Codec", selection: $settings.codec) {
                    ForEach(OutputCodec.allCases) { Text($0.displayName).tag($0) }
                }
                Picker("Quality", selection: $settings.quality) {
                    ForEach(QualityLevel.allCases) { Text($0.label).tag($0) }
                }
                Text(settings.quality.summary).font(.footnote).foregroundStyle(.secondary)
            }
            Section("Appearance") {
                Picker("Appearance", selection: $settings.appearance) {
                    ForEach(Appearance.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Section {
                Toggle("Strict metadata verification", isOn: $settings.strictMode)
                Toggle("Keep favorite status", isOn: $settings.preserveFavorite)
                Toggle("Add to the same albums", isOn: $settings.preserveAlbums)
                NavigationLink("What is preserved?") { MetadataPolicyView() }
            } header: {
                Text("Metadata")
            }
            Section {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Link(destination: url) {
                        Label("Open ReelMemento in iOS Settings", systemImage: "gear")
                    }
                    .accessibilityIdentifier("openIOSSettings")
                }
            } header: {
                Text("iOS Settings")
            } footer: {
                Text("Change Photos access and language for ReelMemento.")
            }
            Section("Language") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Link(destination: url) {
                        Label("Change app language in iOS Settings", systemImage: "globe")
                    }
                }
            }
            Section("Privacy") {
                Text("All processing happens on this iPhone. ReelMemento has no account, no analytics, no ads and makes no network requests of its own. iCloud Photos may download an original when you compress a video stored in iCloud.")
                    .font(.footnote)
                Text("Exported reports remove GPS coordinates.").font(.footnote)
            }
            Section("About") {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–")
                Text("ReelMemento · 影憶 — Compress Videos. Preserve Memories.").font(.footnote)
            }
            #if DEBUG
            Section("Developer (Debug builds only)") {
                NavigationLink("Synthetic test fixtures") { FixtureToolsView() }
                    .accessibilityIdentifier("fixtureToolsLink")
            }
            #endif
        }
        .navigationTitle("Settings")
    }
}

struct MetadataPolicyView: View {
    var body: some View {
        List {
            Section("Verified in Strict Mode") {
                Text("Capture date and time, and the recorded time zone offset")
                Text("GPS latitude and longitude (and altitude when recorded)")
                Text("Camera make and model")
                Text("Orientation, duration, resolution, codec, audio and playback")
                Text("Creation date and location of the new Photos item")
            }
            Section("Best effort (reported, not required)") {
                Text("Favorite status and album membership")
                Text("Other QuickTime metadata items")
            }
            Section("Expected to change") {
                Text("Resolution, bitrate, file size and encoder details")
                Text("The new Photos item gets its own identifier")
            }
            Section("Not supported yet (skipped with a reason)") {
                Text("HDR and Dolby Vision, ProRes, slow-motion, Cinematic and spatial videos")
                Text("Videos edited in Photos")
                Text("Timed metadata tracks are reported but not copied")
            }
        }
        .navigationTitle("Metadata Policy")
    }
}
