import Foundation

/// Keep one render in flight and one replaceable pending input. Continuous
/// gestures must not cancel every frame before the user can see it.
@MainActor
final class LatestRenderScheduler<Input: Sendable, Output: Sendable> {
    private let render: @Sendable (Input) async throws -> Output
    private let completed: @MainActor (Input, Result<Output, Error>) -> Void
    private let minimumInterval: Duration
    private var pending: Input?
    private var worker: Task<Void, Never>?
    private var epoch = 0

    init(minimumInterval: Duration = .milliseconds(16),
         render: @escaping @Sendable (Input) async throws -> Output,
         completed: @escaping @MainActor (Input, Result<Output, Error>) -> Void) {
        self.minimumInterval = minimumInterval
        self.render = render
        self.completed = completed
    }

    func submit(_ input: Input) {
        pending = input
        guard worker == nil else { return }
        let currentEpoch = epoch
        worker = Task { [weak self] in
            guard let self else { return }
            defer { if self.epoch == currentEpoch { self.worker = nil } }
            while let input = self.pending {
                self.pending = nil
                let started = ContinuousClock.now
                do {
                    let output = try await self.render(input)
                    try Task.checkCancellation()
                    guard self.epoch == currentEpoch else { return }
                    self.completed(input, .success(output))
                } catch is CancellationError {
                    guard self.epoch == currentEpoch, !Task.isCancelled else { return }
                } catch {
                    guard self.epoch == currentEpoch, !Task.isCancelled else { return }
                    self.completed(input, .failure(error))
                }
                guard self.epoch == currentEpoch, !Task.isCancelled else { return }
                // Throttle starts, not input events. A fresh event never restarts
                // this clock, and a slow render incurs no additional delay.
                let remaining = self.minimumInterval - started.duration(to: .now)
                if self.pending != nil, remaining > .zero {
                    do { try await Task.sleep(for: remaining) } catch { return }
                }
            }
        }
    }

    /// Photo switches and invalidated contexts discard both running and pending work.
    func cancel() {
        epoch &+= 1
        pending = nil
        worker?.cancel()
        worker = nil
    }
}

struct PreviewRenderRequest: Sendable {
    let generation: Int
    let url: URL
    let state: EditState
    let quality: PreviewQuality
    let bypassCreative: Bool
}
