import Foundation
import Observation

/// Pauses compression while the device is hot: at `serious` or worse, and only resumes at `nominal`,
/// so work does not restart the moment the device dips just below the threshold and heat up again.
/// Used between jobs by the queue and between frames by the transcoder, so a long video pauses too.
@MainActor
@Observable
final class ThermalGate {
    private(set) var isPaused = false

    @ObservationIgnored nonisolated let state: @Sendable () -> ProcessInfo.ThermalState
    @ObservationIgnored nonisolated let interval: TimeInterval

    init(state: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
         interval: TimeInterval = 2) {
        self.state = state
        self.interval = interval
    }

    nonisolated static func isTooHot(_ state: ProcessInfo.ThermalState) -> Bool {
        state.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// Between jobs, on the main actor.
    func waitUntilCool() async {
        guard Self.isTooHot(state()) else { return }
        isPaused = true
        while state() != .nominal { try? await Task.sleep(for: .seconds(interval)) }
        isPaused = false
    }

    /// Between two frames, on the transcoder's video pump queue. Blocks that queue (the writer then
    /// stops asking for audio too) until the device has cooled down or the job is cancelled.
    nonisolated func blockUntilCool(isCancelled: () -> Bool) {
        guard Self.isTooHot(state()) else { return }
        // main.async keeps the two updates in order.
        DispatchQueue.main.async { self.isPaused = true }
        while state() != .nominal && !isCancelled() { Thread.sleep(forTimeInterval: interval) }
        DispatchQueue.main.async { self.isPaused = false }
    }
}
