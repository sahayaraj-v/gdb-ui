import Foundation

/// How a driver manages breakpoints in the underlying debug engine.
public enum DriverBreakpointModel: String, Codable, Sendable, Equatable {
    /// GDB MI / Mock style: imperative per-breakpoint insert, toggle, condition, remove.
    case imperative
    /// LLDB / DAP style: declarative replace-per-bucket (`setBreakpoints` per source file, function list, addresses).
    case declarativeBuckets
    /// JDWP / managed bytecode style: class+line resolution paired with async `CLASS_PREPARE` watches.
    case bytecodeLocation
}

/// Raw protocol capabilities exposed by a thin `DebuggerDriver` to `DebuggerAdapter`.
/// The Adapter transforms these into UI-ready `SessionCapabilities`.
public struct DriverCapabilities: Codable, Sendable, Equatable {
    public var supportsStepInstruction: Bool
    public var supportsReadMemory: Bool
    public var supportsWriteMemory: Bool
    public var supportsPhysicalMemory: Bool
    public var supportsHardwareBreakpoints: Bool
    public var supportsWatchpoints: Bool
    public var supportsNativeConditions: Bool
    public var supportsNativeHitCount: Bool
    public var supportsDisassembly: Bool
    public var supportsRegisters: Bool
    public var supportsReverseExecution: Bool
    public var supportsLiveEvaluation: Bool
    public var supportsRuntimeReset: Bool
    public var supportsDynamicArchitectureSwitch: Bool
    public var supportsSymbolRelocation: Bool
    public var supportsSetNextStatement: Bool
    public var supportsClassPrepareEvents: Bool
    public var prefersSourceFilesBrowser: Bool
    public var usesBytecodeAddressing: Bool
    public var supportsBreakpointLocations: Bool
    public var breakpointModel: DriverBreakpointModel
    public var defaultDisassemblySyntax: DisassemblySyntax
    public var consolePrompt: String
    public var consoleTitle: String
    public var emptySourcesHint: String?
    public var secondaryConsole: SecondaryConsoleSpec?
    public var customActions: [CustomActionDescriptor]

    public init(
        supportsStepInstruction: Bool = false,
        supportsReadMemory: Bool = false,
        supportsWriteMemory: Bool = false,
        supportsPhysicalMemory: Bool = false,
        supportsHardwareBreakpoints: Bool = false,
        supportsWatchpoints: Bool = false,
        supportsNativeConditions: Bool = false,
        supportsNativeHitCount: Bool = false,
        supportsDisassembly: Bool = false,
        supportsRegisters: Bool = false,
        supportsReverseExecution: Bool = false,
        supportsLiveEvaluation: Bool = false,
        supportsRuntimeReset: Bool = false,
        supportsDynamicArchitectureSwitch: Bool = false,
        supportsSymbolRelocation: Bool = false,
        supportsSetNextStatement: Bool = false,
        supportsClassPrepareEvents: Bool = false,
        prefersSourceFilesBrowser: Bool = false,
        usesBytecodeAddressing: Bool = false,
        supportsBreakpointLocations: Bool = false,
        breakpointModel: DriverBreakpointModel = .imperative,
        defaultDisassemblySyntax: DisassemblySyntax = .intel,
        consolePrompt: String = "(dbg)",
        consoleTitle: String = "Debugger Console",
        emptySourcesHint: String? = nil,
        secondaryConsole: SecondaryConsoleSpec? = nil,
        customActions: [CustomActionDescriptor] = []
    ) {
        self.supportsStepInstruction = supportsStepInstruction
        self.supportsReadMemory = supportsReadMemory
        self.supportsWriteMemory = supportsWriteMemory
        self.supportsPhysicalMemory = supportsPhysicalMemory
        self.supportsHardwareBreakpoints = supportsHardwareBreakpoints
        self.supportsWatchpoints = supportsWatchpoints
        self.supportsNativeConditions = supportsNativeConditions
        self.supportsNativeHitCount = supportsNativeHitCount
        self.supportsDisassembly = supportsDisassembly
        self.supportsRegisters = supportsRegisters
        self.supportsReverseExecution = supportsReverseExecution
        self.supportsLiveEvaluation = supportsLiveEvaluation
        self.supportsRuntimeReset = supportsRuntimeReset
        self.supportsDynamicArchitectureSwitch = supportsDynamicArchitectureSwitch
        self.supportsSymbolRelocation = supportsSymbolRelocation
        self.supportsSetNextStatement = supportsSetNextStatement
        self.supportsClassPrepareEvents = supportsClassPrepareEvents
        self.prefersSourceFilesBrowser = prefersSourceFilesBrowser
        self.usesBytecodeAddressing = usesBytecodeAddressing
        self.supportsBreakpointLocations = supportsBreakpointLocations
        self.breakpointModel = breakpointModel
        self.defaultDisassemblySyntax = defaultDisassemblySyntax
        self.consolePrompt = consolePrompt
        self.consoleTitle = consoleTitle
        self.emptySourcesHint = emptySourcesHint
        self.secondaryConsole = secondaryConsole
        self.customActions = customActions
    }
}

/// Raw disassembly blob returned by a `DebuggerDriver`; `DisassemblyEnricher` normalizes & enriches it.
public enum DriverDisassemblyPayload: Sendable, Equatable {
    case native([DisassemblyInstruction])
    case bytecode(
        scopeID: UInt64,
        methodName: String,
        sourceFile: String?,
        rawBytes: [UInt8],
        lineByBCI: [Int: Int]
    )
}

/// Notification of a target-side breakpoint resolution, bind change, or hit count increment.
public struct DriverBreakpointUpdate: Codable, Sendable, Equatable {
    public let id: String
    public let isResolved: Bool
    public let isPending: Bool
    public let address: Address?
    public let resolvedLocation: SourceLocation?
    public let hitCount: Int?
    public let statusReason: String?

    public init(
        id: String,
        isResolved: Bool,
        isPending: Bool = false,
        address: Address? = nil,
        resolvedLocation: SourceLocation? = nil,
        hitCount: Int? = nil,
        statusReason: String? = nil
    ) {
        self.id = id
        self.isResolved = isResolved
        self.isPending = isPending
        self.address = address
        self.resolvedLocation = resolvedLocation
        self.hitCount = hitCount
        self.statusReason = statusReason
    }
}

/// Asynchronous events emitted by a thin `DebuggerDriver` for consumption by `DebuggerSessionAdapter`.
public enum DriverEvent: Sendable {
    case stopped(StopInfo)
    case running
    case breakpointUpdated(DriverBreakpointUpdate)
    case classPrepared(SourceFileEntry)
    case modulesChanged([SymbolModule])
    case memoryMapChanged([MemoryRegion])
    case consoleOutput(ConsoleStream, String)
    case wireTrace(WireTraceRecord)
    case error(UIErrorNotice)
    case disconnected(reason: String?)
}

/// Thin protocol-translation SPI connecting gdb / lldb-dap / jdwp / mock transports to `DebuggerAdapter`.
/// Drivers translate wire packets into normalized core types without owning UI state or stop policies.
public protocol DebuggerDriver: Actor {
    nonisolated var id: String { get }
    nonisolated var displayName: String { get }
    nonisolated var profile: AdapterDriverProfile { get }
    nonisolated var capabilities: DriverCapabilities { get }
    nonisolated var events: AsyncStream<DriverEvent> { get }

    func testConnection(config: TargetConnectionConfig) async -> ConnectionTestResult
    func connect(config: TargetConnectionConfig) async throws -> SessionInfo
    func disconnect(killTarget: Bool) async throws

    // Execution control
    func continueExecution() async throws
    func interrupt() async throws
    func stepOver(granularity: StepGranularity) async throws
    func stepInto(granularity: StepGranularity) async throws
    func stepOut() async throws
    func runToAddress(_ address: Address) async throws
    func setProgramCounter(_ address: Address) async throws

    // Thread & stack inspection
    func fetchThreads() async throws -> [ThreadInfo]
    func fetchStackFrames(threadID: String?, range: Range<Int>) async throws -> [StackFrame]
    func selectThread(id: String) async throws
    func selectFrame(threadID: String?, frameIndex: Int) async throws

    // Registers & Memory
    func fetchRegisters(threadID: String?, frameIndex: Int) async throws -> [RegisterValue]
    func writeRegister(name: String, hexValue: String) async throws
    func readMemory(address: Address, count: Int, space: MemorySpace) async throws -> MemoryChunk
    func writeMemory(address: Address, bytes: Data) async throws
    func fetchMemoryRegions() async throws -> [MemoryRegion]

    // Raw Disassembly
    func disassembleRaw(
        range: DisassemblyRange,
        mode: DisassemblyMode,
        syntax: DisassemblySyntax
    ) async throws -> DriverDisassemblyPayload

    // Variables & Expressions
    func fetchLocals(threadID: String?, frameIndex: Int) async throws -> [VariableNode]
    func expandVariable(id: String) async throws -> [VariableNode]
    func createWatch(expression: String, threadID: String?, frameIndex: Int) async throws -> VariableNode?
    func releaseVariableHandles(_ ids: [String]) async
    func evaluateExpression(_ expr: String, threadID: String?, frameIndex: Int) async throws -> EvalResult

    // Breakpoints — Imperative + Watchpoints
    func addBreakpoint(_ spec: BreakpointSpec) async throws -> Breakpoint
    func removeBreakpoint(id: String) async throws
    func setBreakpointEnabled(id: String, enabled: Bool) async throws
    func setBreakpointCondition(id: String, condition: String?) async throws
    func setBreakpointHitCount(id: String, count: Int?) async throws
    func listBreakpoints() async throws -> [Breakpoint]

    // Breakpoints — Declarative bucket replacement (e.g. DAP)
    func syncSourceBreakpoints(file: String, specs: [BreakpointSpec]) async throws -> [Breakpoint]
    func syncFunctionBreakpoints(specs: [BreakpointSpec]) async throws -> [Breakpoint]
    func syncInstructionBreakpoints(addresses: [Address]) async throws -> [Breakpoint]

    // Sources, Modules, Symbols & Consoles
    func loadSymbols(path: String, textOffset: Address?) async throws
    func setArchitecture(_ arch: TargetArchitecture) async throws
    func fetchModules() async throws -> [SymbolModule]
    func listSourceEntries() async throws -> [SourceFileEntry]
    func fetchVirtualSource(path: String) async -> String?
    func executeConsoleCommand(_ command: String) async throws -> String
    func executeSecondaryCommand(_ command: String) async throws -> String
    func executeCustomAction(id: String, command: String) async throws -> String
}

public extension DebuggerDriver {
    func releaseVariableHandles(_ ids: [String]) async {}

    func loadSymbols(path: String, textOffset: Address?) async throws {
        throw BackendError.unsupportedCapability("Driver '\(displayName)' cannot relocate symbols at runtime.")
    }

    func setArchitecture(_ arch: TargetArchitecture) async throws {
        throw BackendError.unsupportedCapability("Driver '\(displayName)' cannot switch architecture dynamically.")
    }

    func setProgramCounter(_ address: Address) async throws {
        throw BackendError.unsupportedCapability("Driver '\(displayName)' cannot relocate PC directly.")
    }

    func writeRegister(name: String, hexValue: String) async throws {
        throw BackendError.unsupportedCapability("Driver '\(displayName)' does not support register writes.")
    }

    func setBreakpointHitCount(id: String, count: Int?) async throws {
        throw BackendError.unsupportedCapability("Driver '\(displayName)' does not support native hit-count breakpoints.")
    }

    func listBreakpoints() async throws -> [Breakpoint] { [] }

    func syncSourceBreakpoints(file: String, specs: [BreakpointSpec]) async throws -> [Breakpoint] {
        throw BackendError.unsupportedCapability("Driver '\(displayName)' uses imperative breakpoints.")
    }

    func syncFunctionBreakpoints(specs: [BreakpointSpec]) async throws -> [Breakpoint] {
        throw BackendError.unsupportedCapability("Driver '\(displayName)' uses imperative breakpoints.")
    }

    func syncInstructionBreakpoints(addresses: [Address]) async throws -> [Breakpoint] {
        throw BackendError.unsupportedCapability("Driver '\(displayName)' uses imperative breakpoints.")
    }

    func fetchModules() async throws -> [SymbolModule] { [] }
    func listSourceEntries() async throws -> [SourceFileEntry] { [] }
    func fetchVirtualSource(path: String) async -> String? { nil }

    /// Convenience helper returning normalized display paths.
    func fetchSourceFiles() async throws -> [String] {
        try await listSourceEntries().map(\.displayPath)
    }

    func evaluateExpression(_ expr: String, frameIndex: Int) async throws -> EvalResult {
        try await evaluateExpression(expr, threadID: nil, frameIndex: frameIndex)
    }

    func runToAddress(_ address: Address) async throws {
        throw BackendError.unsupportedCapability("Driver '\(displayName)' does not support Run to Address.")
    }

    func selectFrame(threadID: String?, frameIndex: Int) async throws {}

    func executeSecondaryCommand(_ command: String) async throws -> String {
        throw BackendError.unsupportedCapability("Driver '\(displayName)' has no secondary console.")
    }

    func executeCustomAction(id: String, command: String) async throws -> String {
        if capabilities.secondaryConsole != nil {
            return try await executeSecondaryCommand(command)
        }
        return try await executeConsoleCommand(command)
    }
}

/// Self-describing registration entry supplied by each concrete driver plugin.
public struct DriverDescriptor: Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let profile: AdapterDriverProfile
    public let capabilities: DriverCapabilities
    public let factory: @Sendable () -> any DebuggerDriver

    public init(
        profile: AdapterDriverProfile,
        capabilities: DriverCapabilities,
        factory: @escaping @Sendable () -> any DebuggerDriver
    ) {
        self.id = profile.id
        self.displayName = profile.displayName
        self.profile = profile
        self.capabilities = capabilities
        self.factory = factory
    }
}

/// Registry of pluggable thin `DebuggerDriver` factories.
public final class DriverRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptors: [DriverDescriptor] = []

    public init() {}

    public func register(_ descriptor: DriverDescriptor) {
        lock.lock()
        defer { lock.unlock() }
        descriptors.removeAll { $0.id == descriptor.id }
        descriptors.append(descriptor)
    }

    public func allDescriptors() -> [DriverDescriptor] {
        lock.lock()
        defer { lock.unlock() }
        return descriptors
    }

    public func allProfiles() -> [AdapterDriverProfile] {
        allDescriptors().map(\.profile)
    }

    public func descriptor(forID id: String) -> DriverDescriptor? {
        lock.lock()
        defer { lock.unlock() }
        return descriptors.first { $0.id == id }
    }

    public func makeDriver(id: String) -> (any DebuggerDriver)? {
        descriptor(forID: id)?.factory()
    }
}
