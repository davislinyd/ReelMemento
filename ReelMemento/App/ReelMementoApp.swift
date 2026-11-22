import SwiftUI

@main
struct ReelMementoApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(model.settings)
                .environment(model.queue)
                .preferredColorScheme(model.settings.appearance.colorScheme)
                .task {
                    await model.queue.restore()
                    // Links from jobs finished before copy records existed.
                    model.queue.jobs.forEach(model.copyIndex.record)
                    #if DEBUG
                    await FixtureHarness.shared.handleLaunch(model: model)
                    #endif
                }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(ConversionQueue.self) private var queue

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.selectedTab) {
            NavigationStack(path: $model.libraryPath) { LibraryView() }
                .tabItem { Label("Library", systemImage: "photo.on.rectangle") }
                .tag(AppTab.library)
            NavigationStack { CompressionView() }
                .tabItem { Label("Compress", systemImage: "arrow.down.right.and.arrow.up.left") }
                .tag(AppTab.compress)
                .badge(model.selection.count)
            NavigationStack { ActivityView() }
                .tabItem { Label("Activity", systemImage: "list.bullet.rectangle") }
                .tag(AppTab.activity)
                .badge(queue.jobs.filter { !$0.state.isTerminal }.count)
            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
    }
}
