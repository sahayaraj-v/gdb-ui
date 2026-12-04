import Foundation
import Observation
import DebuggerCore

public enum SessionStatus: Equatable, Sendable {
    case disconnected
    case connecting
    case running
    case paused(StopInfo)
    case error(String)

    public var label: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting…"
        case .running: return "Running"
        case .paused(let stop): return stop.reason.rawValue
        case .error: return "Error"
        }
    }

    public var isExited: Bool {
        if case .paused(let stop) = self, stop.reason == .exited { return true }
        return false
    }

    public var isPaused: Bool {
        if case .paused(let stop) = self, stop.reason != .exited { return true }
        return false
    }

    public var isConnected: Bool {
        switch self {
        case .running, .paused: return true
        default: return false
        }
    }
}

public enum WorkspacePerspective: Int, CaseIterable, Identifiable, Sendable {
    case sourceFirst = 1
    case hybrid = 2
    case reversing = 3

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .sourceFirst: return "Source"
        case .hybrid: return "Hybrid"
        case .reversing: return "Low-Level"
        }
    }

    public var shortcutHint: String { "⌘\(rawValue)" }
}

public enum BottomDrawerTab: String, CaseIterable, Identifiable, Sendable {
    case hex = "Hex Dump"
    case stack = "Stack"
    case console = "Console"
    case breakpoints = "Breakpoints"
    case memoryMap = "Memory Map"

    public var id: String { rawValue }
}

public struct ConsoleLine: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let stream: ConsoleStream
    public let text: String
    public let prettySpans: [StyledLogSpan]
    public let compactSpans: [StyledLogSpan]

    public init(
        stream: ConsoleStream,
        text: String,
        timestamp: Date = Date(),
        prettySpans: [StyledLogSpan],
        compactSpans: [StyledLogSpan]
    ) {
        self.timestamp = timestamp
        self.stream = stream
        self.text = text
        self.prettySpans = prettySpans
        self.compactSpans = compactSpans
    }

    public init(stream: ConsoleStream, text: String, timestamp: Date = Date()) {
        self.timestamp = timestamp
        self.stream = stream
        self.text = text
        self.prettySpans = LogPrettyFormatter.formatConsoleEntry(
            stream: stream,
            text: text,
            timestamp: timestamp,
            prettyPrint: true
        )
        self.compactSpans = LogPrettyFormatter.formatConsoleEntry(
            stream: stream,
            text: text,
            timestamp: timestamp,
            prettyPrint: false
        )
    }
}

/// Formats and batches GDB/LLDB console & wire logs entirely off the MainActor so large
/// responses (-data-disassemble, -file-list-exec-source-files, registers) never stall the UI.
private actor ConsoleLogPipeline {
    private var pending: [ConsoleLine] = []
    private var flushTask: Task<Void, Never>?
    private let onFlush: @Sendable ([ConsoleLine]) async -> Void
    private let maxPayloadChars = 8_000
    private let maxBatchSize = 24

    init(onFlush: @escaping @Sendable ([ConsoleLine]) async -> Void) {
        self.onFlush = onFlush
    }

    func enqueue(stream: ConsoleStream, text: String, timestamp: Date) async {
        let boundedText: String
        if text.count > maxPayloadChars {
            let extra = text.count - maxPayloadChars
            boundedText = String(text.prefix(maxPayloadChars)) + " … [truncated \(extra) chars]\n"
        } else {
            boundedText = text
        }

        let pretty = LogPrettyFormatter.formatConsoleEntry(
            stream: stream,
            text: boundedText,
            timestamp: timestamp,
            prettyPrint: true
        )
        guard !pretty.isEmpty else { return }
        let compact = LogPrettyFormatter.formatConsoleEntry(
            stream: stream,
            text: boundedText,
            timestamp: timestamp,
            prettyPrint: false
        )

        let line = ConsoleLine(
            stream: stream,
            text: boundedText,
            timestamp: timestamp,
            prettySpans: pretty,
            compactSpans: compact
        )
        pending.append(line)

        if pending.count >= maxBatchSize {
            await flushNow()
        } else if flushTask == nil {
            flushTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 55_000_000)
                await self?.flushNow()
            }
        }
    }

    func flushNow() async {
        flushTask?.cancel()
        flushTask = nil
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        await onFlush(batch)
    }
}

public struct OpenSourceTab: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let displayName: String
    public let lines: [String]

    public init(path: String, lines: [String]) {
        self.path = path
        self.displayName = (path as NSString).lastPathComponent
        self.lines = lines
    }
}

/// Central @Observable @MainActor state container driving the SwiftUI shell and AppKit canvases.
@Observable
@MainActor
public final class DebugStore {
    public let registry: BackendRegistry
    private var backend: (any DebuggerBackend)?
    private var eventPumpTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private let sourceCache = SourceFileCache()

    // MARK: - Session & Configuration
    public var status: SessionStatus = .disconnected
    public var sessionInfo: SessionInfo?
    public var capabilities: BackendCapabilities = []
    public var architecture: TargetArchitecture = .aarch64
    public var disassemblyMode: DisassemblyMode = .assemblyOnly
    public var disassemblySyntax: DisassemblySyntax = .intel
    public var visibleDisassemblyColumns: Set<DisassemblyColumn> = DisassemblyColumn.defaultVisible
    public var connectionConfig: TargetConnectionConfig = TargetConnectionConfig()

    /// Convenience accessor backed by `visibleDisassemblyColumns`.
    public var showOpcodes: Bool {
        get { visibleDisassemblyColumns.contains(.opcodes) }
        set { setDisassemblyColumn(.opcodes, visible: newValue) }
    }

    // MARK: - Workspace & Navigation State
    public var perspective: WorkspacePerspective = .hybrid {
        didSet {
            guard perspective != oldValue, status.isPaused else { return }
            Task { await loadMissingForCurrentView() }
        }
    }
    public var activeBottomTab: BottomDrawerTab = .hex {
        didSet {
            guard activeBottomTab != oldValue, status.isPaused else { return }
            Task { await loadMissingForCurrentView() }
        }
    }

    private var registersStale = true
    private var disassemblyStale = true
    private var hexStale = true
    private var stackStale = true
    private var memoryMapStale = true

    private var needsDisassembly: Bool { perspective != .sourceFirst }
    private var needsRegisters: Bool {
        capabilities.contains(.registers) && (perspective != .sourceFirst || activeBottomTab == .stack)
    }
    private var needsHex: Bool {
        capabilities.contains(.memoryRead) && (perspective == .reversing || activeBottomTab == .hex)
    }
    private var needsStack: Bool {
        capabilities.contains(.memoryRead) && (perspective == .reversing || activeBottomTab == .stack)
    }
    private var needsMemoryMap: Bool {
        capabilities.contains(.memoryRead) && activeBottomTab == .memoryMap
    }
    public var isConnectionSheetPresented: Bool = false
    public var isCommandPalettePresented: Bool = false

    public var activePC: Address?
    public var activeSourceFile: String?
    public var activeSourceLines: [String] = []
    public var activeSourceLine: Int?
    public var pcSourceFile: String?
    public var highlightedSourceLine: Int?
    public var openSourceTabs: [OpenSourceTab] = []
    public var availableSourceFiles: [String] = []
    public var isRefreshingSourceFiles: Bool = false
    public var sourceFilesError: String?
    private var sourceFilesRefreshGeneration: UInt64 = 0
    public var includeRelatedDisassembly: Bool = true
    public var selectedDisasmAddress: Address?
    public var highlightedToken: String?
    public var navigationHistory = NavigationHistory()

    // MARK: - Inspection Snapshots & Diffs
    public var registers: [RegisterValue] = []
    public var changedRegisterNames: Set<String> = []
    public var disassemblyItems: [DisassemblyItem] = []
    public var branchArrows: [BranchArrow] = []
    public var stackFrames: [StackFrame] = []
    public var selectedFrameIndex: Int = 0
    public var threads: [ThreadInfo] = []
    public var breakpoints: [Breakpoint] = []
    public var locals: [VariableNode] = []
    public var watches: [VariableNode] = []
    public var changedVariableNames: Set<String> = []
    public var memoryRegions: [MemoryRegion] = []

    // MARK: - Memory & Stack Snapshots
    public var hexBaseAddress: Address = Address(0xffff800000208000)
    public var hexLockExpression: String = ""
    public var hexMemorySpace: MemorySpace = .virtual
    public var hexChunk: MemoryChunk?
    public var changedHexOffsets: Set<Int> = []
    public var selectedInspectorBytes: Data = Data()
    public var selectedInspectorLabel: String = ""

    public var stackChunk: MemoryChunk?
    public var stackPointerAddress: Address?

    // MARK: - Console & Background Log Pipeline
    public var consoleLines: [ConsoleLine] = []
    private var logPipeline: ConsoleLogPipeline?

    // MARK: - Live Activity & Wire TX/RX Indicators
    private var activeLoadOps: [(id: UUID, label: String)] = []
    public var isLoadingContent: Bool { !activeLoadOps.isEmpty }
    public var activeLoadingLabel: String? { activeLoadOps.last?.label }
    public var showLoadCompleteFlash: Bool = false
    public var wireTxActive: Bool = false
    public var wireRxActive: Bool = false
    private var txResetTask: Task<Void, Never>?
    private var rxResetTask: Task<Void, Never>?
    private var loadCompleteTask: Task<Void, Never>?

    // MARK: - Connection Test State
    public var isTestingConnection: Bool = false
    public var lastTestResult: ConnectionTestResult?

    private static let savedConfigKey = "dev.sahayaraj.gdb-ui.lastConnectionConfig"
    private static let savedDisassemblyColumnsKey = "dev.sahayaraj.gdb-ui.visibleDisassemblyColumns"

    public init(registry: BackendRegistry) {
        self.registry = registry
        if let data = UserDefaults.standard.data(forKey: Self.savedConfigKey),
           let decoded = try? JSONDecoder().decode(TargetConnectionConfig.self, from: data) {
            self.connectionConfig = decoded
        }
        if let data = UserDefaults.standard.data(forKey: Self.savedDisassemblyColumnsKey),
           let decoded = try? JSONDecoder().decode([DisassemblyColumn].self, from: data) {
            let valid = Set(decoded)
            self.visibleDisassemblyColumns = valid.isEmpty ? DisassemblyColumn.defaultVisible : valid
        }
        self.logPipeline = ConsoleLogPipeline { [weak self] batch in
            await MainActor.run {
                self?.appendFormattedConsoleLines(batch)
            }
        }
    }

    private func beginLoading(_ label: String) -> UUID {
        let token = UUID()
        loadCompleteTask?.cancel()
        showLoadCompleteFlash = false
        activeLoadOps.append((token, label))
        return token
    }

    private func endLoading(_ token: UUID) {
        activeLoadOps.removeAll { $0.id == token }
        if activeLoadOps.isEmpty {
            showLoadCompleteFlash = true
            loadCompleteTask?.cancel()
            loadCompleteTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled else { return }
                self?.showLoadCompleteFlash = false
            }
        }
    }

    private func pulseWireTX() {
        wireTxActive = true
        txResetTask?.cancel()
        txResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 240_000_000)
            guard !Task.isCancelled else { return }
            self?.wireTxActive = false
        }
    }

    private func pulseWireRX() {
        wireRxActive = true
        rxResetTask?.cancel()
        rxResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 240_000_000)
            guard !Task.isCancelled else { return }
            self?.wireRxActive = false
        }
    }

    public func isDisassemblyColumnVisible(_ column: DisassemblyColumn) -> Bool {
        visibleDisassemblyColumns.contains(column)
    }

    public func setDisassemblyColumn(_ column: DisassemblyColumn, visible: Bool) {
        if visible {
            visibleDisassemblyColumns.insert(column)
        } else {
            // Keep at least one column visible so the disassembly view is never empty.
            guard visibleDisassemblyColumns.count > 1 || !visibleDisassemblyColumns.contains(column) else { return }
            visibleDisassemblyColumns.remove(column)
        }
        persistDisassemblyColumns()
    }

    public func toggleDisassemblyColumn(_ column: DisassemblyColumn) {
        setDisassemblyColumn(column, visible: !visibleDisassemblyColumns.contains(column))
    }

    public func showAllDisassemblyColumns() {
        visibleDisassemblyColumns = Set(DisassemblyColumn.allCases)
        persistDisassemblyColumns()
    }

    public func resetDisassemblyColumns() {
        visibleDisassemblyColumns = DisassemblyColumn.defaultVisible
        persistDisassemblyColumns()
    }

    private func persistDisassemblyColumns() {
        let ordered = DisassemblyColumn.orderedVisible(from: visibleDisassemblyColumns)
        if let data = try? JSONEncoder().encode(ordered) {
            UserDefaults.standard.set(data, forKey: Self.savedDisassemblyColumnsKey)
        }
    }

    private static func perBackendConfigKey(_ backendID: String) -> String {
        "dev.sahayaraj.gdb-ui.config.\(backendID)"
    }

    public func savedConfig(forBackendID backendID: String) -> TargetConnectionConfig {
        if let data = UserDefaults.standard.data(forKey: Self.perBackendConfigKey(backendID)),
           var decoded = try? JSONDecoder().decode(TargetConnectionConfig.self, from: data) {
            decoded.backendID = backendID
            return decoded
        }
        return registry.descriptor(forID: backendID)?.defaultConfig ?? TargetConnectionConfig(backendID: backendID)
    }

    public func saveConnectionConfig(_ config: TargetConnectionConfig) {
        connectionConfig = config
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Self.savedConfigKey)
            UserDefaults.standard.set(data, forKey: Self.perBackendConfigKey(config.backendID))
        }
    }

    // MARK: - Session Lifecycle

    public func testConnection(config: TargetConnectionConfig) async {
        saveConnectionConfig(config)
        isTestingConnection = true
        lastTestResult = nil
        defer { isTestingConnection = false }

        guard let probeBackend = registry.makeBackend(id: config.backendID) else {
            lastTestResult = ConnectionTestResult(
                success: false,
                summary: "Unknown backend '\(config.backendID)'",
                checks: []
            )
            return
        }

        let result = await probeBackend.testConnection(config: config)
        lastTestResult = result
    }

    // MARK: - Source Search Roots
    public var sourceSearchRoots: [String] = []
    public var activeSourceMissingPath: String?
    public var currentThreadID: String?
    private var hasInitializedHexAddress: Bool = false

    public func addSourceSearchRoot(_ folderPath: String) {
        guard !folderPath.isEmpty else { return }
        if !sourceSearchRoots.contains(folderPath) {
            sourceSearchRoots.insert(folderPath, at: 0)
            Task { await self.refreshAvailableSourceFiles() }
        }
        Task {
            await sourceCache.clear()
            if let loc = stackFrames.first?.location {
                await loadSourceFile(location: loc)
            }
        }
    }

    public func connect(config: TargetConnectionConfig) async {
        await disconnect(killTarget: false)
        saveConnectionConfig(config)
        lastTestResult = nil
        status = .connecting

        // Reset all stale state from any prior session
        await sourceCache.clear()
        activePC = nil
        selectedDisasmAddress = nil
        highlightedSourceLine = nil
        highlightedToken = nil
        navigationHistory = NavigationHistory()
        registers = []
        changedRegisterNames = []
        disassemblyItems = []
        branchArrows = []
        stackFrames = []
        selectedFrameIndex = 0
        threads = []
        currentThreadID = nil
        breakpoints = []
        locals = []
        watches = []
        changedVariableNames = []
        memoryRegions = []
        hexChunk = nil
        changedHexOffsets = []
        hexLockExpression = ""
        selectedInspectorBytes = Data()
        selectedInspectorLabel = ""
        stackChunk = nil
        stackPointerAddress = nil
        activeSourceFile = nil
        activeSourceLines = []
        activeSourceLine = nil
        pcSourceFile = nil
        openSourceTabs = []
        availableSourceFiles = []
        isRefreshingSourceFiles = false
        sourceFilesError = nil
        sourceFilesRefreshGeneration &+= 1
        activeSourceMissingPath = nil
        consoleLines = []
        registersStale = true
        disassemblyStale = true
        hexStale = true
        stackStale = true
        memoryMapStale = true
        hasInitializedHexAddress = false
        seedSourceRoots(from: config)

        guard let newBackend = registry.makeBackend(id: config.backendID) else {
            status = .error("Unknown backend: \(config.backendID)")
            return
        }

        backend = newBackend
        capabilities = newBackend.capabilities
        startEventPump(for: newBackend)

        do {
            let info = try await newBackend.connect(config: config)
            sessionInfo = info
            architecture = info.architecture
            if info.prefersSourceFirst {
                perspective = .sourceFirst
                activeBottomTab = .console
            }
            if let pc = info.initialPC {
                activePC = pc
                navigationHistory.push(pc)
            }
            if !status.isConnected {
                status = .paused(StopInfo(reason: .paused, address: info.initialPC))
            }
            await refreshAll(forceFull: true)
        } catch {
            try? await newBackend.disconnect(killTarget: false)
            backend = nil
            status = .error(error.localizedDescription)
            appendConsole(.log, "Connection failed: \(error.localizedDescription)\n")
        }
    }

    private func seedSourceRoots(from config: TargetConnectionConfig) {
        var roots: [String] = []
        if !config.workingDirectory.isEmpty {
            roots.append(config.workingDirectory)
        }
        // Only derive source search roots from native binary/ELF paths when backend declares native binary roots.
        // Never carry over sourceSearchRoots from prior sessions (e.g. Rust/LLDB into Java/JDWP).
        if registry.descriptor(forID: config.backendID)?.usesNativeBinarySourceRoots == true {
            for filePath in [config.executablePath, config.symbolFilePath] where !filePath.isEmpty {
                var dir = (filePath as NSString).deletingLastPathComponent
                for _ in 0..<4 where !dir.isEmpty && dir != "/" {
                    if !roots.contains(dir) { roots.append(dir) }
                    let parent = (dir as NSString).deletingLastPathComponent
                    if parent == dir { break }
                    dir = parent
                }
            }
        }
        sourceSearchRoots = roots
    }

    public func disconnect(killTarget: Bool = false) async {
        refreshTask?.cancel()
        eventPumpTask?.cancel()
        loadCompleteTask?.cancel()
        txResetTask?.cancel()
        rxResetTask?.cancel()
        activeLoadOps.removeAll()
        showLoadCompleteFlash = false
        wireTxActive = false
        wireRxActive = false
        if let backend {
            try? await backend.disconnect(killTarget: killTarget)
        }
        backend = nil
        sessionInfo = nil
        capabilities = []
        sourceSearchRoots = []
        status = .disconnected
    }

    // MARK: - Execution Actions

    public func continueExecution() {
        if case .paused(let stop) = status, stop.reason == .exited {
            Task { await self.connect(config: self.connectionConfig) }
            return
        }
        runBackendAction { try await $0.continueExecution() }
    }

    public func interrupt() {
        runBackendAction { try await $0.interrupt() }
    }

    public func stepOver(granularity: StepGranularity = .sourceLine) {
        runBackendAction { try await $0.stepOver(granularity: granularity) }
    }

    public func stepInto(granularity: StepGranularity = .sourceLine) {
        runBackendAction { try await $0.stepInto(granularity: granularity) }
    }

    public func stepOut() {
        runBackendAction { try await $0.stepOut() }
    }

    public func runToAddress(_ address: Address) {
        runBackendAction { try await $0.runToAddress(address) }
    }

    public func setProgramCounter(_ address: Address) {
        runBackendAction {
            try await $0.setProgramCounter(address)
            await self.refreshAll(forceFull: false)
        }
    }

    public func setArchitecture(_ arch: TargetArchitecture) {
        architecture = arch
        runBackendAction {
            try await $0.setArchitecture(arch)
            await self.refreshAll(forceFull: true)
        }
    }

    public func setDisassemblyMode(_ mode: DisassemblyMode) {
        disassemblyMode = mode
        Task { await refreshDisassembly(around: selectedDisasmAddress ?? activePC) }
    }

    public func setDisassemblySyntax(_ syntax: DisassemblySyntax) {
        disassemblySyntax = syntax
        runBackendAction {
            try await $0.setDisassemblySyntax(syntax)
            await self.refreshDisassembly(around: self.selectedDisasmAddress ?? self.activePC)
        }
    }

    // MARK: - Breakpoints & Registers

    public func toggleSourceBreakpoint(file: String, line: Int) {
        if let existing = breakpoints.first(where: { $0.location?.matches(filePath: file) == true && $0.location?.line == line }) {
            removeBreakpoint(id: existing.id)
        } else {
            let kind: BreakpointKind = capabilities.contains(.hardwareBreakpoints) ? .hardware : .software
            addBreakpoint(BreakpointSpec(kind: kind, location: "\(file):\(line)"))
        }
    }

    public func toggleAddressBreakpoint(address: Address) {
        if let existing = breakpoints.first(where: { $0.address == address }) {
            removeBreakpoint(id: existing.id)
        } else {
            let kind: BreakpointKind = capabilities.contains(.hardwareBreakpoints) ? .hardware : .software
            addBreakpoint(BreakpointSpec(kind: kind, location: "*\(address.shortHex)"))
        }
    }

    public func addBreakpoint(_ spec: BreakpointSpec) {
        runBackendAction { backend in
            _ = try await backend.addBreakpoint(spec)
            let updated = try await backend.listBreakpoints()
            await MainActor.run { self.breakpoints = updated }
        }
    }

    public func removeBreakpoint(id: String) {
        runBackendAction { backend in
            try await backend.removeBreakpoint(id: id)
            let updated = try await backend.listBreakpoints()
            await MainActor.run { self.breakpoints = updated }
        }
    }

    public func setBreakpointEnabled(id: String, enabled: Bool) {
        runBackendAction { backend in
            try await backend.setBreakpointEnabled(id: id, enabled: enabled)
            let updated = try await backend.listBreakpoints()
            await MainActor.run { self.breakpoints = updated }
        }
    }

    public func setBreakpointCondition(id: String, condition: String?) {
        let trimmed = condition?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == true) ? nil : trimmed
        runBackendAction { backend in
            try await backend.setBreakpointCondition(id: id, condition: normalized)
            let updated = try await backend.listBreakpoints()
            await MainActor.run { self.breakpoints = updated }
        }
    }

    public func writeMemory(address: Address, bytes: Data) {
        guard !bytes.isEmpty else { return }
        runBackendAction { backend in
            try await backend.writeMemory(address: address, bytes: bytes)
            await self.refreshHexMemory()
            await self.refreshStackMemory()
        }
    }

    public func loadSymbols(path: String, textOffset: Address?) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        runBackendAction { backend in
            try await backend.loadSymbols(path: trimmed, textOffset: textOffset)
            await self.refreshAll(forceFull: true)
        }
    }

    public func writeRegister(name: String, hexValue: String) {
        runBackendAction { backend in
            try await backend.writeRegister(name: name, hexValue: hexValue)
            await self.refreshAll(forceFull: false)
        }
    }

    public func toggleFlagBit(registerName: String, bit: FlagBit) {
        guard let reg = registers.first(where: { $0.name.lowercased() == registerName.lowercased() }),
              let current = reg.numericValue else { return }
        let mask: UInt64 = 1 << UInt64(bit.bitIndex)
        let toggled = current ^ mask
        writeRegister(name: reg.name, hexValue: Address(toggled).shortHex)
    }

    // MARK: - Navigation & Sync

    public func selectFrame(_ frame: StackFrame) {
        selectedFrameIndex = frame.level
        selectedDisasmAddress = frame.address
        if let loc = frame.location {
            highlightedSourceLine = loc.line
            Task { await loadSourceFile(location: loc) }
        }
        Task {
            registersStale = true
            if let backend {
                try? await backend.selectFrame(index: frame.level)
            }
            if needsDisassembly {
                await refreshDisassembly(around: frame.address)
                disassemblyStale = false
            } else {
                disassemblyStale = true
            }
            if let backend {
                do {
                    let frameLocals = try await backend.fetchLocals(threadID: currentThreadID, frameIndex: frame.level)
                    self.locals = frameLocals
                } catch {
                    self.appendConsole(.log, "Locals error: \(error.localizedDescription)\n")
                }
            }
        }
    }

    public func selectThread(_ thread: ThreadInfo) {
        currentThreadID = thread.id
        runBackendAction { backend in
            try await backend.selectThread(id: thread.id)
            await self.refreshAll(forceFull: true)
        }
    }

    public func followInDisassembly(_ address: Address, recordHistory: Bool = true) {
        if recordHistory { navigationHistory.push(address) }
        selectedDisasmAddress = address
        if perspective == .sourceFirst {
            perspective = .hybrid
        }
        Task { await refreshDisassembly(around: address) }
    }

    public func followInHex(_ address: Address, space: MemorySpace? = nil) {
        hexBaseAddress = address
        hasInitializedHexAddress = true
        hexLockExpression = ""
        if let space { hexMemorySpace = space }
        activeBottomTab = .hex
        Task { await refreshHexMemory() }
    }

    public func navigateBack() {
        if let addr = navigationHistory.goBack() {
            followInDisassembly(addr, recordHistory: false)
        }
    }

    public func navigateForward() {
        if let addr = navigationHistory.goForward() {
            followInDisassembly(addr, recordHistory: false)
        }
    }

    public func selectDisassemblyInstruction(_ ins: DisassemblyInstruction) {
        selectedDisasmAddress = ins.address
        if let line = ins.sourceLine {
            highlightedSourceLine = line
        }
    }

    public func selectSourceLine(_ line: Int) {
        highlightedSourceLine = line
        if let match = disassemblyItems.first(where: {
            if case .instruction(let ins) = $0.kind {
                if ins.sourceLine != line { return false }
                if let activeFile = activeSourceFile, let insFile = ins.sourceFile {
                    return SourceLocation(file: insFile, line: line).matches(filePath: activeFile)
                }
                return true
            }
            return false
        }), case .instruction(let ins) = match.kind {
            selectedDisasmAddress = ins.address
        } else if let activeFile = activeSourceFile {
            Task { await syncWorkspaceToSourceFile(path: activeFile, line: line) }
        }
    }

    public func inspectRegisterValue(_ reg: RegisterValue) {
        guard let val = reg.numericValue else { return }
        var le = val.littleEndian
        selectedInspectorBytes = Data(bytes: &le, count: 8)
        selectedInspectorLabel = reg.name
    }

    // MARK: - Watches & Console

    public func addWatch(expression: String) {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        runBackendAction { backend in
            let node = try await backend.createWatch(expression: trimmed, frameIndex: self.selectedFrameIndex)
            self.watches.append(node)
        }
    }

    public func removeWatch(id: String) {
        watches.removeAll { $0.id == id }
    }

    public func expandVariable(id: String) {
        runBackendAction { backend in
            let children = try await backend.expandVariable(id: id)
            self.locals = Self.replacingChildren(in: self.locals, targetID: id, children: children)
            self.watches = Self.replacingChildren(in: self.watches, targetID: id, children: children)
        }
    }

    private static func replacingChildren(in nodes: [VariableNode], targetID: String, children: [VariableNode]) -> [VariableNode] {
        nodes.map { node in
            var copy = node
            if copy.id == targetID {
                copy.children = children
            } else if let existing = copy.children {
                copy.children = replacingChildren(in: existing, targetID: targetID, children: children)
            }
            return copy
        }
    }

    private static func applyingDeltas(to nodes: [VariableNode], deltas: [String: String]) -> [VariableNode] {
        nodes.map { node in
            var copy = node
            if let updated = deltas[copy.id] {
                copy.value = updated
            }
            if let existing = copy.children {
                copy.children = applyingDeltas(to: existing, deltas: deltas)
            }
            return copy
        }
    }

    /// Evaluates a source-code expression for the hover bubble in the Source panel.
    /// Also queries `&expr` (memory address) and, for pointers, `*expr` (value stored at that address) when supported.
    /// Returns nil when the target isn't paused or the debugger can't evaluate the expression.
    public func evaluateHover(expression: String) async -> EvalResult? {
        guard status.isPaused, let backend else { return nil }

        var value: String?
        var typeName: String?

        // Fast path: reuse value & type from the active frame's locals snapshot for simple identifiers.
        if !expression.contains("."), !expression.contains("->"), !expression.contains("["),
           let local = locals.first(where: { $0.name == expression }) {
            let trimmedVal = local.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedVal.isEmpty {
                value = trimmedVal
                typeName = local.typeName.isEmpty ? nil : local.typeName
            }
        }

        if value == nil {
            guard let result = try? await backend.evaluateExpression(expression, frameIndex: selectedFrameIndex) else {
                return nil
            }
            let trimmed = result.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !Self.isDebuggerEvalError(trimmed) else { return nil }
            value = trimmed
            typeName = (result.typeName?.isEmpty == false && result.typeName != "register") ? result.typeName : nil
        }

        guard let resolvedValue = value else { return nil }

        // Query variable's memory address (`&expr`) and pointer deref (`*expr`) for native targets.
        var varAddress: String? = nil
        var derefValue: String? = nil
        if architecture != .jvm {
            if let addrRes = try? await backend.evaluateExpression("&(\(expression))", frameIndex: selectedFrameIndex) {
                let rawAddr = addrRes.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawAddr.isEmpty, !Self.isDebuggerEvalError(rawAddr) {
                    varAddress = Self.extractHexAddress(from: rawAddr)
                }
            }

            let mayBePointer: Bool = {
                if let t = typeName {
                    return t.contains("*") || t.contains("[")
                }
                return true
            }()
            if mayBePointer,
               let ptrHex = Self.extractLeadingHexAddress(from: resolvedValue),
               let parsedAddr = Address(hexString: ptrHex),
               parsedAddr.rawValue != 0,
               let derefRes = try? await backend.evaluateExpression("*(\(expression))", frameIndex: selectedFrameIndex) {
                let trimmedDeref = derefRes.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedDeref.isEmpty, !Self.isDebuggerEvalError(trimmedDeref) {
                    derefValue = trimmedDeref
                }
            }
        }

        return EvalResult(
            expression: expression,
            value: resolvedValue,
            typeName: typeName,
            address: varAddress,
            dereferencedValue: derefValue
        )
    }

    private static func isDebuggerEvalError(_ value: String) -> Bool {
        let lower = value.lowercased()
        return lower.hasPrefix("error:")
            || lower.hasPrefix("no symbol")
            || lower.contains("use of undeclared identifier")
            || lower.contains("cannot access memory")
            || lower.contains("can't take address")
            || lower.contains("attempt to dereference")
            || lower.contains("indirection requires pointer")
    }

    private static func extractLeadingHexAddress(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") else { return nil }
        let token = trimmed.prefix { ch in
            ch.isHexDigit || ch == "x" || ch == "X"
        }
        return token.count > 2 ? String(token) : nil
    }

    private static func extractHexAddress(from raw: String) -> String? {
        let parts = raw.split { ch in
            ch.isWhitespace || ch == "(" || ch == ")" || ch == "," || ch == "<" || ch == ">"
        }
        for part in parts {
            let s = String(part)
            if (s.hasPrefix("0x") || s.hasPrefix("0X")), Address(hexString: s) != nil {
                return s
            }
        }
        return nil
    }

    public func executeConsole(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let prompt = sessionInfo?.consolePrompt ?? "(gdb)"
        appendConsole(.debugger, "\(prompt) \(trimmed)\n")
        runBackendAction { backend in
            let out = try await backend.executeConsoleCommand(trimmed)
            if !out.isEmpty {
                self.appendConsole(.debugger, out)
            }
            await Task.yield()
            if self.status.isPaused {
                await self.refreshAll(forceFull: false)
            }
        }
    }

    public func executeMonitor(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        appendConsole(.monitor, "(qemu) \(trimmed)\n")
        runBackendAction { backend in
            let out = try await backend.executeMonitorCommand(trimmed)
            if !out.isEmpty {
                self.appendConsole(.monitor, out)
            }
            if trimmed.contains("reset") {
                await self.refreshAll(forceFull: true)
            }
        }
    }

    // MARK: - Coalesced Tiered Refresh

    public func refreshAll(forceFull: Bool) async {
        refreshTask?.cancel()
        guard let backend else { return }

        refreshTask = Task { [weak self] in
            guard let self else { return }
            let loadToken = self.beginLoading("Syncing…")
            defer { self.endLoading(loadToken) }

            self.registersStale = true
            self.disassemblyStale = true
            self.hexStale = true
            self.stackStale = true
            if forceFull { self.memoryMapStale = true }

            // Tier 1: Threads + Stack (+ Registers only when visible or needed for Stack)
            do {
                let newThreads = try await backend.fetchThreads()
                guard !Task.isCancelled else { return }
                self.threads = newThreads
                if let active = newThreads.first(where: { $0.isCurrent }) ?? newThreads.first {
                    self.currentThreadID = active.id
                }
            } catch {
                self.appendConsole(.log, "Threads error: \(error.localizedDescription)\n")
            }

            do {
                let newFrames = try await backend.fetchStackFrames(threadID: self.currentThreadID, range: 0..<32)
                guard !Task.isCancelled else { return }
                self.stackFrames = newFrames
                if let arch = newFrames.first?.architecture, arch != .unknown {
                    self.architecture = arch
                }
            } catch {
                self.appendConsole(.log, "Stack frames error: \(error.localizedDescription)\n")
            }

            if self.needsRegisters {
                do {
                    let newRegs = try await backend.fetchRegisters(threadID: self.currentThreadID, frameIndex: self.selectedFrameIndex)
                    guard !Task.isCancelled else { return }
                    self.changedRegisterNames = DiffEngine.changedRegisters(previous: self.registers, current: newRegs)
                    self.registers = newRegs
                    self.registersStale = false
                } catch {
                    self.appendConsole(.log, "Registers error: \(error.localizedDescription)\n")
                }
            }

            let pcRegName = self.architecture.programCounterRegister
            let resolvedPC = (self.registersStale ? nil : self.registers.first(where: { $0.name.lowercased() == pcRegName })?.numericValue.map(Address.init))
                ?? self.stackFrames.first?.address
                ?? self.activePC
            if let resolvedPC {
                self.activePC = resolvedPC
                self.selectedDisasmAddress = resolvedPC
            }

            var stopLocation: SourceLocation? = nil
            if case .paused(let stop) = self.status {
                stopLocation = stop.location
            }
            let primarySourceLoc = self.stackFrames.first?.location ?? stopLocation

            // Only fetch disassembly if visible OR as a fallback when Frame/Stop lacked source location
            if self.needsDisassembly || primarySourceLoc == nil {
                await self.refreshDisassembly(around: self.activePC)
                self.disassemblyStale = false
                guard !Task.isCancelled else { return }
            }

            let disasmLoc: SourceLocation? = {
                guard primarySourceLoc == nil, let pc = self.activePC else { return nil }
                for item in self.disassemblyItems {
                    if case .instruction(let ins) = item.kind, ins.address == pc,
                       let file = ins.sourceFile, let line = ins.sourceLine {
                        return SourceLocation(file: file, fullPath: file, line: line)
                    }
                }
                return nil
            }()

            if let loc = primarySourceLoc ?? disasmLoc {
                self.activeSourceLine = loc.line
                self.highlightedSourceLine = loc.line
                await self.loadSourceFile(location: loc, isActivePC: true)
            }

            if forceFull || self.availableSourceFiles.isEmpty || (self.architecture == .jvm && self.availableSourceFiles.count <= self.openSourceTabs.count) {
                await self.refreshAvailableSourceFiles()
            }

            guard !Task.isCancelled else { return }

            // Tier 2: Locals, Watches, Breakpoints (+ Memory Map, Stack, Hex only when visible)
            do {
                let newLocals = try await backend.fetchLocals(threadID: self.currentThreadID, frameIndex: self.selectedFrameIndex)
                guard !Task.isCancelled else { return }
                self.changedVariableNames = DiffEngine.changedVariables(previous: self.locals, current: newLocals)
                self.locals = newLocals
            } catch {
                self.appendConsole(.log, "Locals error: \(error.localizedDescription)\n")
            }

            if !self.watches.isEmpty {
                if let deltas = try? await backend.updateVariables(), !deltas.isEmpty {
                    let deltaMap = Dictionary(uniqueKeysWithValues: deltas.map { ($0.id, $0.newValue) })
                    self.watches = Self.applyingDeltas(to: self.watches, deltas: deltaMap)
                    for delta in deltas {
                        if let w = self.watches.first(where: { $0.id == delta.id }) {
                            self.changedVariableNames.insert(w.name)
                        }
                    }
                } else {
                    var updatedWatches = self.watches
                    for idx in updatedWatches.indices {
                        guard !Task.isCancelled else { return }
                        if let eval = try? await backend.evaluateExpression(updatedWatches[idx].expression, frameIndex: self.selectedFrameIndex) {
                            if updatedWatches[idx].value != eval.value {
                                self.changedVariableNames.insert(updatedWatches[idx].name)
                                updatedWatches[idx].value = eval.value
                            }
                        }
                    }
                    self.watches = updatedWatches
                }
            }

            do {
                let newBps = try await backend.listBreakpoints()
                guard !Task.isCancelled else { return }
                self.breakpoints = newBps
            } catch {
                self.appendConsole(.log, "Breakpoints error: \(error.localizedDescription)\n")
            }

            if self.needsMemoryMap && (forceFull || self.memoryRegions.isEmpty || self.memoryMapStale) {
                do {
                    let regions = try await backend.fetchMemoryRegions()
                    if !Task.isCancelled {
                        self.memoryRegions = regions
                        self.memoryMapStale = false
                    }
                } catch {
                    self.appendConsole(.log, "Memory map error: \(error.localizedDescription)\n")
                }
            }

            if self.needsStack {
                await self.refreshStackMemory()
                self.stackStale = false
            }

            if self.needsHex {
                self.anchorHexAddressIfNeeded()
                await self.refreshHexMemory()
                self.hexStale = false
            }
        }
        await refreshTask?.value
    }

    /// On-demand loader triggered when switching from Source-only mode to Hybrid/Low-Level
    /// or opening a previously hidden bottom drawer tab (Hex, Stack, Memory Map).
    public func loadMissingForCurrentView() async {
        guard let backend, status.isPaused else { return }
        let loadRegs = needsRegisters && registersStale
        let loadDisasm = needsDisassembly && disassemblyStale
        let loadMemMap = needsMemoryMap && (memoryMapStale || memoryRegions.isEmpty)
        let loadStack = needsStack && stackStale
        let loadHex = needsHex && hexStale
        guard loadRegs || loadDisasm || loadMemMap || loadStack || loadHex else { return }

        let loadToken = beginLoading("Loading view…")
        defer { endLoading(loadToken) }

        if loadRegs {
            do {
                let newRegs = try await backend.fetchRegisters(threadID: currentThreadID, frameIndex: selectedFrameIndex)
                changedRegisterNames = DiffEngine.changedRegisters(previous: registers, current: newRegs)
                registers = newRegs
                registersStale = false
            } catch {
                appendConsole(.log, "Registers error: \(error.localizedDescription)\n")
            }
        }

        if loadDisasm {
            if let addr = selectedDisasmAddress ?? activePC {
                await refreshDisassembly(around: addr)
            } else if let activeFile = activeSourceFile {
                await syncWorkspaceToSourceFile(path: activeFile, line: highlightedSourceLine ?? activeSourceLine)
            }
            disassemblyStale = false
        }

        if loadMemMap {
            do {
                memoryRegions = try await backend.fetchMemoryRegions()
                memoryMapStale = false
            } catch {
                appendConsole(.log, "Memory map error: \(error.localizedDescription)\n")
            }
        }

        if loadStack {
            await refreshStackMemory()
            stackStale = false
        }

        if loadHex {
            anchorHexAddressIfNeeded()
            await refreshHexMemory()
            hexStale = false
        }
    }

    private func anchorHexAddressIfNeeded() {
        guard !hasInitializedHexAddress && hexLockExpression.isEmpty else { return }
        if let sp = stackPointerAddress {
            hexBaseAddress = sp
            hasInitializedHexAddress = true
        } else if let pc = activePC {
            hexBaseAddress = pc
            hasInitializedHexAddress = true
        } else if let firstRegion = memoryRegions.first {
            hexBaseAddress = firstRegion.start
            hasInitializedHexAddress = true
        }
    }

    public func toggleRelatedDisassembly() {
        includeRelatedDisassembly.toggle()
        Task { await refreshDisassembly(around: selectedDisasmAddress ?? activePC) }
    }

    public func refreshDisassembly(around address: Address?) async {
        guard let backend, let addr = address else { return }
        let loadToken = beginLoading("Disassembling…")
        defer { endLoading(loadToken) }
        let before: UInt64 = includeRelatedDisassembly ? 128 : 64
        let after: UInt64 = includeRelatedDisassembly ? 384 : 192
        let range = DisassemblyRange.aroundAddress(addr, bytesBefore: before, bytesAfter: after)
        do {
            let primaryItems = try await backend.disassemble(range: range, mode: disassemblyMode)
            await applyDisassemblyWithContext(primaryItems: primaryItems)
        } catch {
            self.appendConsole(.log, "Disassembly error: \(error.localizedDescription)\n")
        }
    }

    private func applyDisassemblyWithContext(primaryItems: [DisassemblyItem]) async {
        guard let backend else { return }

        // Paint primary disassembly immediately so the view never waits on secondary branch/call fetches.
        let primaryArrows = BranchAnalyzer.analyze(
            items: primaryItems,
            architecture: architecture,
            activePC: activePC,
            registers: registers
        )
        self.disassemblyItems = primaryItems
        self.branchArrows = primaryArrows

        guard includeRelatedDisassembly, !primaryItems.isEmpty, !Task.isCancelled else { return }

        let loadedAddresses = Set(primaryItems.compactMap { item -> Address? in
            if case .instruction(let ins) = item.kind { return ins.address }
            return nil
        })

        var missingTargets: [Address] = []
        var seenTargets = Set<Address>()
        for arrow in primaryArrows {
            let target = arrow.targetAddress
            if target.rawValue != 0,
               !loadedAddresses.contains(target),
               seenTargets.insert(target).inserted {
                missingTargets.append(target)
            }
            if missingTargets.count >= 4 { break }
        }

        guard !missingTargets.isEmpty else { return }

        var blocks: [[DisassemblyItem]] = [primaryItems]
        for target in missingTargets {
            if Task.isCancelled { return }
            let targetRange = DisassemblyRange.aroundAddress(target, bytesBefore: 0, bytesAfter: 160)
            if let extra = try? await backend.disassemble(range: targetRange, mode: disassemblyMode),
               !extra.isEmpty {
                blocks.append(extra)
            }
        }
        guard !Task.isCancelled, blocks.count > 1 else { return }

        let mergedItems = Self.mergeDisassemblyBlocks(blocks)
        self.disassemblyItems = mergedItems
        self.branchArrows = BranchAnalyzer.analyze(
            items: mergedItems,
            architecture: architecture,
            activePC: activePC,
            registers: registers
        )
    }

    /// Merges multiple disassembly chunks into an address-ordered, deduplicated sequence while preserving source headers.
    private static func mergeDisassemblyBlocks(_ blocks: [[DisassemblyItem]]) -> [DisassemblyItem] {
        var entries: [(address: Address, header: DisassemblyItem?, item: DisassemblyItem)] = []
        var seenAddresses = Set<Address>()

        for block in blocks {
            var pendingHeader: DisassemblyItem? = nil
            for item in block {
                switch item.kind {
                case .sourceHeader:
                    pendingHeader = item
                case .instruction(let ins):
                    if seenAddresses.insert(ins.address).inserted {
                        entries.append((ins.address, pendingHeader, item))
                    }
                    pendingHeader = nil
                }
            }
        }

        entries.sort { $0.address < $1.address }
        var result: [DisassemblyItem] = []
        result.reserveCapacity(entries.count * 2)
        var lastHeaderID: String? = nil
        for entry in entries {
            if let hdr = entry.header, hdr.id != lastHeaderID {
                result.append(hdr)
                lastHeaderID = hdr.id
            }
            result.append(entry.item)
        }
        return result
    }

    public func refreshHexMemory() async {
        guard let backend else { return }
        let loadToken = beginLoading("Reading memory…")
        defer { endLoading(loadToken) }
        if !hexLockExpression.isEmpty {
            if let eval = try? await backend.evaluateExpression(hexLockExpression, frameIndex: selectedFrameIndex),
               let resolved = Address(hexString: eval.value) {
                hexBaseAddress = resolved
            }
        }
        do {
            let chunk = try await backend.readMemory(address: hexBaseAddress, count: 256, space: hexMemorySpace)
            changedHexOffsets = DiffEngine.changedMemoryOffsets(previous: hexChunk, current: chunk)
            hexChunk = chunk
        } catch {
            self.appendConsole(.log, "Memory read (\(hexBaseAddress.shortHex)): \(error.localizedDescription)\n")
        }
    }

    public func refreshStackMemory() async {
        guard let backend else { return }
        let spName = architecture.stackPointerRegister
        guard let spVal = registers.first(where: { $0.name.lowercased() == spName })?.numericValue else { return }
        let spAddr = Address(spVal)
        stackPointerAddress = spAddr
        stackChunk = try? await backend.readMemory(address: spAddr, count: 128, space: .virtual)
    }

    // MARK: - Source File Browser & Tabs

    public func refreshAvailableSourceFiles() async {
        sourceFilesRefreshGeneration &+= 1
        let generation = sourceFilesRefreshGeneration
        isRefreshingSourceFiles = true
        sourceFilesError = nil
        defer {
            if sourceFilesRefreshGeneration == generation {
                isRefreshingSourceFiles = false
            }
        }

        var seen = Set<String>()
        var files: [String] = []

        func add(_ path: String) {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if seen.insert(trimmed).inserted {
                files.append(trimmed)
            }
        }

        if let backend {
            do {
                let backendFiles = try await backend.fetchSourceFiles()
                for f in backendFiles { add(f) }
            } catch {
                if !(error is CancellationError) {
                    let message = error.localizedDescription
                    if sourceFilesRefreshGeneration == generation {
                        sourceFilesError = message
                    }
                    appendConsole(.log, "Source file list query failed: \(message)\n")
                }
            }
        }
        for frame in stackFrames {
            if let loc = frame.location { add(loc.fullPath) }
        }
        for bp in breakpoints {
            if let loc = bp.location { add(loc.fullPath) }
        }
        for tab in openSourceTabs {
            add(tab.path)
        }

        let sortedImmediate = files.sorted {
            ($0 as NSString).lastPathComponent.localizedCaseInsensitiveCompare(($1 as NSString).lastPathComponent) == .orderedAscending
        }
        if sourceFilesRefreshGeneration == generation {
            availableSourceFiles = sortedImmediate
        }

        // Scan local sourceSearchRoots on a background thread so disk I/O never stalls the UI
        let roots = Array(sourceSearchRoots.prefix(3))
        let isJVM = (architecture == .jvm)
        let localFiles: [String]
        if roots.isEmpty {
            localFiles = []
        } else {
            localFiles = await Task.detached(priority: .utility) { () -> [String] in
                let allowedExts: Set<String> = isJVM
                    ? ["java", "kt", "kts", "scala", "groovy"]
                    : ["c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm", "s", "S", "asm", "rs", "swift", "go", "zig"]
                let fm = FileManager.default
                var found: [String] = []
                for root in roots where fm.fileExists(atPath: root) {
                    if let enumerator = fm.enumerator(
                        at: URL(fileURLWithPath: root),
                        includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                        options: [.skipsHiddenFiles, .skipsPackageDescendants]
                    ) {
                        var count = 0
                        while let url = enumerator.nextObject() as? URL {
                            let name = url.lastPathComponent
                            if name == "build" || name == ".build" || name == "DerivedData" || name == "node_modules" || name == "target" || name == "out" || name == "bin" {
                                enumerator.skipDescendants()
                                continue
                            }
                            if allowedExts.contains(url.pathExtension.lowercased()) {
                                found.append(url.path)
                                count += 1
                                if count >= 400 { break }
                            }
                        }
                    }
                }
                return found
            }.value
        }

        guard sourceFilesRefreshGeneration == generation else { return }
        for f in localFiles { add(f) }

        availableSourceFiles = files.sorted {
            ($0 as NSString).lastPathComponent.localizedCaseInsensitiveCompare(($1 as NSString).lastPathComponent) == .orderedAscending
        }
    }

    public func openSourceFile(path: String, line: Int? = nil) {
        Task {
            await loadSourceFile(location: SourceLocation(file: path, fullPath: path, line: line ?? 1), isActivePC: false)
            if let line {
                self.highlightedSourceLine = line
            }
            if let activePath = self.activeSourceFile {
                await syncWorkspaceToSourceFile(path: activePath, line: line)
            }
        }
    }

    public func selectSourceTab(path: String) {
        guard let tab = openSourceTabs.first(where: { $0.path == path }) else { return }
        activeSourceFile = tab.path
        activeSourceLines = tab.lines
        activeSourceMissingPath = nil
        if tab.path == pcSourceFile {
            highlightedSourceLine = activeSourceLine
        } else {
            highlightedSourceLine = nil
        }
        Task {
            await syncWorkspaceToSourceFile(
                path: tab.path,
                line: tab.path == self.pcSourceFile ? self.activeSourceLine : nil
            )
        }
    }

    /// Loads disassembly (plus branch/call context) for the given source file without disturbing the Hex Dump.
    public func syncWorkspaceToSourceFile(path: String, line: Int? = nil) async {
        guard let backend, status.isConnected else { return }
        guard needsDisassembly else {
            disassemblyStale = true
            return
        }

        if path == pcSourceFile, let pc = activePC, line == nil || line == activeSourceLine {
            selectedDisasmAddress = pc
            await refreshDisassembly(around: pc)
            return
        }

        let targetLine = max(1, line ?? 1)
        let limit = includeRelatedDisassembly ? 256 : 128
        if let items = try? await backend.disassemble(
            range: .sourceFile(path: path, line: targetLine, instructionLimit: limit),
            mode: disassemblyMode
        ), !items.isEmpty {
            await applyDisassemblyWithContext(primaryItems: items)

            let anchorIns: DisassemblyInstruction? = {
                if let target = line {
                    for item in self.disassemblyItems {
                        if case .instruction(let ins) = item.kind, ins.sourceLine == target {
                            return ins
                        }
                    }
                }
                for item in self.disassemblyItems {
                    if case .instruction(let ins) = item.kind {
                        return ins
                    }
                }
                return nil
            }()

            if let ins = anchorIns {
                selectedDisasmAddress = ins.address
            }
        }
    }

    public func closeSourceTab(path: String) {
        guard let idx = openSourceTabs.firstIndex(where: { $0.path == path }) else { return }
        openSourceTabs.remove(at: idx)
        if activeSourceFile == path {
            if openSourceTabs.isEmpty {
                activeSourceFile = nil
                activeSourceLines = []
                highlightedSourceLine = nil
            } else {
                let nextIdx = min(idx, openSourceTabs.count - 1)
                selectSourceTab(path: openSourceTabs[nextIdx].path)
            }
        }
    }

    private func loadSourceFile(location: SourceLocation, isActivePC: Bool = false) async {
        // Fast path: already open in a tab
        if let existing = openSourceTabs.first(where: {
            $0.path == location.fullPath || location.matches(filePath: $0.path)
        }) {
            activeSourceFile = existing.path
            activeSourceLines = existing.lines
            activeSourceMissingPath = nil
            if isActivePC { pcSourceFile = existing.path }
            return
        }

        if let loaded = await sourceCache.lines(
            for: location.fullPath,
            relativeFile: location.file,
            searchRoots: sourceSearchRoots,
            backend: backend
        ) {
            let tab = OpenSourceTab(path: loaded.resolvedPath, lines: loaded.lines)
            if !openSourceTabs.contains(where: { $0.path == tab.path }) {
                openSourceTabs.append(tab)
            }
            activeSourceFile = tab.path
            activeSourceLines = tab.lines
            activeSourceMissingPath = nil
            if isActivePC { pcSourceFile = tab.path }
            if !availableSourceFiles.contains(tab.path) {
                availableSourceFiles.append(tab.path)
            }
        } else {
            activeSourceFile = location.fullPath
            activeSourceLines = []
            activeSourceMissingPath = location.fullPath
            if isActivePC { pcSourceFile = location.fullPath }
        }
    }

    // MARK: - Event Pump & Helpers

    private func startEventPump(for backend: any DebuggerBackend) {
        eventPumpTask?.cancel()
        eventPumpTask = Task { [weak self] in
            for await event in backend.events {
                guard let self else { break }
                await self.handleEvent(event)
            }
        }
    }

    private func handleEvent(_ event: DebugEvent) async {
        switch event {
        case .connected(let info):
            sessionInfo = info
            architecture = info.architecture
        case .running:
            // Guard against a late `.running` arriving after a fast-exiting target already emitted `.exited`.
            guard !status.isExited else { return }
            refreshTask?.cancel()
            status = .running
        case .stopped(let stop):
            status = .paused(stop)
            if stop.reason == .exited {
                refreshTask?.cancel()
                return
            }
            if let tid = stop.threadID {
                currentThreadID = tid
            }
            if let pc = stop.address {
                activePC = pc
                navigationHistory.push(pc)
            }
            selectedFrameIndex = 0
            // Launch refresh without blocking the event pump so exit/disconnect events are handled immediately.
            let shouldForceFull = memoryRegions.isEmpty
            Task { [weak self] in
                await self?.refreshAll(forceFull: shouldForceFull)
            }
        case .threadsChanged(let list):
            threads = list
        case .breakpointsChanged(let list):
            breakpoints = list
        case .consoleOutput(let stream, let text):
            appendConsole(stream, text)
        case .disconnected(let reason):
            refreshTask?.cancel()
            status = .disconnected
            if let reason { appendConsole(.log, "\(reason)\n") }
        case .error(let msg):
            appendConsole(.log, "Error: \(msg)\n")
        case .symbolsLoaded(let mod):
            appendConsole(.log, "Loaded symbols: \(mod.name)\n")
        }
    }

    private func appendConsole(_ stream: ConsoleStream, _ text: String) {
        if stream == .log {
            if text.hasPrefix("[MI3 >>>]") || text.hasPrefix("[DAP >>>]") || text.hasPrefix("[JDWP >>>]") {
                pulseWireTX()
            } else if text.hasPrefix("[MI3 <<<]") || text.hasPrefix("[DAP <<<]") || text.hasPrefix("[JDWP <<<]") {
                pulseWireRX()
            }
        }
        guard let pipeline = logPipeline else { return }
        let now = Date()
        Task.detached(priority: .utility) {
            await pipeline.enqueue(stream: stream, text: text, timestamp: now)
        }
    }

    private func appendFormattedConsoleLines(_ batch: [ConsoleLine]) {
        guard !batch.isEmpty else { return }
        consoleLines.append(contentsOf: batch)
        if consoleLines.count > 2000 {
            consoleLines.removeFirst(consoleLines.count - 2000)
        }
    }

    private func runBackendAction(_ operation: @escaping @MainActor (any DebuggerBackend) async throws -> Void) {
        guard let backend else { return }
        Task {
            let loadToken = self.beginLoading("Requesting…")
            defer { self.endLoading(loadToken) }
            do {
                try await operation(backend)
            } catch {
                self.appendConsole(.log, "Error: \(error.localizedDescription)\n")
            }
        }
    }
}
