import Foundation
import DebuggerCore

public struct MI3CommandResponse: Sendable {
    public let resultClass: String
    public let results: [String: MI3Value]
    public let capturedConsole: String

    public init(resultClass: String, results: [String: MI3Value], capturedConsole: String = "") {
        self.resultClass = resultClass
        self.results = results
        self.capturedConsole = capturedConsole
    }

    public var isError: Bool { resultClass == "error" }
    public var errorMessage: String {
        results["msg"]?.stringValue ?? "Unknown GDB/MI3 error"
    }
}

/// Manages a GDB subprocess (local cross-GDB or SSH GDB) with strictly FIFO stdout framing
/// and serialized tokenized MI3 command execution so large (>4KB) responses never scramble or race.
public actor MI3Transport {
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?

    private var rawStdoutContinuation: AsyncStream<Data>.Continuation?
    private var stdoutPumpTask: Task<Void, Never>?

    private var nextToken: UInt64 = 1
    private var activeToken: UInt64?
    private var activeContinuation: CheckedContinuation<MI3CommandResponse, Error>?
    private var captureActiveConsole: Bool = false
    private var captureBuffer: String = ""
    private var commandWaiters: [CheckedContinuation<Void, Error>] = []

    private var lineBuffer = Data()
    private let parser = MI3Parser()
    private let logTraffic: Bool

    private let recordContinuation: AsyncStream<MI3Record>.Continuation
    public nonisolated let records: AsyncStream<MI3Record>
    private let wireTraceContinuation: AsyncStream<WireTraceRecord>.Continuation
    public nonisolated let wireTraces: AsyncStream<WireTraceRecord>

    public init(logTraffic: Bool = true) {
        self.logTraffic = logTraffic
        var cont: AsyncStream<MI3Record>.Continuation!
        self.records = AsyncStream<MI3Record> { continuation in
            cont = continuation
        }
        self.recordContinuation = cont

        var wireCont: AsyncStream<WireTraceRecord>.Continuation!
        self.wireTraces = AsyncStream<WireTraceRecord> { continuation in
            wireCont = continuation
        }
        self.wireTraceContinuation = wireCont
    }

    public func start(executable: String, arguments: [String], workingDirectory: String?) throws {
        guard process == nil else {
            throw BackendError.alreadyConnected
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let cwd = workingDirectory, !cwd.isEmpty {
            proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Strictly FIFO ordered stream of stdout byte chunks (eliminates Task reordering corruption)
        var dataCont: AsyncStream<Data>.Continuation!
        let dataStream = AsyncStream<Data>(bufferingPolicy: .unbounded) { continuation in
            dataCont = continuation
        }
        self.rawStdoutContinuation = dataCont

        self.stdoutPumpTask = Task { [weak self] in
            for await chunk in dataStream {
                await self?.handleStdoutData(chunk)
            }
        }

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                dataCont.finish()
                return
            }
            dataCont.yield(data)
        }

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8) {
                Task { await self?.emitLog(text) }
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            dataCont.finish()
            Task { await self?.handleTermination(status: terminated.terminationStatus) }
        }

        do {
            try proc.run()
        } catch {
            dataCont.finish()
            stdoutPumpTask?.cancel()
            stdoutPumpTask = nil
            throw BackendError.launchFailed("\(executable): \(error.localizedDescription)")
        }

        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
    }

    /// Sends an MI3 command serialized in FIFO order with a safety timeout so GDB never deadlocks the UI.
    public func send(
        _ command: String,
        captureConsole: Bool = false,
        timeoutSeconds: Double = 15.0
    ) async throws -> MI3CommandResponse {
        // Wait until any previous in-flight command finishes
        while activeToken != nil {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                commandWaiters.append(waiter)
            }
        }

        guard let stdinPipe, process?.isRunning == true else {
            resumeNextWaiter()
            throw BackendError.notConnected
        }

        let token = nextToken
        nextToken &+= 1
        activeToken = token
        captureActiveConsole = captureConsole
        captureBuffer = ""

        let wireLine = "\(token)\(command)\n"

        // Safety timeout guard
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.timeoutCommand(token: token, command: command)
        }

        defer {
            timeoutTask.cancel()
        }

        return try await withCheckedThrowingContinuation { continuation in
            activeContinuation = continuation
            if let data = wireLine.data(using: .utf8) {
                do {
                    self.logWire(direction: ">>>", line: "\(token)\(command)")
                    try stdinPipe.fileHandleForWriting.write(contentsOf: data)
                } catch {
                    self.finishActiveCommand(throwing: BackendError.protocolError("Write failed: \(error.localizedDescription)"))
                }
            } else {
                self.finishActiveCommand(throwing: BackendError.protocolError("Failed to UTF-8 encode command"))
            }
        }
    }

    public func sendInterruptSignal() {
        process?.interrupt()
    }

    public func stop() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        rawStdoutContinuation?.finish()
        rawStdoutContinuation = nil
        stdoutPumpTask?.cancel()
        stdoutPumpTask = nil

        if let proc = process {
            proc.terminationHandler = nil
            if proc.isRunning, let data = "-gdb-exit\n".data(using: .utf8) {
                logWire(direction: ">>>", line: "-gdb-exit")
                try? stdinPipe?.fileHandleForWriting.write(contentsOf: data)
            }
            try? stdinPipe?.fileHandleForWriting.close()
            if proc.isRunning {
                proc.terminate()
            }
        }

        failAllPending(with: BackendError.cancelled)
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        lineBuffer.removeAll(keepingCapacity: false)
    }

    private func handleStdoutData(_ data: Data) {
        lineBuffer.append(data)
        while let newlineIndex = lineBuffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<newlineIndex)
            lineBuffer.removeSubrange(lineBuffer.startIndex...newlineIndex)
            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            let record = parser.parseLine(line)
            if record != .prompt {
                logWire(direction: "<<<", line: line)
            }
            dispatch(record)
        }
    }

    private func dispatch(_ record: MI3Record) {
        switch record {
        case .result(let token, let resultClass, let results):
            if let activeToken, token == activeToken {
                let captured = captureActiveConsole ? captureBuffer : ""
                let response = MI3CommandResponse(
                    resultClass: resultClass,
                    results: results,
                    capturedConsole: captured
                )
                finishActiveCommand(returning: response)
            } else {
                recordContinuation.yield(record)
            }
        case .consoleStream(let text):
            if captureActiveConsole {
                captureBuffer.append(text)
                return
            }
            recordContinuation.yield(record)
        case .prompt:
            break
        default:
            recordContinuation.yield(record)
        }
    }

    private func timeoutCommand(token: UInt64, command: String) {
        guard activeToken == token else { return }
        logWire(direction: "!!!", line: "Timed out waiting for token \(token): \(command)")
        finishActiveCommand(throwing: BackendError.commandFailed(
            command: command,
            message: "Timed out waiting for GDB/MI3 response"
        ))
    }

    private func finishActiveCommand(returning response: MI3CommandResponse) {
        let cont = activeContinuation
        activeContinuation = nil
        activeToken = nil
        captureActiveConsole = false
        captureBuffer = ""
        cont?.resume(returning: response)
        resumeNextWaiter()
    }

    private func finishActiveCommand(throwing error: Error) {
        let cont = activeContinuation
        activeContinuation = nil
        activeToken = nil
        captureActiveConsole = false
        captureBuffer = ""
        cont?.resume(throwing: error)
        resumeNextWaiter()
    }

    private func resumeNextWaiter() {
        if !commandWaiters.isEmpty {
            let next = commandWaiters.removeFirst()
            next.resume()
        }
    }

    private func logWire(direction: String, line: String) {
        guard logTraffic else { return }
        let clean = line.trimmingCharacters(in: .newlines)
        guard !clean.isEmpty else { return }
        let dir: WireDirection = (direction == ">>>") ? .outbound : ((direction == "<<<") ? .inbound : .error)
        let summary = clean.count > 120 ? String(clean.prefix(120)) + "…" : clean
        wireTraceContinuation.yield(WireTraceRecord(
            wireProtocol: .gdbMI3,
            direction: dir,
            summary: summary,
            rawPayload: clean
        ))
        let preview = clean.count > 4_000 ? String(clean.prefix(4_000)) + " … [truncated]" : clean
        Task.detached(priority: .utility) {
            let spans = LogPrettyFormatter.formatMI3(direction: direction, line: preview)
            print(LogPrettyFormatter.renderANSI(spans))
            fflush(stdout)
        }
    }

    private func emitLog(_ text: String) {
        let clean = text.trimmingCharacters(in: .newlines)
        guard !clean.isEmpty else { return }
        if logTraffic {
            let spans = LogPrettyFormatter.formatStderr(source: .gdb, text: clean)
            print(LogPrettyFormatter.renderANSI(spans))
            fflush(stdout)
        }
        recordContinuation.yield(.logStream("[MI3 stderr] \(clean)\n"))
    }

    private func handleTermination(status: Int32) {
        failAllPending(with: BackendError.notConnected)
        recordContinuation.yield(.logStream("[gdb exited with status \(status)]\n"))
        recordContinuation.yield(.notifyAsync(token: nil, asyncClass: "gdb-exited", results: ["status": .string("\(status)")]))
        process = nil
    }

    private func failAllPending(with error: Error) {
        if let cont = activeContinuation {
            activeContinuation = nil
            activeToken = nil
            captureActiveConsole = false
            captureBuffer = ""
            cont.resume(throwing: error)
        }
        let waiters = commandWaiters
        commandWaiters.removeAll()
        for w in waiters {
            w.resume(throwing: error)
        }
    }
}
