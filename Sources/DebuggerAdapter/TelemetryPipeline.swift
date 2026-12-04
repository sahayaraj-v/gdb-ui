import Foundation
import DebuggerCore

/// Adapter-owned console and wire-telemetry pipeline.
/// Keeps typed `WireTraceRecord` streams strictly separated from debugger/target console streams
/// so high-frequency TX/RX frames never block `@MainActor` or rely on log prefix sniffing.
public final class TelemetryPipeline: @unchecked Sendable {
    private let lock = NSLock()
    private var consoleEntries: [ConsoleEntry] = []
    private var wireTraces: [WireTraceRecord] = []

    private let maxConsoleEntries: Int
    private let maxWireTraces: Int

    public init(maxConsoleEntries: Int = 4_000, maxWireTraces: Int = 2_000) {
        self.maxConsoleEntries = maxConsoleEntries
        self.maxWireTraces = maxWireTraces
    }

    public func reset() {
        lock.lock()
        consoleEntries.removeAll()
        wireTraces.removeAll()
        lock.unlock()
    }

    public func currentConsole() -> [ConsoleEntry] {
        lock.lock()
        defer { lock.unlock() }
        return consoleEntries
    }

    public func currentWireTraces() -> [WireTraceRecord] {
        lock.lock()
        defer { lock.unlock() }
        return wireTraces
    }

    @discardableResult
    public func appendConsole(stream: ConsoleStream, text: String) -> ConsoleEntry? {
        guard !text.isEmpty else { return nil }
        let entry = ConsoleEntry(stream: stream, text: text)
        lock.lock()
        consoleEntries.append(entry)
        if consoleEntries.count > maxConsoleEntries {
            consoleEntries.removeFirst(consoleEntries.count - maxConsoleEntries)
        }
        lock.unlock()
        return entry
    }

    @discardableResult
    public func appendWireTrace(_ trace: WireTraceRecord) -> WireTraceRecord {
        lock.lock()
        wireTraces.append(trace)
        if wireTraces.count > maxWireTraces {
            wireTraces.removeFirst(wireTraces.count - maxWireTraces)
        }
        lock.unlock()
        return trace
    }
}
