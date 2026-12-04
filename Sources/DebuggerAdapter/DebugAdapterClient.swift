import Foundation
import DebuggerCore

/// Programmatic contract implemented by `DebuggerSessionAdapter` for in-process SwiftUI stores
/// or serialized IPC/WebSocket hosts.
public protocol DebugAdapterClient: Actor {
    nonisolated var events: AsyncStream<UIAdapterEnvelope> { get }

    func registeredProfiles() async -> [AdapterDriverProfile]
    func profile(forID id: String) async -> AdapterDriverProfile?
    func currentSnapshot() async -> UISessionSnapshot
    func dispatch(_ intent: UIUserIntent) async
}

/// Canonical JSON serializer/deserializer for wire-decoupled `UIAdapterEnvelope` and `UIUserIntent` frames.
public enum JSONAdapterCodec {
    public static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    public static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    public static func encodeEnvelope(_ envelope: UIAdapterEnvelope) throws -> Data {
        try encoder.encode(envelope)
    }

    public static func decodeEnvelope(_ data: Data) throws -> UIAdapterEnvelope {
        try decoder.decode(UIAdapterEnvelope.self, from: data)
    }

    public static func encodeIntent(_ intent: UIUserIntent) throws -> Data {
        try encoder.encode(intent)
    }

    public static func decodeIntent(_ data: Data) throws -> UIUserIntent {
        try decoder.decode(UIUserIntent.self, from: data)
    }
}
