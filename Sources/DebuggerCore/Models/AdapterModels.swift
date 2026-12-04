import Foundation

// MARK: - Unified Code Location & Navigation

/// Identifies a location in target executable code across both native virtual addresses
/// and abstract instruction spaces such as JVM method bytecode indices.
public enum CodeLocation: Hashable, Codable, Sendable {
    case virtualAddress(Address)
    case bytecodeOffset(scopeID: UInt64, bci: UInt32, methodName: String?)

    public var virtualAddress: Address? {
        if case .virtualAddress(let addr) = self { return addr }
        return nil
    }

    public var isVirtualAddress: Bool {
        if case .virtualAddress = self { return true }
        return false
    }

    public var isBytecodeOffset: Bool {
        if case .bytecodeOffset = self { return true }
        return false
    }

    public var bytecodeScopeID: UInt64? {
        if case .bytecodeOffset(let scopeID, _, _) = self { return scopeID }
        return nil
    }

    public var bytecodeOffsetValue: UInt32? {
        if case .bytecodeOffset(_, let bci, _) = self { return bci }
        return nil
    }

    public var rawComparableAddress: Address {
        switch self {
        case .virtualAddress(let addr):
            return addr
        case .bytecodeOffset(_, let bci, _):
            return Address(UInt64(bci))
        }
    }

    /// Stable key safe for UI list IDs, navigation history deduplication, and caches.
    public var storageKey: String {
        switch self {
        case .virtualAddress(let addr):
            return "va:\(addr.rawValue)"
        case .bytecodeOffset(let scopeID, let bci, _):
            return "bc:\(scopeID):\(bci)"
        }
    }

    /// Key compatible with legacy `ins:<rawValue>` for virtual addresses while scoping bytecode safely.
    public var instructionItemID: String {
        switch self {
        case .virtualAddress(let addr):
            return "ins:\(addr.rawValue)"
        case .bytecodeOffset(let scopeID, let bci, _):
            return "ins:bc:\(scopeID):\(bci)"
        }
    }

    public func formattedDisplay(hexWidth: Int = 16) -> String {
        switch self {
        case .virtualAddress(let addr):
            return addr.formattedHex(width: hexWidth)
        case .bytecodeOffset(_, let bci, _):
            return String(format: "+%04d", bci)
        }
    }

    public static func == (lhs: CodeLocation, rhs: CodeLocation) -> Bool {
        switch (lhs, rhs) {
        case (.virtualAddress(let a), .virtualAddress(let b)):
            return a == b
        case (.bytecodeOffset(let s1, let b1, _), .bytecodeOffset(let s2, let b2, _)):
            return s1 == s2 && b1 == b2
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .virtualAddress(let addr):
            hasher.combine(0)
            hasher.combine(addr)
        case .bytecodeOffset(let scopeID, let bci, _):
            hasher.combine(1)
            hasher.combine(scopeID)
            hasher.combine(bci)
        }
    }
}

/// Forward/backward cursor over heterogeneous `CodeLocation` jumps (PC, clicks, frame selection).
public struct LocationNavigationHistory: Sendable, Equatable {
    private var entries: [CodeLocation] = []
    private var cursor: Int = -1

    public init() {}

    public var current: CodeLocation? {
        guard cursor >= 0, cursor < entries.count else { return nil }
        return entries[cursor]
    }

    public var canGoBack: Bool { cursor > 0 }
    public var canGoForward: Bool { cursor >= 0 && cursor + 1 < entries.count }

    public mutating func push(_ location: CodeLocation) {
        if current == location { return }
        if cursor + 1 < entries.count {
            entries.removeSubrange((cursor + 1)..<entries.count)
        }
        entries.append(location)
        cursor = entries.count - 1
    }

    public mutating func goBack() -> CodeLocation? {
        guard canGoBack else { return nil }
        cursor -= 1
        return entries[cursor]
    }

    public mutating func goForward() -> CodeLocation? {
        guard canGoForward else { return nil }
        cursor += 1
        return entries[cursor]
    }

    public mutating func clear() {
        entries.removeAll()
        cursor = -1
    }
}

// MARK: - Source Metadata

/// Where a source file path or source content originated.
public enum SourceOrigin: String, Codable, Sendable, Equatable {
    case localFilesystem
    case symbolDebugInfo
    case driverCache
}

/// Normalized source file descriptor produced by drivers and indexed by the Adapter.
public struct SourceFileEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let fileName: String
    public let displayPath: String
    public let fullPath: String?
    public let packageName: String?
    public let origin: SourceOrigin
    public let isResolvedOnDisk: Bool

    public init(
        id: String? = nil,
        fileName: String? = nil,
        displayPath: String,
        fullPath: String? = nil,
        packageName: String? = nil,
        origin: SourceOrigin = .symbolDebugInfo,
        isResolvedOnDisk: Bool? = nil
    ) {
        let normalizedDisplay = displayPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let derivedFileName = fileName ?? URL(fileURLWithPath: normalizedDisplay).lastPathComponent
        let resolvedFullPath: String?
        if let fullPath, !fullPath.isEmpty {
            resolvedFullPath = URL(fileURLWithPath: fullPath).standardizedFileURL.path
        } else if normalizedDisplay.hasPrefix("/"), FileManager.default.fileExists(atPath: normalizedDisplay) {
            resolvedFullPath = URL(fileURLWithPath: normalizedDisplay).standardizedFileURL.path
        } else {
            resolvedFullPath = nil
        }
        self.fileName = derivedFileName
        self.displayPath = normalizedDisplay
        self.fullPath = resolvedFullPath
        self.packageName = packageName
        self.origin = origin
        self.isResolvedOnDisk = isResolvedOnDisk ?? (resolvedFullPath.map { FileManager.default.fileExists(atPath: $0) } ?? false)
        self.id = id ?? (resolvedFullPath ?? normalizedDisplay)
    }
}

// MARK: - Disassembly Semantic Tokens

public enum OperandTokenKind: String, Hashable, Codable, Sendable {
    case register
    case immediate
    case memoryAddress
    case symbol
    case punctuation
}

/// Pre-tokenized operand component emitted by the Adapter so canvases avoid regex register guessing.
public struct OperandToken: Hashable, Codable, Sendable {
    public let text: String
    public let kind: OperandTokenKind
    /// Canonical lowercase register name for inspector cross-highlighting (e.g. `w0` -> `x0`, `eax` -> `rax`).
    public let canonicalRegister: String?
    public let addressValue: Address?

    public init(
        text: String,
        kind: OperandTokenKind,
        canonicalRegister: String? = nil,
        addressValue: Address? = nil
    ) {
        self.text = text
        self.kind = kind
        self.canonicalRegister = canonicalRegister
        self.addressValue = addressValue
    }
}

// MARK: - Wire Telemetry & Console Streams

public enum WireProtocolKind: String, Codable, Sendable, Equatable {
    case gdbMI3 = "GDB/MI3"
    case lldbDAP = "LLDB/DAP"
    case jdwp = "JDWP"
    case mock = "MOCK"
    case custom = "WIRE"
}

public enum WireDirection: String, Codable, Sendable, Equatable {
    case outbound = ">>>"
    case inbound = "<<<"
    case error = "ERR"
}

/// Structured wire-level telemetry packet emitted directly by protocol transports (never string-sniffed).
public struct WireTraceRecord: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let wireProtocol: WireProtocolKind
    public let direction: WireDirection
    public let summary: String
    public let rawPayload: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        wireProtocol: WireProtocolKind,
        direction: WireDirection,
        summary: String,
        rawPayload: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.wireProtocol = wireProtocol
        self.direction = direction
        self.summary = summary
        self.rawPayload = rawPayload
    }
}

/// Normalized user-facing or wire-formatted console record delivered from Adapter -> UI.
public struct ConsoleEntry: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let stream: ConsoleStream
    public let text: String
    public let wireTrace: WireTraceRecord?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        stream: ConsoleStream,
        text: String,
        wireTrace: WireTraceRecord? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.stream = stream
        self.text = text
        self.wireTrace = wireTrace
    }
}

// MARK: - Structured Diagnostics & Errors

public enum ErrorSeverity: String, Codable, Sendable, Equatable {
    case info
    case warning
    case error
    case fatal
}

public struct UIErrorNotice: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let severity: ErrorSeverity
    public let title: String
    public let message: String
    public let recoverable: Bool

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        severity: ErrorSeverity = .error,
        title: String,
        message: String,
        recoverable: Bool = true
    ) {
        self.id = id
        self.timestamp = timestamp
        self.severity = severity
        self.title = title
        self.message = message
        self.recoverable = recoverable
    }
}

// MARK: - Declarative Connection Form Schema

public enum ConfigFieldKind: String, Codable, Sendable, Equatable {
    case text
    case integer
    case filePath
    case directoryPath
    case executablePath
    case toggle
    case picker
}

public enum ConfigFieldValue: Codable, Sendable, Equatable, Hashable {
    case string(String)
    case int(Int)
    case bool(Bool)

    public var stringValue: String {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .bool(let b): return b ? "true" : "false"
        }
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .string(let s): return Int(s)
        case .bool(let b): return b ? 1 : 0
        }
    }

    public var boolValue: Bool {
        switch self {
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .string(let s): return ["1", "true", "yes"].contains(s.lowercased())
        }
    }
}

public struct ConfigFieldOption: Codable, Sendable, Equatable, Identifiable {
    public var id: String { value }
    public let value: String
    public let label: String

    public init(value: String, label: String) {
        self.value = value
        self.label = label
    }
}

public struct ConfigFieldCondition: Codable, Sendable, Equatable {
    public let transports: [TargetConnectionConfig.TransportKind]

    public init(transports: [TargetConnectionConfig.TransportKind]) {
        self.transports = transports
    }

    public func matches(transport: TargetConnectionConfig.TransportKind) -> Bool {
        transports.isEmpty || transports.contains(transport)
    }
}

public struct ConfigFieldDescriptor: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let kind: ConfigFieldKind
    public let section: String
    public let placeholder: String
    public let defaultValue: ConfigFieldValue
    public let helpText: String?
    public let options: [ConfigFieldOption]
    public let visibleWhen: ConfigFieldCondition?
    public let detectedCandidates: [String]
    public let allowedFileExtensions: [String]

    public init(
        id: String,
        label: String,
        kind: ConfigFieldKind,
        section: String = "General",
        placeholder: String = "",
        defaultValue: ConfigFieldValue = .string(""),
        helpText: String? = nil,
        options: [ConfigFieldOption] = [],
        visibleWhen: ConfigFieldCondition? = nil,
        detectedCandidates: [String] = [],
        allowedFileExtensions: [String] = []
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.section = section
        self.placeholder = placeholder
        self.defaultValue = defaultValue
        self.helpText = helpText
        self.options = options
        self.visibleWhen = visibleWhen
        self.detectedCandidates = detectedCandidates
        self.allowedFileExtensions = allowedFileExtensions
    }
}

public struct TransportPreset: Identifiable, Codable, Sendable, Equatable {
    public var id: String { transport.rawValue }
    public let transport: TargetConnectionConfig.TransportKind
    public let label: String
    public let helpText: String?

    public init(transport: TargetConnectionConfig.TransportKind, label: String, helpText: String? = nil) {
        self.transport = transport
        self.label = label
        self.helpText = helpText
    }
}

/// Complete schema exported by each driver via its descriptor so the UI renders connection forms
/// without hardcoding driver IDs.
public struct AdapterDriverProfile: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let subtitle: String
    public let iconSystemName: String
    public let supportsTestConnection: Bool
    public let defaultTransport: TargetConnectionConfig.TransportKind
    public let supportedTransports: [TransportPreset]
    public let fields: [ConfigFieldDescriptor]

    public init(
        id: String,
        displayName: String,
        subtitle: String,
        iconSystemName: String,
        supportsTestConnection: Bool = true,
        defaultTransport: TargetConnectionConfig.TransportKind,
        supportedTransports: [TransportPreset],
        fields: [ConfigFieldDescriptor]
    ) {
        self.id = id
        self.displayName = displayName
        self.subtitle = subtitle
        self.iconSystemName = iconSystemName
        self.supportsTestConnection = supportsTestConnection
        self.defaultTransport = defaultTransport
        self.supportedTransports = supportedTransports
        self.fields = fields
    }

    /// Standard field keys understood when converting generic UI field dictionaries to `TargetConnectionConfig`.
    public enum FieldKey {
        public static let gdbBinaryPath = "gdbBinaryPath"
        public static let lldbBinaryPath = "lldbBinaryPath"
        public static let executablePath = "executablePath"
        public static let executableArgs = "executableArgs"
        public static let symbolFilePath = "symbolFilePath"
        public static let symbolTextOffset = "symbolTextOffset"
        public static let workingDirectory = "workingDirectory"
        public static let stopOnEntry = "stopOnEntry"
        public static let host = "host"
        public static let port = "port"
        public static let sshTarget = "sshTarget"
        public static let useExtendedRemote = "useExtendedRemote"
        public static let architecture = "architecture"
        public static let disassemblySyntax = "disassemblySyntax"
        public static let fixtureID = "fixtureID"
    }

    public func defaultFieldValues() -> [String: ConfigFieldValue] {
        var out: [String: ConfigFieldValue] = [:]
        for field in fields {
            out[field.id] = field.defaultValue
        }
        return out
    }

    public func fieldValues(from config: TargetConnectionConfig) -> [String: ConfigFieldValue] {
        var values = defaultFieldValues()
        values[FieldKey.gdbBinaryPath] = .string(config.gdbBinaryPath)
        values[FieldKey.lldbBinaryPath] = .string(config.lldbBinaryPath)
        values[FieldKey.executablePath] = .string(config.executablePath)
        values[FieldKey.executableArgs] = .string(config.executableArgs)
        values[FieldKey.symbolFilePath] = .string(config.symbolFilePath)
        values[FieldKey.symbolTextOffset] = .string(config.symbolTextOffset?.shortHex ?? "")
        values[FieldKey.workingDirectory] = .string(config.workingDirectory)
        values[FieldKey.stopOnEntry] = .bool(config.stopOnEntry)
        values[FieldKey.host] = .string(config.host)
        values[FieldKey.port] = .int(config.port)
        values[FieldKey.sshTarget] = .string(config.sshTarget)
        values[FieldKey.useExtendedRemote] = .bool(config.useExtendedRemote)
        values[FieldKey.architecture] = .string(config.architecture.rawValue)
        values[FieldKey.disassemblySyntax] = .string(config.disassemblySyntax.rawValue)
        values[FieldKey.fixtureID] = .string(config.fixtureID)
        return values
    }

    public func buildConnectionConfig(
        transport: TargetConnectionConfig.TransportKind? = nil,
        values: [String: ConfigFieldValue]
    ) -> TargetConnectionConfig {
        let resolvedTransport = transport ?? defaultTransport
        let merged = defaultFieldValues().merging(values) { _, new in new }

        let archRaw = merged[FieldKey.architecture]?.stringValue ?? TargetArchitecture.aarch64.rawValue
        let arch = TargetArchitecture(rawValue: archRaw) ?? .aarch64

        let syntaxRaw = merged[FieldKey.disassemblySyntax]?.stringValue ?? DisassemblySyntax.intel.rawValue
        let syntax = DisassemblySyntax(rawValue: syntaxRaw) ?? .intel

        let offsetRaw = (merged[FieldKey.symbolTextOffset]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedOffset = offsetRaw.isEmpty ? nil : Address(hexString: offsetRaw)

        return TargetConnectionConfig(
            backendID: id,
            transport: resolvedTransport,
            gdbBinaryPath: merged[FieldKey.gdbBinaryPath]?.stringValue ?? TargetConnectionConfig().gdbBinaryPath,
            lldbBinaryPath: merged[FieldKey.lldbBinaryPath]?.stringValue ?? TargetConnectionConfig().lldbBinaryPath,
            executablePath: merged[FieldKey.executablePath]?.stringValue ?? "",
            executableArgs: merged[FieldKey.executableArgs]?.stringValue ?? "",
            stopOnEntry: merged[FieldKey.stopOnEntry]?.boolValue ?? true,
            host: merged[FieldKey.host]?.stringValue ?? "127.0.0.1",
            port: merged[FieldKey.port]?.intValue ?? 1234,
            sshTarget: merged[FieldKey.sshTarget]?.stringValue ?? "",
            symbolFilePath: merged[FieldKey.symbolFilePath]?.stringValue ?? "",
            symbolTextOffset: parsedOffset,
            workingDirectory: merged[FieldKey.workingDirectory]?.stringValue ?? "",
            architecture: arch,
            disassemblySyntax: syntax,
            fixtureID: merged[FieldKey.fixtureID]?.stringValue ?? "aarch64-kernel-boot",
            useExtendedRemote: merged[FieldKey.useExtendedRemote]?.boolValue ?? false
        )
    }
}

// MARK: - Normalized Session Capabilities & Dynamic Actions

public struct CustomActionDescriptor: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let iconSystemName: String
    public let command: String

    public init(
        id: String,
        title: String,
        subtitle: String = "",
        iconSystemName: String = "bolt",
        command: String
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.iconSystemName = iconSystemName
        self.command = command
    }
}

public struct SecondaryConsoleSpec: Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let prompt: String
    public let placeholder: String
    public let quickCommands: [String]

    public init(
        id: String,
        title: String,
        prompt: String,
        placeholder: String = "Enter command…",
        quickCommands: [String] = []
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.placeholder = placeholder
        self.quickCommands = quickCommands
    }
}

/// Complete capability contract published by the Adapter to DebuggerUI.
public struct SessionCapabilities: Codable, Sendable, Equatable {
    public var canStepInstruction: Bool
    public var canReadMemory: Bool
    public var canWriteMemory: Bool
    public var canDisassemble: Bool
    public var canReadRegisters: Bool
    public var supportsReverseDebugging: Bool
    public var supportsHardwareBreakpoints: Bool
    public var supportsWatchpoints: Bool
    public var supportsConditionalBreakpoints: Bool
    public var supportsHitCountBreakpoints: Bool
    public var supportsLogpoints: Bool
    public var supportsMemorySpaces: Bool
    public var supportsMonitorConsole: Bool
    public var supportsLiveEvaluation: Bool
    public var supportsRuntimeTargetReset: Bool
    public var supportsDynamicArchitectureSwitch: Bool
    public var supportsSymbolRelocation: Bool
    public var supportsSetNextStatement: Bool
    public var usesVirtualAddressing: Bool
    public var usesBytecodeAddressing: Bool
    public var supportsBreakpointLocations: Bool
    public var prefersSourceFilesBrowser: Bool
    public var consolePrompt: String
    public var consoleTitle: String
    public var emptySourcesHint: String?
    public var secondaryConsole: SecondaryConsoleSpec?
    public var customActions: [CustomActionDescriptor]

    public static let empty = SessionCapabilities(
        canStepInstruction: false,
        canReadMemory: false,
        canWriteMemory: false,
        canDisassemble: false,
        canReadRegisters: false,
        supportsReverseDebugging: false,
        supportsHardwareBreakpoints: false,
        supportsWatchpoints: false,
        supportsConditionalBreakpoints: false,
        supportsHitCountBreakpoints: false,
        supportsLogpoints: false,
        supportsMemorySpaces: false,
        supportsMonitorConsole: false,
        supportsLiveEvaluation: false,
        supportsRuntimeTargetReset: false,
        supportsDynamicArchitectureSwitch: false,
        supportsSymbolRelocation: false,
        supportsSetNextStatement: false,
        usesVirtualAddressing: true,
        usesBytecodeAddressing: false,
        supportsBreakpointLocations: false,
        prefersSourceFilesBrowser: false,
        consolePrompt: "(dbg)",
        consoleTitle: "Debugger Console",
        emptySourcesHint: nil,
        secondaryConsole: nil,
        customActions: []
    )

    public init(
        canStepInstruction: Bool = false,
        canReadMemory: Bool = false,
        canWriteMemory: Bool = false,
        canDisassemble: Bool = false,
        canReadRegisters: Bool = false,
        supportsReverseDebugging: Bool = false,
        supportsHardwareBreakpoints: Bool = false,
        supportsWatchpoints: Bool = false,
        supportsConditionalBreakpoints: Bool = false,
        supportsHitCountBreakpoints: Bool = false,
        supportsLogpoints: Bool = false,
        supportsMemorySpaces: Bool = false,
        supportsMonitorConsole: Bool = false,
        supportsLiveEvaluation: Bool = false,
        supportsRuntimeTargetReset: Bool = false,
        supportsDynamicArchitectureSwitch: Bool = false,
        supportsSymbolRelocation: Bool = false,
        supportsSetNextStatement: Bool = false,
        usesVirtualAddressing: Bool = true,
        usesBytecodeAddressing: Bool = false,
        supportsBreakpointLocations: Bool = false,
        prefersSourceFilesBrowser: Bool = false,
        consolePrompt: String = "(dbg)",
        consoleTitle: String = "Debugger Console",
        emptySourcesHint: String? = nil,
        secondaryConsole: SecondaryConsoleSpec? = nil,
        customActions: [CustomActionDescriptor] = []
    ) {
        self.canStepInstruction = canStepInstruction
        self.canReadMemory = canReadMemory
        self.canWriteMemory = canWriteMemory
        self.canDisassemble = canDisassemble
        self.canReadRegisters = canReadRegisters
        self.supportsReverseDebugging = supportsReverseDebugging
        self.supportsHardwareBreakpoints = supportsHardwareBreakpoints
        self.supportsWatchpoints = supportsWatchpoints
        self.supportsConditionalBreakpoints = supportsConditionalBreakpoints
        self.supportsHitCountBreakpoints = supportsHitCountBreakpoints
        self.supportsLogpoints = supportsLogpoints
        self.supportsMemorySpaces = supportsMemorySpaces
        self.supportsMonitorConsole = supportsMonitorConsole
        self.supportsLiveEvaluation = supportsLiveEvaluation
        self.supportsRuntimeTargetReset = supportsRuntimeTargetReset
        self.supportsDynamicArchitectureSwitch = supportsDynamicArchitectureSwitch
        self.supportsSymbolRelocation = supportsSymbolRelocation
        self.supportsSetNextStatement = supportsSetNextStatement
        self.usesVirtualAddressing = usesVirtualAddressing
        self.usesBytecodeAddressing = usesBytecodeAddressing
        self.supportsBreakpointLocations = supportsBreakpointLocations
        self.prefersSourceFilesBrowser = prefersSourceFilesBrowser
        self.consolePrompt = consolePrompt
        self.consoleTitle = consoleTitle
        self.emptySourcesHint = emptySourcesHint
        self.secondaryConsole = secondaryConsole
        self.customActions = customActions
    }
}

// MARK: - Normalized UI Snapshot & Interactive Models

public enum SessionStatusKind: Codable, Sendable, Equatable {
    case disconnected
    case connecting
    case connectedPaused
    case connectedRunning
    case exited
    case error(String)

    public var isConnected: Bool {
        switch self {
        case .connectedPaused, .connectedRunning, .exited: return true
        default: return false
        }
    }

    public var isPaused: Bool {
        if case .connectedPaused = self { return true }
        return false
    }

    public var isRunning: Bool {
        if case .connectedRunning = self { return true }
        return false
    }

    public var label: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting…"
        case .connectedPaused: return "Paused"
        case .connectedRunning: return "Running"
        case .exited: return "Exited"
        case .error(let msg): return "Error: \(msg)"
        }
    }
}

public struct ValueInspectorSnapshot: Codable, Sendable, Equatable {
    public let label: String
    public let address: Address?
    public let space: MemorySpace
    public let bytes: Data
    public let u8: UInt8
    public let i8: Int8
    public let u16: UInt16
    public let u32: UInt32
    public let i32: Int32
    public let u64: UInt64
    public let i64: Int64
    public let binary64: String
    public let asciiPreview: String

    public init(label: String, address: Address? = nil, space: MemorySpace = .virtual, bytes: Data) {
        self.label = label
        self.address = address
        self.space = space
        self.bytes = bytes

        var padded = [UInt8](repeating: 0, count: 8)
        for i in 0..<min(8, bytes.count) {
            padded[i] = bytes[bytes.index(bytes.startIndex, offsetBy: i)]
        }
        let valU64 = padded.enumerated().reduce(UInt64(0)) { acc, pair in
            acc | (UInt64(pair.element) << (pair.offset * 8))
        }
        self.u8 = UInt8(truncatingIfNeeded: valU64)
        self.i8 = Int8(bitPattern: UInt8(truncatingIfNeeded: valU64))
        self.u16 = UInt16(truncatingIfNeeded: valU64)
        self.u32 = UInt32(truncatingIfNeeded: valU64)
        self.i32 = Int32(bitPattern: UInt32(truncatingIfNeeded: valU64))
        self.u64 = valU64
        self.i64 = Int64(bitPattern: valU64)
        self.binary64 = (0..<64).reversed().map { (valU64 >> $0) & 1 == 1 ? "1" : "0" }.joined()
        self.asciiPreview = padded.prefix(min(8, bytes.count)).map { b in
            (b >= 0x20 && b < 0x7f) ? String(UnicodeScalar(b)) : "."
        }.joined()
    }
}

public struct OpenSourceDocument: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let filePath: String
    public let origin: SourceOrigin
    public let content: String
    public let language: SourceLanguage

    public init(
        id: String? = nil,
        title: String? = nil,
        filePath: String,
        origin: SourceOrigin = .localFilesystem,
        content: String,
        language: SourceLanguage? = nil
    ) {
        self.id = id ?? filePath
        self.title = title ?? URL(fileURLWithPath: filePath).lastPathComponent
        self.filePath = filePath
        self.origin = origin
        self.content = content
        self.language = language ?? SourceLanguage.detect(fromPath: filePath)
    }
}

public struct HoverInspectionResult: Codable, Sendable, Equatable {
    public let expression: String
    public let typeName: String
    public let value: String
    public let filePath: String
    public let line: Int

    public init(expression: String, typeName: String, value: String, filePath: String, line: Int) {
        self.expression = expression
        self.typeName = typeName
        self.value = value
        self.filePath = filePath
        self.line = line
    }
}

public struct ExpressionEvalOutput: Codable, Sendable, Equatable {
    public let expression: String
    public let output: String
    public let isError: Bool

    public init(expression: String, output: String, isError: Bool) {
        self.expression = expression
        self.output = output
        self.isError = isError
    }
}

/// Full normalized UI snapshot (returned on connect or full resync).
public struct UISessionSnapshot: Codable, Sendable, Equatable {
    public var status: SessionStatusKind
    public var sessionInfo: SessionInfo?
    public var capabilities: SessionCapabilities
    public var activeProfile: AdapterDriverProfile?
    public var stopInfo: StopInfo?
    public var stopEpoch: UInt64
    public var threads: [ThreadInfo]
    public var frames: [StackFrame]
    public var selectedThreadID: String?
    public var selectedFrameIndex: Int
    public var stackDump: [Address]
    public var stackChunk: MemoryChunk?
    public var disassembly: [DisassemblyItem]
    public var branchArrows: [BranchArrow]
    public var activeCodeLocation: CodeLocation?
    public var canNavigateBack: Bool
    public var canNavigateForward: Bool
    public var disassemblyMode: DisassemblyMode
    public var disassemblySyntax: DisassemblySyntax
    public var isLoadingDisassembly: Bool
    public var registers: [RegisterValue]
    public var changedRegisterNames: Set<String>
    public var flagBits: [FlagBit]
    public var locals: [VariableNode]
    public var watches: [VariableNode]
    public var changedVariableIDs: Set<String>
    public var breakpoints: [Breakpoint]
    public var memoryRegions: [MemoryRegion]
    public var memoryChunk: MemoryChunk?
    public var changedHexOffsets: Set<Int>
    public var selectedMemoryAddress: Address
    public var activeMemorySpace: MemorySpace
    public var valueInspector: ValueInspectorSnapshot?
    public var activeSourceLocation: SourceLocation?
    public var openSourceTabs: [OpenSourceDocument]
    public var activeSourceTabID: String?
    public var sourceFiles: [SourceFileEntry]
    public var isLoadingSourceFiles: Bool
    public var sourceFilesError: String?
    public var searchRoots: [String]
    public var hoverResult: HoverInspectionResult?
    public var consoleEntries: [ConsoleEntry]
    public var wireTraces: [WireTraceRecord]
    public var isHydrating: Bool

    public init(
        status: SessionStatusKind = .disconnected,
        sessionInfo: SessionInfo? = nil,
        capabilities: SessionCapabilities = .empty,
        activeProfile: AdapterDriverProfile? = nil,
        stopInfo: StopInfo? = nil,
        stopEpoch: UInt64 = 0,
        threads: [ThreadInfo] = [],
        frames: [StackFrame] = [],
        selectedThreadID: String? = nil,
        selectedFrameIndex: Int = 0,
        stackDump: [Address] = [],
        stackChunk: MemoryChunk? = nil,
        disassembly: [DisassemblyItem] = [],
        branchArrows: [BranchArrow] = [],
        activeCodeLocation: CodeLocation? = nil,
        canNavigateBack: Bool = false,
        canNavigateForward: Bool = false,
        disassemblyMode: DisassemblyMode = .mixedSourceAndAssembly,
        disassemblySyntax: DisassemblySyntax = .intel,
        isLoadingDisassembly: Bool = false,
        registers: [RegisterValue] = [],
        changedRegisterNames: Set<String> = [],
        flagBits: [FlagBit] = [],
        locals: [VariableNode] = [],
        watches: [VariableNode] = [],
        changedVariableIDs: Set<String> = [],
        breakpoints: [Breakpoint] = [],
        memoryRegions: [MemoryRegion] = [],
        memoryChunk: MemoryChunk? = nil,
        changedHexOffsets: Set<Int> = [],
        selectedMemoryAddress: Address = Address(0),
        activeMemorySpace: MemorySpace = .virtual,
        valueInspector: ValueInspectorSnapshot? = nil,
        activeSourceLocation: SourceLocation? = nil,
        openSourceTabs: [OpenSourceDocument] = [],
        activeSourceTabID: String? = nil,
        sourceFiles: [SourceFileEntry] = [],
        isLoadingSourceFiles: Bool = false,
        sourceFilesError: String? = nil,
        searchRoots: [String] = [],
        hoverResult: HoverInspectionResult? = nil,
        consoleEntries: [ConsoleEntry] = [],
        wireTraces: [WireTraceRecord] = [],
        isHydrating: Bool = false
    ) {
        self.status = status
        self.sessionInfo = sessionInfo
        self.capabilities = capabilities
        self.activeProfile = activeProfile
        self.stopInfo = stopInfo
        self.stopEpoch = stopEpoch
        self.threads = threads
        self.frames = frames
        self.selectedThreadID = selectedThreadID
        self.selectedFrameIndex = selectedFrameIndex
        self.stackDump = stackDump
        self.stackChunk = stackChunk
        self.disassembly = disassembly
        self.branchArrows = branchArrows
        self.activeCodeLocation = activeCodeLocation
        self.canNavigateBack = canNavigateBack
        self.canNavigateForward = canNavigateForward
        self.disassemblyMode = disassemblyMode
        self.disassemblySyntax = disassemblySyntax
        self.isLoadingDisassembly = isLoadingDisassembly
        self.registers = registers
        self.changedRegisterNames = changedRegisterNames
        self.flagBits = flagBits
        self.locals = locals
        self.watches = watches
        self.changedVariableIDs = changedVariableIDs
        self.breakpoints = breakpoints
        self.memoryRegions = memoryRegions
        self.memoryChunk = memoryChunk
        self.changedHexOffsets = changedHexOffsets
        self.selectedMemoryAddress = selectedMemoryAddress
        self.activeMemorySpace = activeMemorySpace
        self.valueInspector = valueInspector
        self.activeSourceLocation = activeSourceLocation
        self.openSourceTabs = openSourceTabs
        self.activeSourceTabID = activeSourceTabID
        self.sourceFiles = sourceFiles
        self.isLoadingSourceFiles = isLoadingSourceFiles
        self.sourceFilesError = sourceFilesError
        self.searchRoots = searchRoots
        self.hoverResult = hoverResult
        self.consoleEntries = consoleEntries
        self.wireTraces = wireTraces
        self.isHydrating = isHydrating
    }
}

// MARK: - Bidirectional Adapter Envelope & User Intents

public enum UIUserIntent: Codable, Sendable, Equatable {
    // Lifecycle & Session Options
    case connect(driverID: String, transport: TargetConnectionConfig.TransportKind, values: [String: ConfigFieldValue], configOverride: TargetConnectionConfig?)
    case testConnection(driverID: String, transport: TargetConnectionConfig.TransportKind, values: [String: ConfigFieldValue], configOverride: TargetConnectionConfig?)
    case disconnect(killTarget: Bool)
    case setArchitecture(TargetArchitecture)
    case loadSymbols(path: String, textOffset: Address?)

    // Execution control
    case continueExecution
    case pause
    case stepOver(StepGranularity)
    case stepInto(StepGranularity)
    case stepOut
    case runToLocation(CodeLocation)
    case setProgramCounter(Address)
    case selectThread(String)
    case selectFrame(threadID: String?, frameIndex: Int)

    // Code & Source
    case setDisassemblyMode(DisassemblyMode)
    case setDisassemblySyntax(DisassemblySyntax)
    case navigateToLocation(CodeLocation, recordHistory: Bool)
    case navigateBack
    case navigateForward
    case openSourceFile(path: String, line: Int?)
    case selectSourceTab(id: String)
    case closeSourceTab(id: String)
    case addSearchRoot(String)
    case removeSearchRoot(String)
    case refreshSourceFiles
    case requestHover(expression: String, filePath: String?, line: Int?)
    case clearHover

    // Breakpoints
    case addBreakpoint(BreakpointSpec)
    case toggleSourceBreakpoint(file: String, line: Int)
    case toggleAddressBreakpoint(Address)
    case removeBreakpoint(id: String)
    case setBreakpointEnabled(id: String, enabled: Bool)
    case setBreakpointCondition(id: String, condition: String?)
    case setBreakpointHitCount(id: String, targetCount: Int?)

    // Variables & Eval & Registers
    case toggleVariableExpansion(nodeID: String)
    case addWatch(String)
    case removeWatch(id: String)
    case evaluateExpression(String)
    case writeRegister(name: String, hexValue: String)

    // Memory & Inspector
    case readMemoryWindow(address: Address, count: Int, space: MemorySpace)
    case selectMemoryAddress(Address)
    case setMemorySpace(MemorySpace)
    case writeMemory(address: Address, bytes: Data)
    case inspectValue(label: String, address: Address?, bytes: Data)

    // Consoles & Actions
    case sendConsoleCommand(String)
    case sendSecondaryConsoleCommand(String)
    case triggerCustomAction(id: String)
}

public enum UIAdapterEventKind: Codable, Sendable, Equatable {
    case fullSnapshot(UISessionSnapshot)
    case sessionChanged(
        status: SessionStatusKind,
        sessionInfo: SessionInfo?,
        capabilities: SessionCapabilities,
        activeProfile: AdapterDriverProfile?,
        stopInfo: StopInfo?,
        stopEpoch: UInt64
    )
    case executionChanged(
        threads: [ThreadInfo],
        frames: [StackFrame],
        selectedThreadID: String?,
        selectedFrameIndex: Int,
        stackDump: [Address]
    )
    case disassemblyChanged(
        items: [DisassemblyItem],
        branchArrows: [BranchArrow],
        activeLocation: CodeLocation?,
        canGoBack: Bool,
        canGoForward: Bool,
        isLoading: Bool
    )
    case registersChanged(
        registers: [RegisterValue],
        changedNames: Set<String>,
        flagBits: [FlagBit]
    )
    case variablesChanged(
        locals: [VariableNode],
        watches: [VariableNode],
        changedIDs: Set<String>
    )
    case breakpointsChanged(breakpoints: [Breakpoint])
    case memoryChanged(
        regions: [MemoryRegion],
        chunk: MemoryChunk?,
        changedHexOffsets: Set<Int>,
        stackChunk: MemoryChunk?,
        selectedAddress: Address,
        activeSpace: MemorySpace,
        inspector: ValueInspectorSnapshot?
    )
    case sourceChanged(
        activeLocation: SourceLocation?,
        openTabs: [OpenSourceDocument],
        activeTabID: String?,
        sourceFiles: [SourceFileEntry],
        isLoadingFiles: Bool,
        filesError: String?,
        searchRoots: [String],
        hoverResult: HoverInspectionResult?
    )
    case evaluationCompleted(ExpressionEvalOutput)
    case consoleBatch([ConsoleEntry])
    case wireTraceBatch([WireTraceRecord])
    case activityChanged(isHydrating: Bool)
    case errorRaised(UIErrorNotice)
}

/// Versioned wire-serializable envelope emitted by `DebuggerSessionAdapter` to any UI consumer.
public struct UIAdapterEnvelope: Codable, Sendable, Equatable {
    public static let currentVersion: Int = 1

    public let version: Int
    public let sequence: UInt64
    public let epoch: UInt64
    public let timestamp: Date
    public let event: UIAdapterEventKind

    public init(
        version: Int = UIAdapterEnvelope.currentVersion,
        sequence: UInt64,
        epoch: UInt64,
        timestamp: Date = Date(),
        event: UIAdapterEventKind
    ) {
        self.version = version
        self.sequence = sequence
        self.epoch = epoch
        self.timestamp = timestamp
        self.event = event
    }
}
