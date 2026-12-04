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
    private var receiveTask: Task<Void, Never>?
    private var isStopped = false

    private let eventContinuation: AsyncStream<JDWPPacket>.Continuation
    public nonisolated let events: AsyncStream<JDWPPacket>

    public init() {
        var cont: AsyncStream<JDWPPacket>.Continuation!
        self.events = AsyncStream<JDWPPacket> { c in cont = c }
        self.eventContinuation = cont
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
        try await sendRaw(Self.handshake, over: conn)
        let replyHandshake = try await receiveExact(count: Self.handshake.count, over: conn)
        guard replyHandshake == Self.handshake else {
            conn.cancel()
            self.connection = nil
            throw BackendError.protocolError("Invalid JDWP handshake response from \(host):\(port)")
        }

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
        failAllPending(with: BackendError.cancelled)
    }

    // MARK: - Private Network Helpers

    private func waitForReady(_ conn: NWConnection, timeoutSeconds: Double) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var resumed = false

            func finish(_ result: Result<Void, Error>) {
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
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: count, maximumLength: count) { content, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: BackendError.protocolError("JDWP read failed: \(error.localizedDescription)"))
                } else if let content, content.count == count {
                    continuation.resume(returning: content)
                } else if isComplete {
                    continuation.resume(throwing: BackendError.notConnected)
                } else {
                    continuation.resume(throwing: BackendError.protocolError("JDWP short read"))
                }
            }
        }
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
            if let cont = pendingReplies.removeValue(forKey: packet.id) {
                cont.resume(returning: packet)
            }
        } else {
            eventContinuation.yield(packet)
        }
    }

    private func timeoutRequest(id: UInt32, set: UInt8, cmd: UInt8) {
        if let cont = pendingReplies.removeValue(forKey: id) {
            cont.resume(throwing: BackendError.commandFailed(command: "JDWP(\(set),\(cmd))", message: "Timed out"))
        }
    }

    private func failRequest(id: UInt32, error: Error) {
        if let cont = pendingReplies.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private func failAllPending(with error: Error) {
        let all = pendingReplies
        pendingReplies.removeAll()
        for (_, cont) in all {
            cont.resume(throwing: error)
        }
    }
}
