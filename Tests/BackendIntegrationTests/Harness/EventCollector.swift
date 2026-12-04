import Foundation
import DebuggerCore

/// Async collector over `DebuggerBackend.events` for deterministic awaiting of stops, exits, and wire logs.
actor EventCollector {
    private var stopQueue: [StopInfo] = []
    private var stopWaiters: [(reason: StopReason?, cont: CheckedContinuation<StopInfo, Error>)] = []
    private var runningCount: Int = 0
    private var consoleBuffer: String = ""
    private var pumpTask: Task<Void, Never>?
    private var isStopped: Bool = false

    init(backend: any DebuggerBackend) {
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

        let token = UUID()
        _ = token

        return try await withThrowingTaskGroup(of: StopInfo.self) { group in
            group.addTask {
                try await self.waitForStop(reason: expectedReason)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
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

    private func waitForStop(reason expectedReason: StopReason?) async throws -> StopInfo {
        if let idx = stopQueue.firstIndex(where: { expectedReason == nil || $0.reason == expectedReason }) {
            return stopQueue.remove(at: idx)
        }
        return try await withCheckedThrowingContinuation { cont in
            stopWaiters.append((expectedReason, cont))
        }
    }

    private func tailConsole(maxChars: Int) -> String {
        if consoleBuffer.count <= maxChars { return consoleBuffer }
        return String(consoleBuffer.suffix(maxChars))
    }

    private func ingest(_ event: DebugEvent) {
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
        case .error(let msg):
            consoleBuffer.append("[EVENT ERROR] \(msg)\n")
        case .disconnected(let reason):
            if let reason {
                consoleBuffer.append("[DISCONNECTED] \(reason)\n")
            }
        default:
            break
        }
    }
}
