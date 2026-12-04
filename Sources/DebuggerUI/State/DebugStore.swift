import Foundation
import SwiftUI
import DebuggerCore
import DebuggerAdapter

// MARK: - UI Navigation & Presentation Types

public enum SessionStatus: Equatable, Sendable {
    case disconnected
    case connecting
    case paused(StopInfo)
    case running
    case exited
    case error(String)

    public var isConnected: Bool {
        switch self {
        case .paused, .running, .exited: return true
        default: return false
        }
    }

    public var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    public var isExited: Bool {
        if case .exited = self { return true }
        return false
    }

    public var label: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting…"
        case .paused(let stop): return "Paused (\(stop.reason.rawValue))"
        case .running: return "Running"
        case .exited: return "Exited"
        case .error(let msg): return "Error: \(msg)"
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
    public let id: UUID
    public let timestamp: Date
    public let stream: ConsoleStream
    public let text: String
    public let spans: [StyledLogSpan]
    public let prettySpans: [StyledLogSpan]
    public let compactSpans: [StyledLogSpan]
    public let isWirePacket: Bool

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        stream: ConsoleStream,
        text: String,
        spans: [StyledLogSpan]? = nil,
        prettySpans: [StyledLogSpan]? = nil,
        compactSpans: [StyledLogSpan]? = nil,
        isWirePacket: Bool = false
    ) {
        let fallback = spans ?? [StyledLogSpan(text, kind: .plain)]
        self.id = id
        self.timestamp = timestamp
        self.stream = stream
        self.text = text
        self.prettySpans = prettySpans ?? fallback
        self.compactSpans = compactSpans ?? fallback
        self.spans = self.prettySpans
        self.isWirePacket = isWirePacket
    }
}

public struct OpenSourceTab: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let displayName: String
    public let lines: [String]
    public let origin: SourceOrigin

    public init(path: String, lines: [String], origin: SourceOrigin = .localFilesystem) {
        self.path = path
        self.displayName = URL(fileURLWithPath: path).lastPathComponent
        self.lines = lines
        self.origin = origin
    }
}

public struct UINavigationFlags: Equatable, Sendable {
    public var canGoBack: Bool = false
    public var canGoForward: Bool = false
    public init(canGoBack: Bool = false, canGoForward: Bool = false) {
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
    }
}

// MARK: - Thin Adapter-Bound UI Store

/// Pure UI binding container mirroring `DebuggerSessionAdapter`'s `UIAdapterEnvelope` stream
/// and dispatching `UIUserIntent` actions cleanly without owning protocol or domain orchestration.
@Observable
@MainActor
public final class DebugStore {
    public let registry: DriverRegistry
    public let adapter: DebuggerSessionAdapter

    private var envelopeTask: Task<Void, Never>?
    private var lastIntentTask: Task<Void, Never>?
    private var isApplyingFromAdapter: Bool = false
    private var flashDismissTask: Task<Void, Never>?
    private var txResetTask: Task<Void, Never>?
    private var rxResetTask: Task<Void, Never>?

    // MARK: - Session & Adapter Capabilities

    public var status: SessionStatus = .disconnected
    public var sessionInfo: SessionInfo?
    public var activeProfile: AdapterDriverProfile?
    public var capabilities: SessionCapabilities = .empty
    public var architecture: TargetArchitecture = .aarch64

    public var profiles: [AdapterDriverProfile] {
        registry.allProfiles()
    }

    // Saved connection preferences per driver ID
    public var connectionConfig: TargetConnectionConfig = TargetConnectionConfig()
    private static let savedConfigDefaultsPrefix = "dev.sahayaraj.gdb-ui.config."

    // MARK: - Execution & Stack

    public var threads: [ThreadInfo] = []
    public var currentThreadID: String?
    public var stackFrames: [StackFrame] = []
    public var selectedFrameIndex: Int = 0
    public var activePC: Address?
    public var activeCodeLocation: CodeLocation?

    // MARK: - Disassembly & Columns (Pure UI Presentation)

    public var disassemblyItems: [DisassemblyItem] = []
    public var branchArrows: [BranchArrow] = []
    public var disassemblyMode: DisassemblyMode = .mixedSourceAndAssembly
    public var disassemblySyntax: DisassemblySyntax = .intel
    public var includeRelatedDisassembly: Bool = true
    public var selectedDisasmAddress: Address?
    public var navigationHistory = UINavigationFlags()

    private static let columnsDefaultsKey = "dev.sahayaraj.gdb-ui.disassemblyColumns"
    public var visibleDisassemblyColumns: Set<DisassemblyColumn> = Set(DisassemblyColumn.allCases)

    // MARK: - Source Tabs & Browser

    public var activeSourceFile: String?
    public var activeSourceLine: Int?
    public var activeSourceLines: [String] = []
    public var activeSourceMissingPath: String?
    public var pcSourceFile: String?
    public var highlightedSourceLine: Int?
    public var openSourceTabs: [OpenSourceTab] = []
    public var sourceEntries: [SourceFileEntry] = []
    public var availableSourceFiles: [String] = []
    public var isRefreshingSourceFiles: Bool = false
    public var sourceFilesError: String?
    public var sourceSearchRoots: [String] = [] {
        didSet {
            guard !isApplyingFromAdapter, oldValue != sourceSearchRoots else { return }
            let removed = oldValue.filter { !sourceSearchRoots.contains($0) }
            let added = sourceSearchRoots.filter { !oldValue.contains($0) }
            for r in removed { dispatchIntent(.removeSearchRoot(r)) }
            for a in added { dispatchIntent(.addSearchRoot(a)) }
        }
    }

    // MARK: - Registers, Variables, Breakpoints, Memory

    public var registers: [RegisterValue] = []
    public var changedRegisterNames: Set<String> = []
    public var flagBits: [FlagBit] = []

    public var locals: [VariableNode] = []
    public var watches: [VariableNode] = []
    public var changedVariableNames: Set<String> = []

    public var breakpoints: [Breakpoint] = []

    public var memoryRegions: [MemoryRegion] = []
    public var hexBaseAddress: Address = Address(0)
    public var hexChunk: MemoryChunk?
    public var changedHexOffsets: Set<Int> = []
    public var hexMemorySpace: MemorySpace = .virtual
    public var hexLockExpression: String?
    public var stackPointerAddress: Address?
    public var stackChunk: MemoryChunk?
    public var selectedInspectorBytes: Data = Data()
    public var selectedInspectorLabel: String = ""

    // MARK: - Telemetry & Activity Indicators

    public var consoleLines: [ConsoleLine] = []
    public var wireTraces: [WireTraceRecord] = []
    public var wireTxActive: Bool = false
    public var wireRxActive: Bool = false
    public var isLoadingContent: Bool = false
    public var activeLoadingLabel: String?
    public var showLoadCompleteFlash: Bool = false

    // MARK: - Workspace Chrome State

    public var perspective: WorkspacePerspective = .hybrid
    public var activeBottomTab: BottomDrawerTab = .console
    public var highlightedToken: String?
    public var isConnectionSheetPresented: Bool = false
    public var isCommandPalettePresented: Bool = false

    public var isTestingConnection: Bool = false
    public var lastTestResult: ConnectionTestResult?

    // MARK: - Initialization

    public convenience init(registry: DriverRegistry) {
        self.init(adapter: DebuggerSessionAdapter(registry: registry))
    }

    public init(adapter: DebuggerSessionAdapter) {
        self.adapter = adapter
        self.registry = adapter.registry

        if let rawCols = UserDefaults.standard.array(forKey: Self.columnsDefaultsKey) as? [String] {
            let parsed = Set(rawCols.compactMap(DisassemblyColumn.init(rawValue:)))
            if !parsed.isEmpty {
                self.visibleDisassemblyColumns = parsed
            }
        }
        if let firstProfile = registry.allProfiles().first {
            self.connectionConfig = Self.loadSavedConfig(forDriverID: firstProfile.id, profile: firstProfile)
        }

        startEnvelopePump()
    }

    // MARK: - Connection Management

    public func savedConfig(forBackendID id: String) -> TargetConnectionConfig {
        guard let profile = registry.descriptor(forID: id)?.profile else {
            return TargetConnectionConfig(backendID: id)
        }
        return Self.loadSavedConfig(forDriverID: id, profile: profile)
    }

    public func saveConnectionConfig(_ config: TargetConnectionConfig) {
        connectionConfig = config
        let key = Self.savedConfigDefaultsPrefix + config.backendID
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func loadSavedConfig(forDriverID id: String, profile: AdapterDriverProfile) -> TargetConnectionConfig {
        let key = savedConfigDefaultsPrefix + id
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(TargetConnectionConfig.self, from: data) {
            return decoded
        }
        return profile.buildConnectionConfig(transport: profile.defaultTransport, values: profile.defaultFieldValues())
    }

    public func testConnection(config: TargetConnectionConfig) {
        isTestingConnection = true
        lastTestResult = nil
        Task { [weak self] in
            guard let self else { return }
            let result = await self.adapter.testConnection(config: config)
            self.isTestingConnection = false
            self.lastTestResult = result
        }
    }

    public func connect(with config: TargetConnectionConfig) {
        saveConnectionConfig(config)
        isConnectionSheetPresented = false
        status = .connecting
        isLoadingContent = true
        activeLoadingLabel = "Connecting…"

        let profile = registry.descriptor(forID: config.backendID)?.profile
        let values = profile?.fieldValues(from: config) ?? [:]
        dispatchIntent(.connect(
            driverID: config.backendID,
            transport: config.transport,
            values: values,
            configOverride: config
        ))
    }

    public func connect(config: TargetConnectionConfig) async {
        saveConnectionConfig(config)
        isConnectionSheetPresented = false
        status = .connecting
        isLoadingContent = true
        activeLoadingLabel = "Connecting…"

        let profile = registry.descriptor(forID: config.backendID)?.profile
        let values = profile?.fieldValues(from: config) ?? [:]
        await dispatchIntentAndSync(.connect(
            driverID: config.backendID,
            transport: config.transport,
            values: values,
            configOverride: config
        ))
    }

    public func disconnect(killTarget: Bool) async {
        await dispatchIntentAndSync(.disconnect(killTarget: killTarget))
    }

    // MARK: - Execution & Stepping

    public func continueExecution() { dispatchIntent(.continueExecution) }
    public func interrupt() { dispatchIntent(.pause) }
    public func stepOver(granularity: StepGranularity) { dispatchIntent(.stepOver(granularity)) }
    public func stepInto(granularity: StepGranularity) { dispatchIntent(.stepInto(granularity)) }
    public func stepOut() { dispatchIntent(.stepOut) }

    public func runToAddress(_ address: Address) {
        dispatchIntent(.runToLocation(.virtualAddress(address)))
    }

    public func setProgramCounter(_ address: Address) {
        dispatchIntent(.setProgramCounter(address))
    }

    public func selectThread(_ threadID: String) {
        dispatchIntent(.selectThread(threadID))
    }

    public func selectThread(_ thread: ThreadInfo) {
        dispatchIntent(.selectThread(thread.id))
    }

    public func selectFrame(_ index: Int) {
        selectedFrameIndex = index
        dispatchIntent(.selectFrame(threadID: currentThreadID, frameIndex: index))
    }

    public func selectFrame(_ frame: StackFrame) {
        selectedFrameIndex = frame.level
        dispatchIntent(.selectFrame(threadID: currentThreadID, frameIndex: frame.level))
    }

    // MARK: - Disassembly & Navigation

    public func setDisassemblyMode(_ mode: DisassemblyMode) {
        disassemblyMode = mode
        dispatchIntent(.setDisassemblyMode(mode))
    }

    public func setDisassemblySyntax(_ syntax: DisassemblySyntax) {
        disassemblySyntax = syntax
        dispatchIntent(.setDisassemblySyntax(syntax))
    }

    public func toggleRelatedDisassembly() {
        includeRelatedDisassembly.toggle()
        if let loc = activeCodeLocation {
            dispatchIntent(.navigateToLocation(loc, recordHistory: false))
        }
    }

    public func followInDisassembly(_ address: Address) {
        selectedDisasmAddress = address
        dispatchIntent(.navigateToLocation(.virtualAddress(address), recordHistory: true))
    }

    public func selectDisassemblyInstruction(_ ins: DisassemblyInstruction) {
        selectedDisasmAddress = ins.address
        highlightedSourceLine = ins.sourceLine
        if let line = ins.sourceLine, let file = ins.sourceFile {
            activeSourceLine = line
            openSourceFile(path: file, line: line)
        }
    }

    public func navigateBack() { dispatchIntent(.navigateBack) }
    public func navigateForward() { dispatchIntent(.navigateForward) }

    public func isDisassemblyColumnVisible(_ col: DisassemblyColumn) -> Bool {
        visibleDisassemblyColumns.contains(col)
    }

    public func toggleDisassemblyColumn(_ col: DisassemblyColumn) {
        if visibleDisassemblyColumns.contains(col) {
            guard visibleDisassemblyColumns.count > 1 else { return }
            visibleDisassemblyColumns.remove(col)
        } else {
            visibleDisassemblyColumns.insert(col)
        }
        persistDisassemblyColumns()
    }

    public func setDisassemblyColumn(_ col: DisassemblyColumn, visible: Bool) {
        if visible {
            visibleDisassemblyColumns.insert(col)
        } else {
            guard visibleDisassemblyColumns.count > 1 else { return }
            visibleDisassemblyColumns.remove(col)
        }
        persistDisassemblyColumns()
    }

    public func showAllDisassemblyColumns() {
        visibleDisassemblyColumns = Set(DisassemblyColumn.allCases)
        persistDisassemblyColumns()
    }

    public func resetDisassemblyColumns() {
        visibleDisassemblyColumns = Set(DisassemblyColumn.allCases)
        persistDisassemblyColumns()
    }

    private func persistDisassemblyColumns() {
        let raw = visibleDisassemblyColumns.map(\.rawValue)
        UserDefaults.standard.set(raw, forKey: Self.columnsDefaultsKey)
    }

    // MARK: - Source Management & Hover

    public func openSourceFile(path: String, line: Int? = nil) {
        dispatchIntent(.openSourceFile(path: path, line: line))
    }

    public func selectSourceTab(path: String) {
        dispatchIntent(.selectSourceTab(id: path))
    }

    public func closeSourceTab(path: String) {
        dispatchIntent(.closeSourceTab(id: path))
    }

    public func selectSourceLine(_ line: Int) {
        activeSourceLine = line
        highlightedSourceLine = line
    }

    public func addSourceSearchRoot(_ root: String) {
        dispatchIntent(.addSearchRoot(root))
    }

    public func refreshAvailableSourceFiles() async {
        await dispatchIntentAndSync(.refreshSourceFiles)
    }

    public func evaluateHover(expression: String) async -> EvalResult? {
        await adapter.evaluateHover(expression: expression)
    }

    // MARK: - Breakpoints

    public func addBreakpoint(_ spec: BreakpointSpec) {
        dispatchIntent(.addBreakpoint(spec))
    }

    public func toggleSourceBreakpoint(file: String, line: Int) {
        dispatchIntent(.toggleSourceBreakpoint(file: file, line: line))
    }

    public func toggleAddressBreakpoint(_ address: Address) {
        dispatchIntent(.toggleAddressBreakpoint(address))
    }

    public func toggleAddressBreakpoint(address: Address) {
        dispatchIntent(.toggleAddressBreakpoint(address))
    }

    public func removeBreakpoint(id: String) {
        dispatchIntent(.removeBreakpoint(id: id))
    }

    public func setBreakpointEnabled(id: String, enabled: Bool) {
        dispatchIntent(.setBreakpointEnabled(id: id, enabled: enabled))
    }

    public func setBreakpointCondition(id: String, condition: String?) {
        dispatchIntent(.setBreakpointCondition(id: id, condition: condition))
    }

    public func setBreakpointHitCount(id: String, targetCount: Int?) {
        dispatchIntent(.setBreakpointHitCount(id: id, targetCount: targetCount))
    }

    // MARK: - Variables & Registers

    public func expandVariable(_ node: VariableNode) {
        dispatchIntent(.toggleVariableExpansion(nodeID: node.id))
    }

    public func expandVariable(id: String) {
        dispatchIntent(.toggleVariableExpansion(nodeID: id))
    }

    public func addWatch(expression: String) {
        dispatchIntent(.addWatch(expression))
    }

    public func removeWatch(id: String) {
        dispatchIntent(.removeWatch(id: id))
    }

    public func inspectRegisterValue(_ reg: RegisterValue) {
        guard let numeric = reg.numericValue else { return }
        var le = numeric.littleEndian
        let bytes = Data(bytes: &le, count: 8)
        selectedInspectorBytes = bytes
        selectedInspectorLabel = reg.name
        highlightedToken = reg.name.lowercased()
        dispatchIntent(.inspectValue(label: reg.name, address: nil, bytes: bytes))
    }

    public func writeRegister(name: String, hexValue: String) {
        dispatchIntent(.writeRegister(name: name, hexValue: hexValue))
    }

    public func toggleFlagBit(_ flag: FlagBit) {
        guard let flagsReg = registers.first(where: {
            $0.group == .flags || ["cpsr", "pstate", "eflags", "rflags", "sstatus"].contains($0.name.lowercased())
        }) else {
            return
        }
        toggleFlagBit(registerName: flagsReg.name, bit: flag)
    }

    public func toggleFlagBit(registerName: String, bit: FlagBit) {
        guard let flagsReg = registers.first(where: { $0.name.caseInsensitiveCompare(registerName) == .orderedSame }),
              let currentVal = flagsReg.numericValue else {
            return
        }
        let toggled = currentVal ^ (UInt64(1) << UInt64(bit.bitIndex))
        let hex = String(format: "0x%llx", toggled)
        writeRegister(name: flagsReg.name, hexValue: hex)
    }

    // MARK: - Memory & Consoles & Custom Actions

    public func followInHex(_ address: Address, space: MemorySpace? = nil) {
        let effectiveSpace = space ?? hexMemorySpace
        hexBaseAddress = address
        hexMemorySpace = effectiveSpace
        activeBottomTab = .hex
        dispatchIntent(.readMemoryWindow(address: address, count: 256, space: effectiveSpace))
    }

    public func refreshHexMemory(address: Address? = nil, count: Int = 256, space: MemorySpace? = nil) async {
        let targetAddr = address ?? hexBaseAddress
        let effectiveSpace = space ?? hexMemorySpace
        hexBaseAddress = targetAddr
        hexMemorySpace = effectiveSpace
        await dispatchIntentAndSync(.readMemoryWindow(address: targetAddr, count: count, space: effectiveSpace))
    }

    public func writeMemory(address: Address, bytes: Data) {
        dispatchIntent(.writeMemory(address: address, bytes: bytes))
    }

    public func executeConsole(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        dispatchIntent(.sendConsoleCommand(trimmed))
    }

    public func executeMonitor(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        dispatchIntent(.sendSecondaryConsoleCommand(trimmed))
    }

    public func executeSecondaryConsole(_ command: String) {
        executeMonitor(command)
    }

    public func triggerCustomAction(id: String) {
        dispatchIntent(.triggerCustomAction(id: id))
    }

    public func setArchitecture(_ arch: TargetArchitecture) {
        dispatchIntent(.setArchitecture(arch))
    }

    public func loadSymbols(path: String, textOffset: Address?) {
        dispatchIntent(.loadSymbols(path: path, textOffset: textOffset))
    }

    // MARK: - Adapter Intent & Envelope Event Pump

    public func dispatchIntent(_ intent: UIUserIntent) {
        let prev = lastIntentTask
        lastIntentTask = Task { [weak self] in
            _ = await prev?.value
            await self?.adapter.dispatch(intent)
        }
    }

    public func dispatchIntentAndSync(_ intent: UIUserIntent) async {
        let prev = lastIntentTask
        let current = Task { [weak self] in
            _ = await prev?.value
            await self?.adapter.dispatch(intent)
        }
        lastIntentTask = current
        _ = await current.value
        let snap = await adapter.currentSnapshot()
        applyFullSnapshot(snap)
    }

    private func startEnvelopePump() {
        envelopeTask?.cancel()
        let stream = adapter.events
        envelopeTask = Task { [weak self] in
            for await envelope in stream {
                await MainActor.run {
                    self?.applyEnvelope(envelope)
                }
            }
        }
    }

    private func applyEnvelope(_ envelope: UIAdapterEnvelope) {
        switch envelope.event {
        case .fullSnapshot(let snap):
            applyFullSnapshot(snap)

        case .sessionChanged(let kind, let info, let caps, let profile, let stopInfo, _):
            applyStatus(kind: kind, stopInfo: stopInfo)
            self.sessionInfo = info
            self.capabilities = caps
            self.activeProfile = profile
            if let info {
                self.architecture = info.architecture
                if self.activePC == nil, let pc = info.initialPC {
                    self.activePC = pc
                }
            }

        case .executionChanged(let threads, let frames, let tid, let frameIdx, _):
            self.threads = threads
            self.stackFrames = frames
            self.currentThreadID = tid
            self.selectedFrameIndex = frameIdx
            if let frame = frames.first(where: { $0.level == frameIdx }) ?? frames.first {
                self.activePC = frame.address
                self.activeCodeLocation = frame.codeLocation
                self.pcSourceFile = frame.location?.fullPath
            }

        case .disassemblyChanged(let items, let arrows, let activeLoc, let canBack, let canForward, let isLoading):
            self.disassemblyItems = items
            self.branchArrows = arrows
            self.activeCodeLocation = activeLoc
            self.navigationHistory = UINavigationFlags(canGoBack: canBack, canGoForward: canForward)
            if isLoading {
                self.isLoadingContent = true
                self.activeLoadingLabel = "Disassembling…"
            }

        case .registersChanged(let regs, let changed, let flags):
            self.registers = regs
            self.changedRegisterNames = changed
            self.flagBits = flags
            let spName = architecture.stackPointerRegister.lowercased()
            if let spVal = regs.first(where: { $0.name.lowercased() == spName })?.numericValue {
                self.stackPointerAddress = Address(spVal)
            }

        case .variablesChanged(let locs, let watchList, let changed):
            self.locals = locs
            self.watches = watchList
            self.changedVariableNames = changed

        case .breakpointsChanged(let list):
            self.breakpoints = list

        case .memoryChanged(let regions, let chunk, let changedOffsets, let stackChunk, let selectedAddr, let activeSpace, let inspector):
            self.memoryRegions = regions
            self.hexChunk = chunk
            self.changedHexOffsets = changedOffsets
            self.stackChunk = stackChunk
            if selectedAddr.rawValue != 0 {
                self.hexBaseAddress = selectedAddr
            }
            self.hexMemorySpace = activeSpace
            if let inspector {
                self.selectedInspectorBytes = inspector.bytes
                self.selectedInspectorLabel = inspector.label
            }

        case .sourceChanged(let activeLoc, let tabs, let activeTabID, let entries, let isLoading, let error, let roots, _):
            self.sourceEntries = entries
            self.availableSourceFiles = entries.map(\.displayPath)
            self.isRefreshingSourceFiles = isLoading
            self.sourceFilesError = error
            self.isApplyingFromAdapter = true
            self.sourceSearchRoots = roots
            self.isApplyingFromAdapter = false

            applyOpenSourceTabs(tabs, activeTabID: activeTabID, activeLocation: activeLoc)

        case .evaluationCompleted:
            break

        case .consoleBatch(let batch):
            appendConsoleBatch(batch)

        case .wireTraceBatch(let traces):
            appendWireTraceBatch(traces)

        case .activityChanged(let hydrating):
            let wasHydrating = self.isLoadingContent
            self.isLoadingContent = hydrating
            self.activeLoadingLabel = hydrating ? "Syncing target state…" : nil
            if wasHydrating && !hydrating {
                triggerLoadCompleteFlash()
            }

        case .errorRaised(let notice):
            let spans = [
                StyledLogSpan("[\(notice.title)] ", kind: .statusError),
                StyledLogSpan(notice.message + "\n", kind: .plain)
            ]
            let line = ConsoleLine(
                timestamp: notice.timestamp,
                stream: .log,
                text: "[\(notice.title)] \(notice.message)\n",
                prettySpans: spans,
                compactSpans: spans
            )
            appendFormattedConsoleLines([line])
        }
    }

    private func applyOpenSourceTabs(
        _ tabs: [OpenSourceDocument],
        activeTabID: String?,
        activeLocation: SourceLocation?
    ) {
        self.openSourceTabs = tabs.map { doc in
            OpenSourceTab(
                path: doc.filePath,
                lines: doc.content.components(separatedBy: .newlines),
                origin: doc.origin
            )
        }

        if let activeTabID, let activeDoc = tabs.first(where: { $0.id == activeTabID }) {
            self.activeSourceFile = activeDoc.filePath
            let split = activeDoc.content.components(separatedBy: .newlines)
            if activeDoc.content.hasPrefix("// Source file not found on disk:") {
                self.activeSourceLines = []
                self.activeSourceMissingPath = activeDoc.filePath
            } else {
                self.activeSourceLines = split
                self.activeSourceMissingPath = nil
            }
        } else {
            self.activeSourceFile = nil
            self.activeSourceLines = []
            self.activeSourceMissingPath = nil
        }

        if let loc = activeLocation {
            self.activeSourceLine = loc.line
        } else if tabs.isEmpty {
            self.activeSourceLine = nil
        }
    }

    private func applyFullSnapshot(_ snap: UISessionSnapshot) {
        applyStatus(kind: snap.status, stopInfo: snap.stopInfo)
        self.sessionInfo = snap.sessionInfo
        self.capabilities = snap.capabilities
        self.activeProfile = snap.activeProfile
        if let info = snap.sessionInfo {
            self.architecture = info.architecture
        }
        self.threads = snap.threads
        self.stackFrames = snap.frames
        self.currentThreadID = snap.selectedThreadID
        self.selectedFrameIndex = snap.selectedFrameIndex
        self.stackChunk = snap.stackChunk
        self.disassemblyItems = snap.disassembly
        self.branchArrows = snap.branchArrows
        self.activeCodeLocation = snap.activeCodeLocation
        self.navigationHistory = UINavigationFlags(canGoBack: snap.canNavigateBack, canGoForward: snap.canNavigateForward)
        self.disassemblyMode = snap.disassemblyMode
        self.disassemblySyntax = snap.disassemblySyntax
        self.registers = snap.registers
        self.changedRegisterNames = snap.changedRegisterNames
        self.flagBits = snap.flagBits
        self.locals = snap.locals
        self.watches = snap.watches
        self.changedVariableNames = snap.changedVariableIDs
        self.breakpoints = snap.breakpoints
        self.memoryRegions = snap.memoryRegions
        self.hexChunk = snap.memoryChunk
        self.changedHexOffsets = snap.changedHexOffsets
        self.hexBaseAddress = snap.selectedMemoryAddress
        self.hexMemorySpace = snap.activeMemorySpace
        self.selectedInspectorBytes = snap.valueInspector?.bytes ?? Data()
        self.selectedInspectorLabel = snap.valueInspector?.label ?? ""

        self.sourceEntries = snap.sourceFiles
        self.availableSourceFiles = snap.sourceFiles.map(\.displayPath)
        self.isRefreshingSourceFiles = snap.isLoadingSourceFiles
        self.sourceFilesError = snap.sourceFilesError
        self.isApplyingFromAdapter = true
        self.sourceSearchRoots = snap.searchRoots
        self.isApplyingFromAdapter = false

        applyOpenSourceTabs(snap.openSourceTabs, activeTabID: snap.activeSourceTabID, activeLocation: snap.activeSourceLocation)

        let focusedFrame = snap.frames.first(where: { $0.level == snap.selectedFrameIndex }) ?? snap.frames.first
        self.activePC = focusedFrame?.address ?? snap.stopInfo?.address ?? snap.sessionInfo?.initialPC
        self.pcSourceFile = focusedFrame?.location?.fullPath
        let spName = architecture.stackPointerRegister.lowercased()
        self.stackPointerAddress = snap.registers.first(where: { $0.name.lowercased() == spName })?.numericValue.map { Address($0) }

        if snap.status == .disconnected {
            self.consoleLines = []
            self.wireTraces = []
        } else {
            let existingLineIDs = Set(consoleLines.map(\.id))
            let missingEntries = snap.consoleEntries.filter { !existingLineIDs.contains($0.id) }
            if !missingEntries.isEmpty {
                appendConsoleBatch(missingEntries)
            }
            let existingTraceIDs = Set(wireTraces.map(\.id))
            let missingTraces = snap.wireTraces.filter { !existingTraceIDs.contains($0.id) }
            if !missingTraces.isEmpty {
                appendWireTraceBatch(missingTraces)
            }
        }
        self.isLoadingContent = snap.isHydrating
    }

    private func applyStatus(kind: SessionStatusKind, stopInfo: StopInfo?) {
        switch kind {
        case .disconnected:
            self.status = .disconnected
        case .connecting:
            self.status = .connecting
        case .connectedPaused:
            let info = stopInfo ?? StopInfo(reason: .paused)
            self.status = .paused(info)
        case .connectedRunning:
            self.status = .running
        case .exited:
            self.status = .exited
        case .error(let msg):
            self.status = .error(msg)
        }
    }

    private func appendConsoleBatch(_ batch: [ConsoleEntry]) {
        guard !batch.isEmpty else { return }
        let formatted: [ConsoleLine] = batch.map { entry in
            let pretty = LogPrettyFormatter.formatConsoleEntry(
                stream: entry.stream,
                text: entry.text,
                timestamp: entry.timestamp,
                prettyPrint: true
            )
            let compact = LogPrettyFormatter.formatConsoleEntry(
                stream: entry.stream,
                text: entry.text,
                timestamp: entry.timestamp,
                prettyPrint: false
            )
            return ConsoleLine(
                id: entry.id,
                timestamp: entry.timestamp,
                stream: entry.stream,
                text: entry.text,
                prettySpans: pretty,
                compactSpans: compact,
                isWirePacket: false
            )
        }
        appendFormattedConsoleLines(formatted)
    }

    private func appendWireTraceBatch(_ traces: [WireTraceRecord]) {
        guard !traces.isEmpty else { return }
        wireTraces.append(contentsOf: traces)
        if wireTraces.count > 2_000 {
            wireTraces.removeFirst(wireTraces.count - 2_000)
        }

        let didTX = traces.contains { $0.direction == .outbound }
        let didRX = traces.contains { $0.direction == .inbound || $0.direction == .error }
        if didTX { pulseTxLED() }
        if didRX { pulseRxLED() }

        let formatted: [ConsoleLine] = traces.map { trace in
            let pretty = LogPrettyFormatter.formatWireTrace(trace, prettyPrint: true)
            let compact = LogPrettyFormatter.formatWireTrace(trace, prettyPrint: false)
            let plain = LogPrettyFormatter.renderPlain(pretty)
            return ConsoleLine(
                id: trace.id,
                timestamp: trace.timestamp,
                stream: .log,
                text: plain,
                prettySpans: pretty,
                compactSpans: compact,
                isWirePacket: true
            )
        }
        appendFormattedConsoleLines(formatted)
    }

    private func appendFormattedConsoleLines(_ batch: [ConsoleLine]) {
        consoleLines.append(contentsOf: batch)
        if consoleLines.count > 4_000 {
            consoleLines.removeFirst(consoleLines.count - 4_000)
        }
    }

    private func pulseTxLED() {
        wireTxActive = true
        txResetTask?.cancel()
        txResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 140_000_000)
            self?.wireTxActive = false
        }
    }

    private func pulseRxLED() {
        wireRxActive = true
        rxResetTask?.cancel()
        rxResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 140_000_000)
            self?.wireRxActive = false
        }
    }

    private func triggerLoadCompleteFlash() {
        showLoadCompleteFlash = true
        flashDismissTask?.cancel()
        flashDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            self?.showLoadCompleteFlash = false
        }
    }
}
