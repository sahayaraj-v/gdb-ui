import Foundation
import Network
import DebuggerCore

/// Target JVM identifier widths queried via `VirtualMachine.IDSizes` (CmdSet 1, Cmd 7).
public struct JDWPIDSizes: Sendable, Equatable {
    public var fieldIDSize: Int
    public var methodIDSize: Int
    public var objectIDSize: Int
    public var referenceTypeIDSize: Int
    public var frameIDSize: Int

    public init(
        fieldIDSize: Int = 8,
        methodIDSize: Int = 8,
        objectIDSize: Int = 8,
        referenceTypeIDSize: Int = 8,
        frameIDSize: Int = 8
    ) {
        self.fieldIDSize = fieldIDSize
        self.methodIDSize = methodIDSize
        self.objectIDSize = objectIDSize
        self.referenceTypeIDSize = referenceTypeIDSize
        self.frameIDSize = frameIDSize
    }
}

/// Big-endian binary encoder for JDWP command payloads.
public struct JDWPWriter: Sendable {
    public private(set) var data = Data()

    public init() {}

    public mutating func writeByte(_ v: UInt8) {
        data.append(v)
    }

    public mutating func writeInt16(_ v: Int16) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public mutating func writeUInt16(_ v: UInt16) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public mutating func writeInt32(_ v: Int32) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public mutating func writeUInt32(_ v: UInt32) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public mutating func writeUInt64(_ v: UInt64) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public mutating func writeID(_ value: UInt64, size: Int) {
        let clamped = max(1, min(8, size))
        for shift in stride(from: (clamped - 1) * 8, through: 0, by: -8) {
            data.append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
    }

    public mutating func writeString(_ str: String) {
        let utf8 = Data(str.utf8)
        writeUInt32(UInt32(utf8.count))
        data.append(utf8)
    }
}

/// Big-endian binary decoder for JDWP reply & event payloads.
public struct JDWPReader: Sendable {
    private let data: Data
    public private(set) var offset: Int = 0

    public init(_ data: Data) {
        self.data = data
    }

    public var remaining: Int { max(0, data.count - offset) }

    public mutating func readByte() throws -> UInt8 {
        guard offset < data.count else { throw BackendError.protocolError("JDWP unexpected EOF reading byte") }
        let v = data[data.startIndex + offset]
        offset += 1
        return v
    }

    public mutating func readUInt16() throws -> UInt16 {
        guard offset + 2 <= data.count else { throw BackendError.protocolError("JDWP unexpected EOF reading u16") }
        let b0 = UInt16(data[data.startIndex + offset])
        let b1 = UInt16(data[data.startIndex + offset + 1])
        offset += 2
        return (b0 << 8) | b1
    }

    public mutating func readInt16() throws -> Int16 {
        Int16(bitPattern: try readUInt16())
    }

    public mutating func readUInt32() throws -> UInt32 {
        guard offset + 4 <= data.count else { throw BackendError.protocolError("JDWP unexpected EOF reading u32") }
        var v: UInt32 = 0
        for i in 0..<4 {
            v = (v << 8) | UInt32(data[data.startIndex + offset + i])
        }
        offset += 4
        return v
    }

    public mutating func readInt32() throws -> Int32 {
        Int32(bitPattern: try readUInt32())
    }

    public mutating func readUInt64() throws -> UInt64 {
        guard offset + 8 <= data.count else { throw BackendError.protocolError("JDWP unexpected EOF reading u64") }
        var v: UInt64 = 0
        for i in 0..<8 {
            v = (v << 8) | UInt64(data[data.startIndex + offset + i])
        }
        offset += 8
        return v
    }

    public mutating func readInt64() throws -> Int64 {
        Int64(bitPattern: try readUInt64())
    }

    public mutating func readID(size: Int) throws -> UInt64 {
        let clamped = max(1, min(8, size))
        guard offset + clamped <= data.count else {
            throw BackendError.protocolError("JDWP unexpected EOF reading \(clamped)-byte ID")
        }
        var v: UInt64 = 0
        for i in 0..<clamped {
            v = (v << 8) | UInt64(data[data.startIndex + offset + i])
        }
        offset += clamped
        return v
    }

    public mutating func readBytes(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.count else {
            throw BackendError.protocolError("JDWP unexpected EOF reading \(count) bytes")
        }
        let slice = data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + count))
        offset += count
        return slice
    }

    public mutating func readString() throws -> String {
        let len = Int(try readUInt32())
        let bytes = try readBytes(len)
        return String(data: bytes, encoding: .utf8) ?? ""
    }
}

/// Decoded JDWP packet (11-byte header + payload).
public struct JDWPPacket: Sendable, Equatable {
    public static let headerLength = 11
    public static let replyFlag: UInt8 = 0x80

    public let id: UInt32
    public let flags: UInt8
    public let commandSet: UInt8
    public let command: UInt8
    public let errorCode: UInt16
    public let payload: Data

    public var isReply: Bool { (flags & Self.replyFlag) != 0 }

    public init(id: UInt32, commandSet: UInt8, command: UInt8, payload: Data = Data()) {
        self.id = id
        self.flags = 0
        self.commandSet = commandSet
        self.command = command
        self.errorCode = 0
        self.payload = payload
    }

    public init(id: UInt32, errorCode: UInt16, payload: Data) {
        self.id = id
        self.flags = Self.replyFlag
        self.commandSet = 0
        self.command = 0
        self.errorCode = errorCode
        self.payload = payload
    }

    public func encode() -> Data {
        var writer = JDWPWriter()
        writer.writeUInt32(UInt32(Self.headerLength + payload.count))
        writer.writeUInt32(id)
        writer.writeByte(flags)
        if isReply {
            writer.writeUInt16(errorCode)
        } else {
            writer.writeByte(commandSet)
            writer.writeByte(command)
        }
        var out = writer.data
        out.append(payload)
        return out
    }

    public static func decode(from raw: Data) throws -> JDWPPacket {
        guard raw.count >= headerLength else {
            throw BackendError.protocolError("JDWP packet shorter than 11 bytes")
        }
        var reader = JDWPReader(raw)
        let length = Int(try reader.readUInt32())
        guard length >= headerLength, length <= raw.count else {
            throw BackendError.protocolError("JDWP invalid packet length \(length)")
        }
        let id = try reader.readUInt32()
        let flags = try reader.readByte()
        let payloadLen = length - headerLength
        if (flags & replyFlag) != 0 {
            let err = try reader.readUInt16()
            let payload = try reader.readBytes(payloadLen)
            return JDWPPacket(id: id, errorCode: err, payload: payload)
        } else {
            let cmdSet = try reader.readByte()
            let cmd = try reader.readByte()
            let payload = try reader.readBytes(payloadLen)
            return JDWPPacket(id: id, commandSet: cmdSet, command: cmd, payload: payload)
        }
    }
}

/// Async TCP transport implementing the Java Debug Wire Protocol (JDWP) binary framing and handshake.
public actor JDWPTransport {
    private static let handshake = Data("JDWP-Handshake".utf8)

    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "dev.sahayaraj.gdb-ui.jdwp-transport")
    private var nextPacketID: UInt32 = 1
    private var pendingReplies: [UInt32: CheckedContinuation<JDWPPacket, Error>] = [:]
    private var sentCommands: [UInt32: (set: UInt8, cmd: UInt8)] = [:]
    private var receiveTask: Task<Void, Never>?
    private var isStopped = false
    private let logTraffic: Bool

    private let eventContinuation: AsyncStream<JDWPPacket>.Continuation
    public nonisolated let events: AsyncStream<JDWPPacket>

    private let logContinuation: AsyncStream<String>.Continuation
    public nonisolated let logs: AsyncStream<String>

    private let wireTraceContinuation: AsyncStream<WireTraceRecord>.Continuation
    public nonisolated let wireTraces: AsyncStream<WireTraceRecord>

    public init(logTraffic: Bool = true) {
        self.logTraffic = logTraffic
        var cont: AsyncStream<JDWPPacket>.Continuation!
        self.events = AsyncStream<JDWPPacket> { c in cont = c }
        self.eventContinuation = cont

        var logCont: AsyncStream<String>.Continuation!
        self.logs = AsyncStream<String> { c in logCont = c }
        self.logContinuation = logCont

        var wireCont: AsyncStream<WireTraceRecord>.Continuation!
        self.wireTraces = AsyncStream<WireTraceRecord> { c in wireCont = c }
        self.wireTraceContinuation = wireCont
    }

    public func connect(host: String, port: Int, timeoutSeconds: Double = 8.0) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw BackendError.launchFailed("Invalid JDWP port: \(port)")
        }
        isStopped = false
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        self.connection = conn

        try await waitForReady(conn, timeoutSeconds: timeoutSeconds)

        // 14-byte JDWP handshake
        logHandshake(direction: ">>>", target: "\(host):\(port)", status: "JDWP-Handshake")
        try await sendRaw(Self.handshake, over: conn)
        let replyHandshake = try await receiveExact(count: Self.handshake.count, over: conn)
        guard replyHandshake == Self.handshake else {
            logWire(direction: "!!!", payload: "Invalid JDWP handshake response from \(host):\(port)")
            conn.cancel()
            self.connection = nil
            throw BackendError.protocolError("Invalid JDWP handshake response from \(host):\(port)")
        }
        logHandshake(direction: "<<<", target: "\(host):\(port)", status: "JDWP-Handshake")

        // Start continuous packet reader loop
        receiveTask = Task { [weak self] in
            await self?.readLoop(conn)
        }
    }

    public func sendCommand(
        set commandSet: UInt8,
        command: UInt8,
        payload: Data = Data(),
        timeoutSeconds: Double = 10.0
    ) async throws -> JDWPPacket {
        guard let conn = connection, !isStopped else {
            throw BackendError.notConnected
        }
        let id = nextPacketID
        nextPacketID &+= 1
        if nextPacketID == 0 { nextPacketID = 1 }

        let packet = JDWPPacket(id: id, commandSet: commandSet, command: command, payload: payload)
        let wire = packet.encode()

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.timeoutRequest(id: id, set: commandSet, cmd: command)
        }
        defer { timeoutTask.cancel() }

        return try await withCheckedThrowingContinuation { continuation in
            pendingReplies[id] = continuation
            sentCommands[id] = (commandSet, command)
            logPacket(direction: ">>>", packet: packet, commandInfo: (commandSet, command))
            conn.send(content: wire, completion: .contentProcessed { [weak self] error in
                if let error {
                    Task {
                        await self?.failRequest(
                            id: id,
                            error: BackendError.protocolError("JDWP send failed: \(error.localizedDescription)")
                        )
                    }
                }
            })
        }
    }

    public func stop() {
        isStopped = true
        receiveTask?.cancel()
        receiveTask = nil
        connection?.cancel()
        connection = nil
        sentCommands.removeAll()
        failAllPending(with: BackendError.cancelled)
    }

    // MARK: - Private Network Helpers

    private func waitForReady(_ conn: NWConnection, timeoutSeconds: Double) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var resumed = false

            let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                switch result {
                case .success: continuation.resume()
                case .failure(let err): continuation.resume(throwing: err)
                }
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .failed(let error):
                    finish(.failure(BackendError.launchFailed("TCP connect failed: \(error.localizedDescription)")))
                case .cancelled:
                    finish(.failure(BackendError.cancelled))
                default:
                    break
                }
            }
            conn.start(queue: queue)

            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(.failure(BackendError.launchFailed("Timed out connecting to JDWP target")))
            }
        }
        conn.stateUpdateHandler = nil
    }

    private func sendRaw(_ data: Data, over conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: BackendError.protocolError("JDWP write failed: \(error.localizedDescription)"))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func receiveExact(count: Int, over conn: NWConnection) async throws -> Data {
        guard count > 0 else { return Data() }
        var accumulated = Data()
        accumulated.reserveCapacity(count)
        while accumulated.count < count {
            let remaining = count - accumulated.count
            let chunkLimit = min(remaining, 65_536)
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                conn.receive(minimumIncompleteLength: 1, maximumLength: chunkLimit) { content, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: BackendError.protocolError("JDWP read failed: \(error.localizedDescription)"))
                    } else if let content, !content.isEmpty {
                        continuation.resume(returning: content)
                    } else if isComplete {
                        continuation.resume(throwing: BackendError.notConnected)
                    } else {
                        continuation.resume(throwing: BackendError.protocolError("JDWP short read"))
                    }
                }
            }
            accumulated.append(chunk)
        }
        return accumulated
    }

    private func readLoop(_ conn: NWConnection) async {
        while !Task.isCancelled && !isStopped {
            do {
                let header = try await receiveExact(count: JDWPPacket.headerLength, over: conn)
                var reader = JDWPReader(header)
                let totalLength = Int(try reader.readUInt32())
                guard totalLength >= JDWPPacket.headerLength else {
                    throw BackendError.protocolError("Invalid JDWP packet length \(totalLength)")
                }
                let payloadLen = totalLength - JDWPPacket.headerLength
                let payload = payloadLen > 0 ? try await receiveExact(count: payloadLen, over: conn) : Data()
                var full = header
                full.append(payload)
                let packet = try JDWPPacket.decode(from: full)
                dispatch(packet)
            } catch {
                if !isStopped {
                    logWire(direction: "!!!", payload: "JDWP read stream error: \(error.localizedDescription)")
                    failAllPending(with: error)
                    // Emit synthetic VM_DEATH-like disconnect notification (CmdSet 64, Cmd 255)
                    eventContinuation.yield(JDWPPacket(id: 0, commandSet: 64, command: 255))
                }
                break
            }
        }
    }

    private func dispatch(_ packet: JDWPPacket) {
        if packet.isReply {
            let cmdInfo = sentCommands.removeValue(forKey: packet.id)
            logPacket(direction: "<<<", packet: packet, commandInfo: cmdInfo)
            if let cont = pendingReplies.removeValue(forKey: packet.id) {
                cont.resume(returning: packet)
            }
        } else {
            logPacket(direction: "<<<", packet: packet, commandInfo: (packet.commandSet, packet.command))
            eventContinuation.yield(packet)
        }
    }

    private func timeoutRequest(id: UInt32, set: UInt8, cmd: UInt8) {
        sentCommands.removeValue(forKey: id)
        let cmdName = JDWPProtocolDescriber.commandName(set: set, command: cmd)
        logWire(direction: "!!!", payload: "Timed out waiting for JDWP '\(cmdName)' (\(set),\(cmd)) id=\(id)")
        if let cont = pendingReplies.removeValue(forKey: id) {
            cont.resume(throwing: BackendError.commandFailed(command: "JDWP(\(set),\(cmd))", message: "Timed out"))
        }
    }

    private func failRequest(id: UInt32, error: Error) {
        sentCommands.removeValue(forKey: id)
        logWire(direction: "!!!", payload: "JDWP request id=\(id) failed: \(error.localizedDescription)")
        if let cont = pendingReplies.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private func failAllPending(with error: Error) {
        let all = pendingReplies
        pendingReplies.removeAll()
        sentCommands.removeAll()
        for (_, cont) in all {
            cont.resume(throwing: error)
        }
    }

    // MARK: - Wire Logging & Pretty-Printing

    private func logHandshake(direction: String, target: String, status: String) {
        guard logTraffic else { return }
        let json = JDWPProtocolDescriber.handshakeJSON(target: target, status: status)
        logWire(direction: direction, payload: json)
    }

    private func logPacket(direction: String, packet: JDWPPacket, commandInfo: (set: UInt8, cmd: UInt8)?) {
        guard logTraffic else { return }
        let json = JDWPProtocolDescriber.packetJSON(packet: packet, commandInfo: commandInfo)
        logWire(direction: direction, payload: json)
    }

    private func logWire(direction: String, payload: String) {
        guard logTraffic else { return }
        let clean = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let dir: WireDirection = (direction == ">>>") ? .outbound : ((direction == "<<<") ? .inbound : .error)
        let summary = clean.count > 120 ? String(clean.prefix(120)) + "…" : clean
        wireTraceContinuation.yield(WireTraceRecord(
            wireProtocol: .jdwp,
            direction: dir,
            summary: summary,
            rawPayload: clean
        ))
        let preview = clean.count > 4_000 ? String(clean.prefix(4_000)) + " … [truncated]" : clean
        Task.detached(priority: .utility) {
            let spans = LogPrettyFormatter.formatJDWP(direction: direction, payload: preview)
            print(LogPrettyFormatter.renderANSI(spans))
            fflush(stdout)
        }
    }
}

/// Converts binary JDWP packets into structured JSON metadata with human-readable
/// command, error, and event names for `LogPrettyFormatter.formatJDWP`.
public enum JDWPProtocolDescriber {
    public static func handshakeJSON(target: String, status: String) -> String {
        let obj: [String: Any] = [
            "type": "handshake",
            "target": target,
            "status": status
        ]
        return encodeJSON(obj)
    }

    public static func packetJSON(packet: JDWPPacket, commandInfo: (set: UInt8, cmd: UInt8)?) -> String {
        let set = commandInfo?.set ?? packet.commandSet
        let cmd = commandInfo?.cmd ?? packet.command
        let name = commandName(set: set, command: cmd)

        var obj: [String: Any] = [
            "id": Int(packet.id),
            "set": Int(set),
            "command": Int(cmd),
            "name": name,
            "bytes": packet.payload.count
        ]

        if packet.isReply {
            obj["type"] = "reply"
            obj["error"] = Int(packet.errorCode)
            obj["errorName"] = errorName(packet.errorCode)
        } else if packet.commandSet == 64 {
            obj["type"] = "event"
            if packet.command == 100 {
                let events = peekCompositeEventKinds(packet.payload)
                if !events.isEmpty {
                    obj["events"] = events
                }
            }
        } else {
            obj["type"] = "request"
        }

        if !packet.payload.isEmpty {
            let maxBytes = 64
            let slice = packet.payload.prefix(maxBytes)
            var hex = slice.map { String(format: "%02x", $0) }.joined(separator: " ")
            if packet.payload.count > maxBytes {
                hex += " … (+\(packet.payload.count - maxBytes)B)"
            }
            obj["hex"] = hex
        }

        return encodeJSON(obj)
    }

    public static func commandName(set: UInt8, command: UInt8) -> String {
        switch (set, command) {
        case (1, 1): return "VirtualMachine.Version"
        case (1, 2): return "VirtualMachine.ClassesBySignature"
        case (1, 3): return "VirtualMachine.AllClasses"
        case (1, 4): return "VirtualMachine.AllThreads"
        case (1, 5): return "VirtualMachine.TopLevelThreadGroups"
        case (1, 6): return "VirtualMachine.Dispose"
        case (1, 7): return "VirtualMachine.IDSizes"
        case (1, 8): return "VirtualMachine.Suspend"
        case (1, 9): return "VirtualMachine.Resume"
        case (1, 10): return "VirtualMachine.Exit"
        case (1, 12): return "VirtualMachine.Capabilities"
        case (1, 17): return "VirtualMachine.CapabilitiesNew"
        case (1, 20): return "VirtualMachine.AllClassesWithGeneric"

        case (2, 1): return "ReferenceType.Signature"
        case (2, 2): return "ReferenceType.ClassLoader"
        case (2, 4): return "ReferenceType.Fields"
        case (2, 5): return "ReferenceType.Methods"
        case (2, 6): return "ReferenceType.GetValues"
        case (2, 7): return "ReferenceType.SourceFile"
        case (2, 9): return "ReferenceType.Status"
        case (2, 10): return "ReferenceType.Interfaces"

        case (3, 1): return "ClassType.Superclass"
        case (3, 3): return "ClassType.InvokeMethod"

        case (6, 1): return "Method.LineTable"
        case (6, 2): return "Method.VariableTable"
        case (6, 3): return "Method.Bytecodes"
        case (6, 5): return "Method.VariableTableWithGeneric"

        case (9, 1): return "ObjectReference.ReferenceType"
        case (9, 2): return "ObjectReference.GetValues"
        case (9, 6): return "ObjectReference.InvokeMethod"

        case (10, 1): return "StringReference.Value"

        case (11, 1): return "ThreadReference.Name"
        case (11, 2): return "ThreadReference.Suspend"
        case (11, 3): return "ThreadReference.Resume"
        case (11, 4): return "ThreadReference.Status"
        case (11, 6): return "ThreadReference.Frames"
        case (11, 7): return "ThreadReference.FrameCount"
        case (11, 12): return "ThreadReference.SuspendCount"

        case (13, 1): return "ArrayReference.Length"
        case (13, 2): return "ArrayReference.GetValues"

        case (15, 1): return "EventRequest.Set"
        case (15, 2): return "EventRequest.Clear"
        case (15, 3): return "EventRequest.ClearAllBreakpoints"

        case (16, 1): return "StackFrame.GetValues"
        case (16, 2): return "StackFrame.SetValues"
        case (16, 3): return "StackFrame.ThisObject"

        case (64, 100): return "Event.Composite"
        case (64, 255): return "Event.Disconnect"

        default: return "JDWP(\(set),\(command))"
        }
    }

    public static func errorName(_ code: UInt16) -> String {
        switch code {
        case 0: return "NONE"
        case 10: return "INVALID_THREAD"
        case 11: return "INVALID_THREAD_GROUP"
        case 12: return "INVALID_PRIORITY"
        case 13: return "THREAD_NOT_SUSPENDED"
        case 14: return "THREAD_SUSPENDED"
        case 15: return "THREAD_NOT_ALIVE"
        case 20: return "INVALID_OBJECT"
        case 21: return "INVALID_CLASS"
        case 22: return "CLASS_NOT_PREPARED"
        case 23: return "INVALID_METHODID"
        case 24: return "INVALID_LOCATION"
        case 25: return "INVALID_FIELDID"
        case 30: return "INVALID_FRAMEID"
        case 31: return "NO_MORE_FRAMES"
        case 32: return "OPAQUE_FRAME"
        case 33: return "NOT_CURRENT_FRAME"
        case 34: return "TYPE_MISMATCH"
        case 35: return "INVALID_SLOT"
        case 40: return "DUPLICATE"
        case 41: return "NOT_FOUND"
        case 99: return "NOT_IMPLEMENTED"
        case 100: return "ABSENT_INFORMATION"
        case 101: return "INVALID_EVENT_TYPE"
        case 102: return "ILLEGAL_ARGUMENT"
        case 110: return "OUT_OF_MEMORY"
        case 111: return "ACCESS_DENIED"
        case 112: return "VM_DEAD"
        case 113: return "INTERNAL"
        case 115: return "UNATTACHED_THREAD"
        case 500: return "INVALID_TAG"
        case 502: return "ALREADY_INVOKING"
        case 503: return "INVALID_INDEX"
        case 504: return "INVALID_LENGTH"
        case 506: return "INVALID_STRING"
        case 507: return "INVALID_CLASS_LOADER"
        case 508: return "INVALID_ARRAY"
        case 509: return "TRANSPORT_LOAD"
        case 510: return "TRANSPORT_INIT"
        case 511: return "NATIVE_METHOD"
        case 512: return "INVALID_COUNT"
        default: return "ERROR_\(code)"
        }
    }

    public static func eventKindName(_ kind: UInt8) -> String {
        switch kind {
        case 1: return "SINGLE_STEP"
        case 2: return "BREAKPOINT"
        case 3: return "FRAME_POP"
        case 4: return "EXCEPTION"
        case 5: return "USER_DEFINED"
        case 6: return "THREAD_START"
        case 7: return "THREAD_DEATH"
        case 8: return "CLASS_PREPARE"
        case 9: return "CLASS_UNLOAD"
        case 10: return "CLASS_LOAD"
        case 20: return "FIELD_ACCESS"
        case 21: return "FIELD_MODIFICATION"
        case 30: return "EXCEPTION_CATCH"
        case 40: return "METHOD_ENTRY"
        case 41: return "METHOD_EXIT"
        case 90: return "VM_START"
        case 99: return "VM_DEATH"
        default: return "EVENT_\(kind)"
        }
    }

    private static func peekCompositeEventKinds(_ payload: Data) -> [String] {
        var r = JDWPReader(payload)
        guard let _ = try? r.readByte(), // suspendPolicy
              let count = try? r.readInt32(),
              count > 0,
              let firstKind = try? r.readByte()
        else { return [] }
        return [eventKindName(firstKind)]
    }

    private static func encodeJSON(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8)
        else { return "{}" }
        return str
    }
}
