import SwiftUI

struct ActivityView: View {
    @Environment(ConversionQueue.self) private var queue
    @Environment(AppModel.self) private var model
    @State private var confirmRetry: UUID?

    var body: some View {
        List {
            #if DEBUG
            if model.fixtureGuard.enabled, !FixtureHarness.shared.status.isEmpty {
                Text(FixtureHarness.shared.status)
                    .font(.caption.monospaced())
                    .accessibilityIdentifier("fixtureSuiteStatus")
            }
            #endif
            if queue.heldCount > 0 {
                Section {
                    Label("\(queue.heldCount) videos are paused. Resume to compress them, or cancel the ones you no longer need.",
                          systemImage: "pause.circle")
                    Button("Resume") { queue.resumeHeld() }
                        .accessibilityIdentifier("resumeHeldJobs")
                }
            }
            if queue.isWaitingForThermal {
                Label("Paused while your iPhone cools down.", systemImage: "thermometer.high")
                    .foregroundStyle(.orange)
            }
            if ProcessInfo.processInfo.isLowPowerModeEnabled, queue.isRunning {
                Label("Low Power Mode is on. Compression may be slower; keep ReelMemento open until it finishes.",
                      systemImage: "battery.25percent")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if queue.isRunning {
                if #available(iOS 26, *) {
                    Label("You can switch to other apps while compressing. If iOS stops the work, the current video restarts safely and the rest wait until you tap Resume.",
                          systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Label("Keep ReelMemento open while compressing. If iOS suspends the app, the current video restarts safely next time.",
                          systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if queue.jobs.isEmpty {
                ContentUnavailableView("No Activity", systemImage: "tray",
                                       description: Text("Compressed videos and their verification results appear here."))
            }
            let active = queue.jobs.filter { !$0.state.isTerminal }
            let finished = queue.jobs.filter { $0.state.isTerminal }.sorted { $0.updatedAt > $1.updatedAt }
            if !active.isEmpty {
                Section("In Progress") {
                    ForEach(active) { JobRow(job: $0, isActive: $0.id == queue.activeJobID, onRetry: retry) }
                }
            }
            if !finished.isEmpty {
                Section("Finished") {
                    ForEach(finished) { job in
                        NavigationLink(value: job.id) {
                            JobRow(job: job, isActive: false, onRetry: retry)
                        }
                        .accessibilityIdentifier("finishedJob-\(job.state.rawValue)")
                        .swipeActions {
                            Button("Remove", role: .destructive) { queue.remove(job.id) }
                        }
                    }
                }
            }
        }
        .navigationTitle("Activity")
        .navigationDestination(for: UUID.self) { id in VerificationReportView(jobID: id) }
        .toolbar {
            if queue.jobs.contains(where: { $0.state.isTerminal }) {
                Button("Clear Finished") { queue.clearFinished() }
            }
        }
        .confirmationDialog("Possible duplicate", isPresented: Binding(get: { confirmRetry != nil }, set: { if !$0 { confirmRetry = nil } }),
                            titleVisibility: .visible) {
            Button("Retry Anyway") { if let id = confirmRetry { queue.retry(id) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The app stopped while saving this video. Check Photos for an existing compressed copy before retrying.")
        }
    }

    private func retry(_ id: UUID) {
        if queue.retryNeedsConfirmation(id) { confirmRetry = id } else { queue.retry(id) }
    }
}

struct JobRow: View {
    let job: ConversionJob
    let isActive: Bool
    let onRetry: (UUID) -> Void
    @Environment(ConversionQueue.self) private var queue
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: job.state.symbol).foregroundStyle(job.state.tint)
                Text(job.sourceFilename ?? String(localized: "Video")).font(.headline).lineLimit(1)
                Spacer()
                Text(job.state.label).font(.subheadline).foregroundStyle(job.state.tint)
            }
            if isActive, job.state == .transcoding || job.state == .fetchingOriginal {
                ProgressView(value: job.stageProgress)
                    .accessibilityLabel(Text(job.state.label))
            } else if isActive {
                ProgressView().controlSize(.small)
            }
            if isActive {
                ResourceUsageView()
            }
            if let reason = job.unsupportedReason {
                Text(reason).font(.footnote).foregroundStyle(.secondary)
            } else if let error = job.error, job.state != .cancelled {
                Text(error.message).font(.footnote).foregroundStyle(.secondary)
            }
            if let r = job.report, job.state.isTerminal, let saved = r.bytesSaved {
                Text("\(Formatters.bytes(r.originalFileSize)) → \(Formatters.bytes(r.outputFileSize)) · saved \(Formatters.bytes(saved))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if job.state.isTerminal, job.outputAssetID != nil, let date = job.report?.source.photos?.creationDate {
                Text("Captured \(date.formatted(date: .abbreviated, time: .shortened)). When Photos sorts by date captured, the copy is next to the original.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            HStack {
                if job.state.isCancellable {
                    Button("Cancel", role: .destructive) { queue.cancel(job.id) }.buttonStyle(.bordered)
                }
                if job.state.canRetry {
                    Button("Retry") { onRetry(job.id) }.buttonStyle(.bordered)
                }
                if job.state.isTerminal, let id = job.outputAssetID {
                    Button("Show in Library", systemImage: "photo.on.rectangle") { model.showInLibrary(id) }
                        .buttonStyle(.bordered)
                }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }
}

/// This app's CPU and memory use while a job runs. Sampled once a second only while visible;
/// nothing is stored.
struct ResourceUsageView: View {
    @State private var usage: ResourceUsage?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let usage {
                Text("App usage: CPU \(percent(usage.cpu)) · Memory \(percent(usage.memory)) (\(usage.memoryBytes.formatted(.byteCount(style: .memory))))")
                    .monospacedDigit()
            }
            Text("GPU usage isn't available on iOS. Encoding runs on the dedicated media engine.")
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .task {
            while !Task.isCancelled {
                usage = ResourceUsage.current()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func percent(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0)))
    }
}
