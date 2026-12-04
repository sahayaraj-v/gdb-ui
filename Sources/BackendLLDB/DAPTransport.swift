import Foundation
import DebuggerCore

/// Sendable JSON AST for Debug Adapter Protocol (DAP) payloads.
public indirect enum DAPValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([DAPValue])
    case object([String: DAPValue])

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(d)
        case .string(let s): return Int(s)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [DAPValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectValue: [String: DAPValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public subscript(key: String) -> DAPValue? {
        objectValue?[key]
    }

    static func from(jsonObject: Any) -> DAPValue {
        if jsonObject is NSNull { return .null }
        if let num = jsonObject as? NSNumber {
            // Distinguish Bool from Int/Double in Objective-C bridged NSNumber
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            if floor(num.doubleValue) == num.doubleValue && num.doubleValue >= Double(Int.min) && num.doubleValue <= Double(Int.max) {
                return .int(num.intValue)
            }
            return .double(num.doubleValue)
        }
        if let s = jsonObject as? String { return .string(s) }
        if let arr = jsonObject as? [Any] { return .array(arr.map(from(jsonObject:))) }
        if let dict = jsonObject as? [String: Any] {
            var out: [String: DAPValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = from(jsonObject: v)
            }
            return .object(out)
        }
        return .null
    }

    func toJSONObject() -> Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .array(let arr): return arr.map { $0.toJSONObject() }
        case .object(let dict):
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = v.toJSONObject()
            }
            return out
        }
    }
}

public struct DAPResponse: Sendable {
    public let requestSeq: Int
    public let command: String
    public let success: Bool
    public let message: String?
    public let body: [String: DAPValue]

    public var errorMessage: String {
        if let fmt = body["error"]?["format"]?.stringValue, !fmt.isEmpty {
            return fmt
        }
        if let msg = message, !msg.isEmpty {
            return msg
        }
        return "DAP command '\(command)' failed"
    }
}

public struct DAPEvent: Sendable {
    public let event: String
    public let body: [String: DAPValue]
}

/// Manages an `lldb-dap` subprocess with Content-Length framed JSON-RPC over stdio
/// and concurrent request_seq multiplexing.
public actor DAPTransport {
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?

    private var rawStdoutContinuation: AsyncStream<Data>.Continuation?
    private var stdoutPumpTask: Task<Void, Never>?
    private var buffer = Data()

    private var nextSeq: Int = 1
    private var pendingRequests: [Int: CheckedContinuation<DAPResponse, Error>] = [:]
    private let logTraffic: Bool

    private let eventContinuation: AsyncStream<DAPEvent>.Continuation
    public nonisolated let events: AsyncStream<DAPEvent>
    private let wireTraceContinuation: AsyncStream<WireTraceRecord>.Continuation
    public nonisolated let wireTraces: AsyncStream<WireTraceRecord>

    public init(logTraffic: Bool = true) {
        self.logTraffic = logTraffic
        var cont: AsyncStream<DAPEvent>.Continuation!
        self.events = AsyncStream<DAPEvent> { continuation in
            cont = continuation
        }
        self.eventContinuation = cont

        var wireCont: AsyncStream<WireTraceRecord>.Continuation!
        self.wireTraces = AsyncStream<WireTraceRecord> { continuation in
            wireCont = continuation
        }
        self.wireTraceContinuation = wireCont
    }

    public func start(executable: String, arguments: [String] = [], workingDirectory: String? = nil) throws {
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

        let (dataStream, dataCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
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
                Task { await self?.emitStderr(text) }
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

    public func sendRequest(
        _ command: String,
        arguments: [String: DAPValue]? = nil,
        timeoutSeconds: Double = 15.0
    ) async throws -> DAPResponse {
        guard let stdinPipe, process?.isRunning == true else {
            throw BackendError.notConnected
        }

        let seq = nextSeq
        nextSeq += 1

        var payload: [String: DAPValue] = [
            "seq": .int(seq),
            "type": .string("request"),
            "command": .string(command)
        ]
        if let arguments {
            payload["arguments"] = .object(arguments)
        }

        let jsonData = try JSONSerialization.data(withJSONObject: DAPValue.object(payload).toJSONObject(), options: [])
        let header = "Content-Length: \(jsonData.count)\r\n\r\n"
        var wire = Data(header.utf8)
        wire.append(jsonData)

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.timeoutRequest(seq: seq, command: command)
        }
        defer { timeoutTask.cancel() }

        return try await withCheckedThrowingContinuation { continuation in
            pendingRequests[seq] = continuation
            if let text = String(data: jsonData, encoding: .utf8) {
                logWire(direction: ">>>", payload: text)
            }
            do {
                try stdinPipe.fileHandleForWriting.write(contentsOf: wire)
            } catch {
                if let cont = pendingRequests.removeValue(forKey: seq) {
                    cont.resume(throwing: BackendError.protocolError("DAP write failed: \(error.localizedDescription)"))
                }
            }
        }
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
        buffer.removeAll(keepingCapacity: false)
    }

    // MARK: - Content-Length Framing & Dispatch

    private static let headerDelimiter = Data([13, 10, 13, 10]) // \r\n\r\n

    private func handleStdoutData(_ data: Data) {
        buffer.append(data)

        while true {
            guard let headerRange = buffer.range(of: Self.headerDelimiter) else {
                return
            }
            let headerData = buffer.subdata(in: buffer.startIndex..<headerRange.lowerBound)
            guard let headerStr = String(data: headerData, encoding: .utf8) else {
                buffer.removeSubrange(buffer.startIndex..<headerRange.upperBound)
                continue
            }

            var contentLength: Int?
            for line in headerStr.components(separatedBy: "\r\n") {
                let parts = line.split(separator: ":", maxSplits: 1)
                if parts.count == 2 && parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                    contentLength = Int(parts[1].trimmingCharacters(in: .whitespaces))
                }
            }

            guard let length = contentLength, length >= 0 else {
                buffer.removeSubrange(buffer.startIndex..<headerRange.upperBound)
                continue
            }

            let bodyStart = headerRange.upperBound
            let bodyEnd = bodyStart + length
            guard buffer.count >= bodyEnd else {
                return // Wait for remaining body bytes
            }

            let bodyData = buffer.subdata(in: bodyStart..<bodyEnd)
            buffer.removeSubrange(buffer.startIndex..<bodyEnd)

            if let rawText = String(data: bodyData, encoding: .utf8) {
                logWire(direction: "<<<", payload: rawText)
            }

            guard let rawObj = try? JSONSerialization.jsonObject(with: bodyData, options: []),
                  let dict = DAPValue.from(jsonObject: rawObj).objectValue,
                  let msgType = dict["type"]?.stringValue
            else { continue }

            dispatch(type: msgType, message: dict)
        }
    }

    private func dispatch(type: String, message: [String: DAPValue]) {
        switch type {
        case "response":
            guard let reqSeq = message["request_seq"]?.intValue else { return }
            let command = message["command"]?.stringValue ?? ""
            let success = message["success"]?.boolValue ?? false
            let msg = message["message"]?.stringValue
            let body = message["body"]?.objectValue ?? [:]
            let response = DAPResponse(
                requestSeq: reqSeq,
                command: command,
                success: success,
                message: msg,
                body: body
            )
            if let cont = pendingRequests.removeValue(forKey: reqSeq) {
                cont.resume(returning: response)
            }

        case "event":
            let name = message["event"]?.stringValue ?? ""
            let body = message["body"]?.objectValue ?? [:]
            eventContinuation.yield(DAPEvent(event: name, body: body))

        default:
            break
        }
    }

    private func timeoutRequest(seq: Int, command: String) {
        guard let cont = pendingRequests.removeValue(forKey: seq) else { return }
        logWire(direction: "!!!", payload: "Timed out waiting for DAP '\(command)' (seq \(seq))")
        cont.resume(throwing: BackendError.commandFailed(
            command: command,
            message: "Timed out waiting for LLDB DAP response"
        ))
    }

    private func logWire(direction: String, payload: String) {
        guard logTraffic else { return }
        let clean = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let dir: WireDirection = (direction == ">>>") ? .outbound : ((direction == "<<<") ? .inbound : .error)
        let summary = clean.count > 120 ? String(clean.prefix(120)) + "…" : clean
        wireTraceContinuation.yield(WireTraceRecord(
            wireProtocol: .lldbDAP,
            direction: dir,
            summary: summary,
            rawPayload: clean
        ))
        let preview = clean.count > 4_000 ? String(clean.prefix(4_000)) + " … [truncated]" : clean
        Task.detached(priority: .utility) {
            let spans = LogPrettyFormatter.formatDAP(direction: direction, payload: preview)
            print(LogPrettyFormatter.renderANSI(spans))
            fflush(stdout)
        }
    }

    private func emitStderr(_ text: String) {
        let clean = text.trimmingCharacters(in: .newlines)
        guard !clean.isEmpty else { return }
        if logTraffic {
            let spans = LogPrettyFormatter.formatStderr(source: .lldb, text: clean)
            print(LogPrettyFormatter.renderANSI(spans))
            fflush(stdout)
        }
        eventContinuation.yield(DAPEvent(event: "output", body: [
            "category": .string("stderr"),
            "output": .string("[DAP stderr] \(clean)\n")
        ]))
    }

    private func handleTermination(status: Int32) {
        failAllPending(with: BackendError.notConnected)
        eventContinuation.yield(DAPEvent(event: "terminated", body: [
            "reason": .string("lldb-dap exited with status \(status)")
        ]))
        process = nil
    }

    private func failAllPending(with error: Error) {
        let pending = pendingRequests
        pendingRequests.removeAll()
        for (_, cont) in pending {
            cont.resume(throwing: error)
        }
    }
}
