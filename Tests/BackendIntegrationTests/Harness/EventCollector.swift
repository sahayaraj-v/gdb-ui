import Foundation
import DebuggerCore

/// Async collector over `DebuggerDriver.events` for deterministic awaiting of stops, exits, and wire logs.
actor EventCollector {
    private var stopQueue: [StopInfo] = []
    private var stopWaiters: [(id: UUID, reason: StopReason?, cont: CheckedContinuation<StopInfo, Error>)] = []
    private var cancelledWaiterIDs: Set<UUID> = []
    private var runningCount: Int = 0
    private var consoleBuffer: String = ""
    private var pumpTask: Task<Void, Never>?
    private var isStopped: Bool = false

    init(backend: any DebuggerDriver) {
        let stream = backend.events
        let task = Task { [weak self] in
            for await event in stream {
                guard let self else { break }
                await self.ingest(event)
            }
        }
        Task { [weak self] in
            await self?.setPumpTask(task)
        }
    }

    private func setPumpTask(_ task: Task<Void, Never>) {
        if isStopped {
            task.cancel()
            return
        }
        pumpTask?.cancel()
        pumpTask = task
    }

    func stop() {
        isStopped = true
        pumpTask?.cancel()
        pumpTask = nil
        let pending = stopWaiters
        stopWaiters.removeAll()
        cancelledWaiterIDs.removeAll()
        for entry in pending {
            entry.cont.resume(throwing: BackendError.cancelled)
        }
    }

    func clearPendingStops() {
        stopQueue.removeAll()
    }

    func consoleSnapshot() -> String {
        consoleBuffer
    }

    func awaitStopped(
        reason expectedReason: StopReason? = nil,
        timeoutSeconds: Double = 12.0
    ) async throws -> StopInfo {
        if let idx = stopQueue.firstIndex(where: { expectedReason == nil || $0.reason == expectedReason }) {
            return stopQueue.remove(at: idx)
        }

        let waiterID = UUID()

        return try await withThrowingTaskGroup(of: StopInfo.self) { group in
            group.addTask {
                try await withTaskCancellationHandler {
                    try await self.registerWaiter(reason: expectedReason, waiterID: waiterID)
                } onCancel: {
                    Task { await self.cancelWaiter(id: waiterID) }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                await self.cancelWaiter(id: waiterID)
                let logTail = await self.tailConsole(maxChars: 1500)
                throw NSError(domain: "EventCollector", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "Timed out after \(timeoutSeconds)s waiting for stop(\(expectedReason?.rawValue ?? "any")). Recent console:\n\(logTail)"
                ])
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    func awaitExited(timeoutSeconds: Double = 12.0) async throws -> StopInfo {
        try await awaitStopped(reason: .exited, timeoutSeconds: timeoutSeconds)
    }

    private func registerWaiter(reason expectedReason: StopReason?, waiterID: UUID) async throws -> StopInfo {
        if Task.isCancelled || cancelledWaiterIDs.remove(waiterID) != nil {
            throw CancellationError()
        }
        if let idx = stopQueue.firstIndex(where: { expectedReason == nil || $0.reason == expectedReason }) {
            return stopQueue.remove(at: idx)
        }
        return try await withCheckedThrowingContinuation { cont in
            stopWaiters.append((waiterID, expectedReason, cont))
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = stopWaiters.firstIndex(where: { $0.id == id }) {
            let entry = stopWaiters.remove(at: idx)
            entry.cont.resume(throwing: CancellationError())
        } else {
            cancelledWaiterIDs.insert(id)
        }
    }

    private func tailConsole(maxChars: Int) -> String {
        if consoleBuffer.count <= maxChars { return consoleBuffer }
        return String(consoleBuffer.suffix(maxChars))
    }

    private func ingest(_ event: DriverEvent) {
        switch event {
        case .stopped(let info):
            if let waiterIdx = stopWaiters.firstIndex(where: { $0.reason == nil || $0.reason == info.reason }) {
                let entry = stopWaiters.remove(at: waiterIdx)
                entry.cont.resume(returning: info)
            } else {
                stopQueue.append(info)
            }
        case .running:
            runningCount += 1
        case .consoleOutput(_, let text):
            consoleBuffer.append(text)
            if consoleBuffer.count > 64_000 {
                consoleBuffer.removeFirst(consoleBuffer.count - 48_000)
            }
        case .error(let notice):
            consoleBuffer.append("[EVENT ERROR] [\(notice.title)] \(notice.message)\n")
        case .disconnected(let reason):
            if let reason {
                consoleBuffer.append("[DISCONNECTED] \(reason)\n")
            }
        default:
            break
        }
    }
}
