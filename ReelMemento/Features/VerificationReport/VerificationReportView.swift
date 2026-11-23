import SwiftUI

struct VerificationReportView: View {
    let jobID: UUID
    @Environment(ConversionQueue.self) private var queue
    @State private var exportURL: URL?
    @State private var showOnlyProblems = false

    var body: some View {
        if let job = queue.job(jobID) {
            List {
                summary(job)
                if let report = job.report {
                    sizes(report)
                    Section {
                        Toggle("Show only differences", isOn: $showOnlyProblems)
                    }
                    ForEach([VerificationLevel.file, .photosAsset, .importedFile], id: \.self) { level in
                        let rows = report.results.filter { $0.level == level && (!showOnlyProblems || !$0.status.isAcceptable) }
                        if !rows.isEmpty {
                            Section {
                                ForEach(rows) { ResultRow(row: $0) }
                            } header: {
                                Text(level.label)
                            }
                        }
                    }
                    let notes = report.writeDecisions.filter { $0.disposition != .written }
                    if !notes.isEmpty {
                        Section("Not Copied") {
                            ForEach(Array(notes.enumerated()), id: \.offset) { _, d in
                                VStack(alignment: .leading) {
                                    Text(d.identifier).font(.caption.monospaced())
                                    Text(d.reason ?? d.disposition.rawValue).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Verification")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let exportURL {
                    ShareLink(item: exportURL) { Label("Export Report", systemImage: "square.and.arrow.up") }
                }
            }
            .task(id: job.updatedAt) { exportURL = writeSanitizedReport(job) }
            .onDisappear {
                // The export copy only exists for the share sheet; `.task` writes it again on return.
                if let exportURL { try? FileManager.default.removeItem(at: exportURL) }
                exportURL = nil
            }
        } else {
            ContentUnavailableView("Job Not Found", systemImage: "questionmark")
        }
    }

    @ViewBuilder
    private func summary(_ job: ConversionJob) -> some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: job.state.symbol).font(.largeTitle).foregroundStyle(job.state.tint)
                VStack(alignment: .leading) {
                    Text(job.state.label).font(.title3.bold())
                    Text(job.sourceFilename ?? "").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if let reason = job.unsupportedReason {
                Text(reason)
            }
            if let error = job.error {
                Text(error.message)
                if let tech = error.technicalDetail {
                    Text(tech).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            if let report = job.report {
                let problems = report.results.filter { !$0.status.isAcceptable }
                let required = problems.filter(\.required)
                Text(verdictText(job: job, problems: problems.count, required: required.count))
                    .font(.footnote)
            }
            if job.state == .completedVerified {
                Label("Your original video is still in Photos. You can review it there; ReelMemento deletes an original only when you choose to in the Library.",
                      systemImage: "lock.shield")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func verdictText(job: ConversionJob, problems: Int, required: Int) -> String {
        if job.report?.outcome == nil { return String(localized: "Verification has not run yet.") }
        if problems == 0 { return String(localized: "All checks passed. Every value shown was read back from the new file and the new Photos item.") }
        if required > 0 { return String(localized: "\(required) required checks failed and \(problems - required) other differences were found.") }
        return String(localized: "\(problems) optional values differ. Required checks passed.")
    }

    @ViewBuilder
    private func sizes(_ r: MetadataVerificationReport) -> some View {
        Section("File Size") {
            LabeledContent("Original", value: Formatters.bytes(r.originalFileSize))
            LabeledContent("Compressed", value: Formatters.bytes(r.outputFileSize))
            if let saved = r.bytesSaved, let ratio = r.compressionRatio {
                LabeledContent("Saved", value: Formatters.bytes(saved))
                LabeledContent("Compressed size", value: ratio.formatted(.percent.precision(.fractionLength(0))))
            } else if r.outputFileSize != nil {
                Label("The compressed file is not smaller than the original.", systemImage: "info.circle")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func writeSanitizedReport(_ job: ConversionJob) -> URL? {
        guard let report = job.report, let data = try? report.exportJSON(sanitize: true) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ReelMemento-Report-\(job.id.uuidString.prefix(8)).json")
        do { try data.write(to: url, options: .atomic); return url } catch { return nil }
    }
}

struct ResultRow: View {
    let row: MetadataComparisonResult

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if row.field == .additionalMetadata, let key = row.key {
                    Text(key).font(.caption.monospaced()).lineLimit(2)
                } else {
                    Text(row.field.label).font(.subheadline.bold())
                }
                if row.required {
                    Text("Required").font(.caption2).padding(.horizontal, 4)
                        .background(.secondary.opacity(0.2), in: Capsule())
                }
                Spacer()
                Label(row.status.label, systemImage: row.status.symbol)
                    .font(.caption).foregroundStyle(row.status.tint)
            }
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                GridRow {
                    Text("Original").font(.caption).foregroundStyle(.secondary)
                    Text(row.original ?? "—").font(.caption).textSelection(.enabled)
                }
                GridRow {
                    Text("Converted").font(.caption).foregroundStyle(.secondary)
                    Text(row.converted ?? "—").font(.caption).textSelection(.enabled)
                }
            }
            if let detail = row.detail {
                Text(detail).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
