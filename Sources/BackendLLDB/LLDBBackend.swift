import Foundation
import DebuggerCore

/// Production LLDB driver (via `lldb-dap`) for native macOS Mach-O / ELF executables.
public actor LLDBBackend: DebuggerDriver {
    public nonisolated let id: String = "lldb-dap"
    public nonisolated let displayName: String = "LLDB (macOS Mach-O / arm64)"

    public nonisolated let profile: AdapterDriverProfile = AdapterDriverProfile(
        id: "lldb-dap",
        displayName: "LLDB (macOS Mach-O / ELF)",
        subtitle: "Debug local Apple Silicon / Intel executables via lldb-dap",
        iconSystemName: "laptopcomputer",
        supportsTestConnection: true,
        defaultTransport: .localProcess,
        supportedTransports: [
            TransportPreset(transport: .localProcess, label: "Local Executable")
        ],
        fields: [
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.lldbBinaryPath,
                label: "lldb-dap Binary",
                kind: .executablePath,
                section: "Debugger Binary",
                placeholder: LLDBPathDetector.defaultPath(),
                defaultValue: .string(LLDBPathDetector.defaultPath()),
                detectedCandidates: LLDBPathDetector.discoverInstalledBinaries()
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.architecture,
                label: "Architecture",
                kind: .picker,
                section: "Target",
                defaultValue: .string(TargetArchitecture.aarch64.rawValue),
                options: TargetArchitecture.allCases.filter { $0 != .jvm }.map {
                    ConfigFieldOption(value: $0.rawValue, label: $0.displayName)
                }
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.executablePath,
                label: "Executable Binary",
                kind: .filePath,
                section: "Program",
                placeholder: "/path/to/program"
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.executableArgs,
                label: "Program Arguments",
                kind: .text,
                section: "Program",
                placeholder: "arg1 arg2"
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.workingDirectory,
                label: "Working Directory",
                kind: .directoryPath,
                section: "Program",
                placeholder: "/path/to/cwd"
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.symbolFilePath,
                label: "Debug Symbol File (dSYM / Optional)",
                kind: .filePath,
                section: "Program",
                placeholder: "/path/to/program.dSYM"
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.stopOnEntry,
                label: "Stop on Entry",
                kind: .toggle,
                section: "Program",
                defaultValue: .bool(true)
            )
        ]
    )

    public nonisolated let capabilities: DriverCapabilities = DriverCapabilities(
        supportsStepInstruction: true,
        supportsReadMemory: true,
        supportsWriteMemory: true,
        supportsPhysicalMemory: false,
        supportsHardwareBreakpoints: false,
        supportsWatchpoints: true,
        supportsNativeConditions: true,
        supportsNativeHitCount: true,
        supportsDisassembly: true,
        supportsRegisters: true,
        supportsReverseExecution: false,
        supportsLiveEvaluation: true,
        supportsRuntimeReset: false,
        supportsDynamicArchitectureSwitch: false,
        supportsSymbolRelocation: true,
        supportsSetNextStatement: true,
        supportsClassPrepareEvents: false,
        prefersSourceFilesBrowser: false,
        usesBytecodeAddressing: false,
        supportsBreakpointLocations: true,
        breakpointModel: .declarativeBuckets,
        defaultDisassemblySyntax: .intel,
        consolePrompt: "(lldb)",
        consoleTitle: "LLDB Console"
    )

    public nonisolated let events: AsyncStream<DriverEvent>
    private let eventContinuation: AsyncStream<DriverEvent>.Continuation

    private let transport = DAPTransport()
    private var eventPumpTask: Task<Void, Never>?
    private var wirePumpTask: Task<Void, Never>?
    private var isConnected = false
    private var isConnecting = false
    private var hasExited = false
    private var currentArch: TargetArchitecture = .aarch64
    private var currentThreadID: Int = 1
    private var frameIDByIndex: [Int: Int] = [:]
    private var supportsWriteMemoryRequest = false

    // Handshake waiters used during connect()
    private var initializedWaiter: CheckedContinuation<Void, Never>?
    private var didReceiveInitialized = false
    private var firstStopWaiter: CheckedContinuation<StopInfo?, Never>?
    private var lastStopInfo: StopInfo?

    // Managed breakpoints used when direct imperative calls target the driver
    private struct ManagedBreakpoint {
        var id: String
        var kind: BreakpointKind
        var originalLocation: String
        var enabled: Bool
        var condition: String?
        var logMessage: String?
        var file: String?
        var line: Int?
        var functionName: String?
        var instructionAddress: Address?
        var resolvedAddress: Address?
        var resolvedLocation: SourceLocation?
        var lldbWatchpointID: String?
        var hitCount: Int = 0
    }
    private var managedBreakpoints: [ManagedBreakpoint] = []
    private var nextLocalBPID: Int = 1
    private var activeWatches: [String: String] = [:] // id -> expression

    public static var descriptor: DriverDescriptor {
        let sample = LLDBBackend()
        return DriverDescriptor(
            profile: sample.profile,
            capabilities: sample.capabilities
        ) {
            LLDBBackend()
        }
    }

    public init() {
        var cont: AsyncStream<DriverEvent>.Continuation!
        self.events = AsyncStream<DriverEvent> { continuation in
            cont = continuation
        }
        self.eventContinuation = cont
    }

    // MARK: - Session & Target Lifecycle

    public func testConnection(config: TargetConnectionConfig) async -> ConnectionTestResult {
        var checks: [ConnectionTestCheck] = []
        let fm = FileManager.default

        let dapBin = config.lldbBinaryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if dapBin.isEmpty || !fm.isExecutableFile(atPath: dapBin) {
            checks.append(ConnectionTestCheck(
                label: "lldb-dap Binary",
                passed: false,
                detail: "Not found or not executable: \(dapBin.isEmpty ? "(empty)" : dapBin)"
            ))
            return ConnectionTestResult(success: false, summary: "lldb-dap binary not found", checks: checks)
        }
        checks.append(ConnectionTestCheck(label: "lldb-dap Binary", passed: true, detail: dapBin))

        let programPath = Self.resolvedProgramPath(from: config)
        if programPath.isEmpty {
            checks.append(ConnectionTestCheck(
                label: "Mach-O Executable",
                passed: false,
                detail: "Select a Mach-O executable path to debug."
            ))
            return ConnectionTestResult(success: false, summary: "Executable path is missing", checks: checks)
        }
        if !fm.fileExists(atPath: programPath) {
            checks.append(ConnectionTestCheck(
                label: "Mach-O Executable",
                passed: false,
                detail: "File not found: \(programPath)"
            ))
            return ConnectionTestResult(success: false, summary: "Executable not found", checks: checks)
        }
        if !fm.isExecutableFile(atPath: programPath) {
            checks.append(ConnectionTestCheck(
                label: "Mach-O Executable",
                passed: false,
                detail: "File is not executable (run chmod +x): \(programPath)"
            ))
            return ConnectionTestResult(success: false, summary: "File is not executable", checks: checks)
        }

        if let machInfo = Self.inspectMachO(atPath: programPath) {
            checks.append(ConnectionTestCheck(
                label: "Mach-O Executable",
                passed: true,
                detail: "\(programPath) (\(machInfo.summary))"
            ))
        } else {
            checks.append(ConnectionTestCheck(
                label: "Mach-O Executable",
                passed: false,
                detail: "File does not have a Mach-O header: \(programPath)"
            ))
            return ConnectionTestResult(success: false, summary: "Not a Mach-O binary", checks: checks)
        }

        let probe = DAPTransport(logTraffic: false)
        do {
            try await probe.start(executable: dapBin, arguments: ["--repl-mode", "command"])
        } catch {
            checks.append(ConnectionTestCheck(label: "LLDB DAP Handshake", passed: false, detail: error.localizedDescription))
            return ConnectionTestResult(success: false, summary: "Failed to launch lldb-dap", checks: checks)
        }
        defer { Task { await probe.stop() } }

        do {
            let initResp = try await probe.sendRequest("initialize", arguments: Self.initializeArguments)
            if !initResp.success {
                checks.append(ConnectionTestCheck(label: "LLDB DAP Handshake", passed: false, detail: initResp.errorMessage))
                return ConnectionTestResult(success: false, summary: "LLDB DAP initialize failed", checks: checks)
            }
            let version = initResp.body["$__lldb_version"]?.stringValue?
                .components(separatedBy: .newlines).first ?? "lldb-dap ready"
            checks.append(ConnectionTestCheck(label: "LLDB DAP Handshake", passed: true, detail: version))
            return ConnectionTestResult(success: true, summary: "LLDB ready for Mach-O debugging", checks: checks)
        } catch {
            checks.append(ConnectionTestCheck(label: "LLDB DAP Handshake", passed: false, detail: error.localizedDescription))
            return ConnectionTestResult(success: false, summary: "LLDB DAP probe failed", checks: checks)
        }
    }

    public func connect(config: TargetConnectionConfig) async throws -> SessionInfo {
        let dapBin = config.lldbBinaryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dapBin.isEmpty, FileManager.default.isExecutableFile(atPath: dapBin) else {
            throw BackendError.launchFailed("lldb-dap not found at '\(dapBin)'")
        }

        let programPath = Self.resolvedProgramPath(from: config)
        guard !programPath.isEmpty, FileManager.default.isExecutableFile(atPath: programPath) else {
            throw BackendError.launchFailed("Executable not found or not executable: '\(programPath)'")
        }

        if let machInfo = Self.inspectMachO(atPath: programPath) {
            currentArch = machInfo.architecture
        } else if config.architecture != .unknown {
            currentArch = config.architecture
        } else {
            currentArch = .aarch64
        }

        let cwd: String
        if !config.workingDirectory.isEmpty {
            cwd = config.workingDirectory
        } else {
            cwd = (programPath as NSString).deletingLastPathComponent
        }

        didReceiveInitialized = false
        hasExited = false
        lastStopInfo = nil
        frameIDByIndex.removeAll()
        managedBreakpoints.removeAll()
        activeWatches.removeAll()

        isConnecting = true
        defer { isConnecting = false }

        try await transport.start(
            executable: dapBin,
            arguments: ["--repl-mode", "command"],
            workingDirectory: cwd.isEmpty ? nil : cwd
        )
        startEventPump()
        isConnected = true

        // 1. DAP initialize
        let initResp = try await transport.sendRequest("initialize", arguments: Self.initializeArguments)
        guard initResp.success else {
            throw BackendError.commandFailed(command: "initialize", message: initResp.errorMessage)
        }
        supportsWriteMemoryRequest = initResp.body["supportsWriteMemoryRequest"]?.boolValue ?? false

        // 2. DAP launch (runs concurrently with initialized -> configurationDone handshake)
        let parsedArgs = Self.splitShellArgs(config.executableArgs)
        var launchArgs: [String: DAPValue] = [
            "program": .string(programPath),
            "args": .array(parsedArgs.map { .string($0) }),
            "stopOnEntry": .bool(config.stopOnEntry)
        ]
        if !cwd.isEmpty {
            launchArgs["cwd"] = .string(cwd)
        }

        let launchTask = Task<DAPResponse, Error> {
            try await self.transport.sendRequest("launch", arguments: launchArgs, timeoutSeconds: 20.0)
        }

        // Wait for `initialized` event (with safety timeout so a fast launch error doesn't hang)
        await waitForInitialized(timeoutSeconds: 4.0)

        // 3. DAP configurationDone
        let cfgResp = try? await transport.sendRequest("configurationDone")
        if let cfgResp, !cfgResp.success {
            eventContinuation.yield(.consoleOutput(.log, "configurationDone warning: \(cfgResp.errorMessage)\n"))
        }

        // 4. Verify launch succeeded
        let launchResp = try await launchTask.value
        guard launchResp.success else {
            throw BackendError.commandFailed(command: "launch", message: launchResp.errorMessage)
        }

        // 5. Wait briefly for initial stop when stopOnEntry is enabled
        if config.stopOnEntry, lastStopInfo == nil {
            _ = await waitForFirstStop(timeoutSeconds: 2.5)
        }

        let threads = (try? await fetchThreads()) ?? []
        if let firstTid = threads.first.flatMap({ Int($0.id) }) {
            currentThreadID = firstTid
        }
        let frames = (try? await fetchStackFrames(threadID: String(currentThreadID), range: 0..<1)) ?? []
        let initialPC = frames.first?.address

        let title = (programPath as NSString).lastPathComponent + " (LLDB \(currentArch.displayName))"
        let info = SessionInfo(
            backendID: id,
            targetTitle: title,
            architecture: currentArch,
            initialPC: initialPC,
            isRemote: false,
            consolePrompt: "(lldb)",
            consoleTitle: "LLDB Console"
        )
        return info
    }

    public func disconnect(killTarget: Bool) async throws {
        if isConnected && !hasExited {
            _ = try? await transport.sendRequest("disconnect", arguments: [
                "terminateDebuggee": .bool(killTarget)
            ], timeoutSeconds: 1.5)
        }
        eventPumpTask?.cancel()
        eventPumpTask = nil
        wirePumpTask?.cancel()
        wirePumpTask = nil
        await transport.stop()
        isConnected = false
        hasExited = false
        supportsWriteMemoryRequest = false
        frameIDByIndex.removeAll()
        managedBreakpoints.removeAll()
        activeWatches.removeAll()
        eventContinuation.yield(.disconnected(reason: "Disconnected"))
    }

    public func loadSymbols(path: String, textOffset: Address?) async throws {
        let cmd: String
        if let offset = textOffset {
            cmd = "target symbols add \"\(path)\" && target modules load --file \"\(path)\" __TEXT \(offset.shortHex)"
        } else {
            cmd = "target symbols add \"\(path)\""
        }
        _ = try await executeConsoleCommand(cmd)
        let name = (path as NSString).lastPathComponent
        eventContinuation.yield(.modulesChanged([SymbolModule(name: name, path: path, baseAddress: textOffset, hasDebugSymbols: true)]))
    }

    public func setArchitecture(_ arch: TargetArchitecture) async throws {
        if arch != .unknown {
            currentArch = arch
        }
    }

    // MARK: - Execution Control

    public func continueExecution() async throws {
        let resp = try await transport.sendRequest("continue", arguments: [
            "threadId": .int(currentThreadID)
        ])
        guard resp.success else {
            throw BackendError.commandFailed(command: "continue", message: resp.errorMessage)
        }
        if !hasExited {
            eventContinuation.yield(.running)
        }
    }

    public func interrupt() async throws {
        let resp = try await transport.sendRequest("pause", arguments: [
            "threadId": .int(currentThreadID)
        ])
        guard resp.success else {
            throw BackendError.commandFailed(command: "pause", message: resp.errorMessage)
        }
    }

    public func stepOver(granularity: StepGranularity) async throws {
        let gran = (granularity == .instruction) ? "instruction" : "line"
        let resp = try await transport.sendRequest("next", arguments: [
            "threadId": .int(currentThreadID),
            "granularity": .string(gran)
        ])
        guard resp.success else {
            throw BackendError.commandFailed(command: "next", message: resp.errorMessage)
        }
    }

    public func stepInto(granularity: StepGranularity) async throws {
        let gran = (granularity == .instruction) ? "instruction" : "line"
        let resp = try await transport.sendRequest("stepIn", arguments: [
            "threadId": .int(currentThreadID),
            "granularity": .string(gran)
        ])
        guard resp.success else {
            throw BackendError.commandFailed(command: "stepIn", message: resp.errorMessage)
        }
    }

    public func stepOut() async throws {
        let resp = try await transport.sendRequest("stepOut", arguments: [
            "threadId": .int(currentThreadID)
        ])
        guard resp.success else {
            throw BackendError.commandFailed(command: "stepOut", message: resp.errorMessage)
        }
    }

    public func runToAddress(_ address: Address) async throws {
        _ = try await executeConsoleCommand("thread until -a \(address.shortHex)")
    }

    public func setProgramCounter(_ address: Address) async throws {
        let pcReg = currentArch.programCounterRegister
        _ = try await executeConsoleCommand("register write \(pcReg) \(address.shortHex)")
    }

    // MARK: - Breakpoints & Watchpoints

    public func addBreakpoint(_ spec: BreakpointSpec) async throws -> Breakpoint {
        switch spec.kind {
        case .watchWrite, .watchRead, .watchAccess:
            let watchFlag: String
            switch spec.kind {
            case .watchWrite: watchFlag = "-w write"
            case .watchRead: watchFlag = "-w read"
            case .watchAccess: watchFlag = "-w read_write"
            default: watchFlag = "-w write"
            }
            let output = try await executeConsoleCommand("watchpoint set expression \(watchFlag) -- \(spec.location)")
            var wpID: String? = nil
            if let wpRange = output.range(of: #"Watchpoint\s+(\d+)\s*:"#, options: .regularExpression) {
                let digits = output[wpRange].filter(\.isNumber)
                if !digits.isEmpty { wpID = String(digits) }
            }
            let id = "\(nextLocalBPID)"
            nextLocalBPID += 1
            let managed = ManagedBreakpoint(
                id: id,
                kind: spec.kind,
                originalLocation: spec.location,
                enabled: true,
                condition: spec.condition,
                logMessage: spec.logMessage,
                lldbWatchpointID: wpID
            )
            managedBreakpoints.append(managed)
            return toPublicBreakpoint(managed)

        case .software, .hardware, .logpoint:
            let id = "\(nextLocalBPID)"
            nextLocalBPID += 1
            var managed = ManagedBreakpoint(
                id: id,
                kind: spec.kind,
                originalLocation: spec.location,
                enabled: true,
                condition: spec.condition,
                logMessage: spec.logMessage
            )

            let loc = spec.location.trimmingCharacters(in: .whitespacesAndNewlines)
            if loc.hasPrefix("*"), let addr = Address(hexString: String(loc.dropFirst())) {
                managed.instructionAddress = addr
                managedBreakpoints.append(managed)
                try await syncInstructionBreakpoints()
            } else if let addr = Address(hexString: loc) {
                managed.instructionAddress = addr
                managedBreakpoints.append(managed)
                try await syncInstructionBreakpoints()
            } else if let colon = loc.lastIndex(of: ":"),
                      let line = Int(loc[loc.index(after: colon)...]) {
                let file = String(loc[..<colon])
                managed.file = file
                managed.line = line
                managedBreakpoints.append(managed)
                try await syncSourceBreakpoints(forFile: file)
            } else {
                managed.functionName = loc
                managedBreakpoints.append(managed)
                try await syncFunctionBreakpoints()
            }

            let updated = managedBreakpoints.first(where: { $0.id == id }) ?? managed
            return toPublicBreakpoint(updated)
        }
    }

    public func removeBreakpoint(id: String) async throws {
        guard let idx = managedBreakpoints.firstIndex(where: { $0.id == id }) else { return }
        let removed = managedBreakpoints.remove(at: idx)
        if let file = removed.file {
            try await syncSourceBreakpoints(forFile: file)
        } else if removed.functionName != nil {
            try await syncFunctionBreakpoints()
        } else if removed.instructionAddress != nil {
            try await syncInstructionBreakpoints()
        } else if removed.kind == .watchWrite || removed.kind == .watchRead || removed.kind == .watchAccess {
            let targetWPID = removed.lldbWatchpointID ?? id
            _ = try? await executeConsoleCommand("watchpoint delete \(targetWPID)")
        }
    }

    public func setBreakpointEnabled(id: String, enabled: Bool) async throws {
        guard let idx = managedBreakpoints.firstIndex(where: { $0.id == id }) else { return }
        managedBreakpoints[idx].enabled = enabled
        let item = managedBreakpoints[idx]
        if let file = item.file {
            try await syncSourceBreakpoints(forFile: file)
        } else if item.functionName != nil {
            try await syncFunctionBreakpoints()
        } else if item.instructionAddress != nil {
            try await syncInstructionBreakpoints()
        }
    }

    public func setBreakpointCondition(id: String, condition: String?) async throws {
        guard let idx = managedBreakpoints.firstIndex(where: { $0.id == id }) else { return }
        managedBreakpoints[idx].condition = condition
        let item = managedBreakpoints[idx]
        if let file = item.file {
            try await syncSourceBreakpoints(forFile: file)
        } else if item.functionName != nil {
            try await syncFunctionBreakpoints()
        } else if item.instructionAddress != nil {
            try await syncInstructionBreakpoints()
        }
    }

    public func listBreakpoints() async throws -> [Breakpoint] {
        managedBreakpoints.map(toPublicBreakpoint)
    }

    public func syncSourceBreakpoints(file: String, specs: [BreakpointSpec]) async throws -> [Breakpoint] {
        let stdPath = URL(fileURLWithPath: file).standardizedFileURL.path
        let dapBPs: [DAPValue] = specs.compactMap { spec in
            guard let colon = spec.location.lastIndex(of: ":"),
                  let line = Int(spec.location[spec.location.index(after: colon)...])
            else { return nil }
            var dict: [String: DAPValue] = ["line": .int(line)]
            if let cond = spec.condition, !cond.isEmpty { dict["condition"] = .string(cond) }
            if let log = spec.logMessage, !log.isEmpty { dict["logMessage"] = .string(log) }
            return .object(dict)
        }
        let resp = try await transport.sendRequest("setBreakpoints", arguments: [
            "source": .object([
                "name": .string((stdPath as NSString).lastPathComponent),
                "path": .string(stdPath)
            ]),
            "breakpoints": .array(dapBPs),
            "sourceModified": .bool(false)
        ])
        guard resp.success else {
            throw BackendError.commandFailed(command: "setBreakpoints", message: resp.errorMessage)
        }
        let raw = resp.body["breakpoints"]?.arrayValue ?? []
        var out: [Breakpoint] = []
        for (i, spec) in specs.enumerated() {
            let entry = i < raw.count ? raw[i] : .null
            let dapID = entry["id"]?.intValue.map(String.init) ?? "dap-src-\(stdPath.hashValue)-\(i)"
            let line = entry["line"]?.intValue ?? Int(spec.location.split(separator: ":").last ?? "1") ?? 1
            let verified = entry["verified"]?.boolValue ?? false
            let addr = entry["instructionReference"]?.stringValue.flatMap(Address.init(hexString:))
            out.append(Breakpoint(
                id: dapID,
                kind: spec.kind,
                address: addr,
                location: SourceLocation(file: stdPath, line: line),
                originalLocation: spec.location,
                enabled: spec.isEnabled,
                condition: spec.condition,
                logMessage: spec.logMessage,
                isResolved: verified,
                isPending: !verified
            ))
        }
        return out
    }

    public func syncFunctionBreakpoints(specs: [BreakpointSpec]) async throws -> [Breakpoint] {
        let dapBPs: [DAPValue] = specs.map { spec in
            var dict: [String: DAPValue] = ["name": .string(spec.location)]
            if let cond = spec.condition, !cond.isEmpty { dict["condition"] = .string(cond) }
            return .object(dict)
        }
        let resp = try await transport.sendRequest("setFunctionBreakpoints", arguments: [
            "breakpoints": .array(dapBPs)
        ])
        guard resp.success else {
            throw BackendError.commandFailed(command: "setFunctionBreakpoints", message: resp.errorMessage)
        }
        let raw = resp.body["breakpoints"]?.arrayValue ?? []
        var out: [Breakpoint] = []
        for (i, spec) in specs.enumerated() {
            let entry = i < raw.count ? raw[i] : .null
            let dapID = entry["id"]?.intValue.map(String.init) ?? "dap-fn-\(spec.location)-\(i)"
            let verified = entry["verified"]?.boolValue ?? false
            let addr = entry["instructionReference"]?.stringValue.flatMap(Address.init(hexString:))
            let loc: SourceLocation? = entry["line"]?.intValue.map { line in
                SourceLocation(file: entry["source"]?["path"]?.stringValue ?? spec.location, line: line)
            }
            out.append(Breakpoint(
                id: dapID,
                kind: spec.kind,
                address: addr,
                location: loc,
                symbol: spec.location,
                originalLocation: spec.location,
                enabled: spec.isEnabled,
                condition: spec.condition,
                logMessage: spec.logMessage,
                isResolved: verified,
                isPending: !verified
            ))
        }
        return out
    }

    public func syncInstructionBreakpoints(addresses: [Address]) async throws -> [Breakpoint] {
        let dapBPs: [DAPValue] = addresses.map { addr in
            .object(["instructionReference": .string(addr.shortHex)])
        }
        let resp = try await transport.sendRequest("setInstructionBreakpoints", arguments: [
            "breakpoints": .array(dapBPs)
        ])
        guard resp.success else {
            throw BackendError.commandFailed(command: "setInstructionBreakpoints", message: resp.errorMessage)
        }
        let raw = resp.body["breakpoints"]?.arrayValue ?? []
        var out: [Breakpoint] = []
        for (i, addr) in addresses.enumerated() {
            let entry = i < raw.count ? raw[i] : .null
            let dapID = entry["id"]?.intValue.map(String.init) ?? "dap-ins-\(addr.rawValue)"
            let verified = entry["verified"]?.boolValue ?? false
            let resolvedAddr = entry["instructionReference"]?.stringValue.flatMap(Address.init(hexString:)) ?? addr
            out.append(Breakpoint(
                id: dapID,
                kind: .software,
                address: resolvedAddr,
                originalLocation: "*\(addr.formattedHex())",
                enabled: true,
                isResolved: verified,
                isPending: !verified
            ))
        }
        return out
    }

    public func listSourceEntries() async throws -> [SourceFileEntry] {
        guard let resp = try? await transport.sendRequest("loadedSources"), resp.success,
              let list = resp.body["sources"]?.arrayValue else {
            return []
        }
        var seen = Set<String>()
        var entries: [SourceFileEntry] = []
        for s in list {
            let path = s["path"]?.stringValue ?? s["name"]?.stringValue ?? ""
            guard !path.isEmpty, seen.insert(path).inserted else { continue }
            let onDisk = FileManager.default.fileExists(atPath: path)
            entries.append(SourceFileEntry(
                id: path,
                fileName: s["name"]?.stringValue ?? URL(fileURLWithPath: path).lastPathComponent,
                displayPath: path,
                fullPath: onDisk ? path : nil,
                origin: onDisk ? .localFilesystem : .symbolDebugInfo,
                isResolvedOnDisk: onDisk
            ))
        }
        return entries.sorted { $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending }
    }

    // MARK: - Threads, Stack, Registers

    public func fetchThreads() async throws -> [ThreadInfo] {
        let resp = try await transport.sendRequest("threads")
        guard resp.success, let list = resp.body["threads"]?.arrayValue else { return [] }

        return list.compactMap { entry -> ThreadInfo? in
            guard let tid = entry["id"]?.intValue else { return nil }
            let name = entry["name"]?.stringValue ?? "Thread \(tid)"
            return ThreadInfo(
                id: String(tid),
                name: name.isEmpty ? "Thread \(tid)" : name,
                targetID: "Thread \(tid)",
                state: "stopped",
                core: nil,
                pc: nil,
                functionName: nil,
                isCurrent: tid == currentThreadID
            )
        }
    }

    public func selectThread(id: String) async throws {
        if let tid = Int(id) {
            currentThreadID = tid
        }
    }

    public func fetchStackFrames(threadID: String?, range: Range<Int>) async throws -> [StackFrame] {
        let tid = threadID.flatMap(Int.init) ?? currentThreadID
        let resp = try await transport.sendRequest("stackTrace", arguments: [
            "threadId": .int(tid),
            "startFrame": .int(range.lowerBound),
            "levels": .int(max(1, range.count))
        ])
        guard resp.success, let rawFrames = resp.body["stackFrames"]?.arrayValue else { return [] }

        if range.lowerBound == 0 {
            frameIDByIndex.removeAll()
        }

        var frames: [StackFrame] = []
        for (offset, entry) in rawFrames.enumerated() {
            let level = range.lowerBound + offset
            if let dapFrameID = entry["id"]?.intValue {
                frameIDByIndex[level] = dapFrameID
            }
            let addrStr = entry["instructionPointerReference"]?.stringValue ?? "0x0"
            let addr = Address(hexString: addrStr) ?? Address(0)
            let name = entry["name"]?.stringValue ?? "??"

            var loc: SourceLocation? = nil
            if let src = entry["source"],
               (src["sourceReference"]?.intValue ?? 0) == 0,
               let path = src["path"]?.stringValue ?? src["name"]?.stringValue,
               let line = entry["line"]?.intValue, line > 0 {
                let shortName = src["name"]?.stringValue ?? (path as NSString).lastPathComponent
                loc = SourceLocation(file: shortName, fullPath: path, line: line)
            }

            frames.append(StackFrame(
                level: level,
                address: addr,
                functionName: name,
                location: loc,
                architecture: currentArch
            ))
        }
        return frames
    }

    public func fetchRegisters(threadID: String?, frameIndex: Int) async throws -> [RegisterValue] {
        guard let dapFrameID = try await resolveDAPFrameID(threadID: threadID, frameIndex: frameIndex) else {
            return []
        }

        let scopesResp = try await transport.sendRequest("scopes", arguments: [
            "frameId": .int(dapFrameID)
        ])
        guard scopesResp.success, let scopes = scopesResp.body["scopes"]?.arrayValue else { return [] }
        guard let regScope = scopes.first(where: { ($0["name"]?.stringValue ?? "").lowercased().contains("register") }),
              let regRef = regScope["variablesReference"]?.intValue, regRef > 0
        else { return [] }

        let groupsResp = try await transport.sendRequest("variables", arguments: [
            "variablesReference": .int(regRef)
        ])
        guard groupsResp.success, let groups = groupsResp.body["variables"]?.arrayValue else { return [] }

        var out: [RegisterValue] = []
        var regNum = 0

        for entry in groups {
            let childRef = entry["variablesReference"]?.intValue ?? 0
            if childRef > 0 {
                let bankName = (entry["name"]?.stringValue ?? "").lowercased()
                let bankResp = try? await transport.sendRequest("variables", arguments: [
                    "variablesReference": .int(childRef)
                ])
                guard let bankVars = bankResp?.body["variables"]?.arrayValue else { continue }
                for reg in bankVars {
                    guard let rawName = reg["name"]?.stringValue, !rawName.isEmpty else { continue }
                    let rawValue = reg["value"]?.stringValue ?? "0x0"
                    let (hexPart, valueNote) = Self.splitRegisterValue(rawValue)
                    let (name, annotation) = Self.canonicalRegister(name: rawName, annotation: valueNote, architecture: currentArch)
                    var group = RegisterClassifier.classify(name: name, architecture: currentArch)
                    if group == .general && (bankName.contains("floating") || bankName.contains("vector") || bankName.contains("simd")) {
                        group = .simd
                    } else if group == .general && bankName.contains("exception") {
                        group = .system
                    }
                    out.append(RegisterValue(number: regNum, name: name, rawHex: hexPart, group: group, annotation: annotation))
                    regNum += 1
                }
            } else if let rawName = entry["name"]?.stringValue, !rawName.isEmpty {
                let rawValue = entry["value"]?.stringValue ?? "0x0"
                let (hexPart, valueNote) = Self.splitRegisterValue(rawValue)
                let (name, annotation) = Self.canonicalRegister(name: rawName, annotation: valueNote, architecture: currentArch)
                let group = RegisterClassifier.classify(name: name, architecture: currentArch)
                out.append(RegisterValue(number: regNum, name: name, rawHex: hexPart, group: group, annotation: annotation))
                regNum += 1
            }
        }

        return out
    }

    public func writeRegister(name: String, hexValue: String) async throws {
        _ = try await executeConsoleCommand("register write \(name) \(hexValue)")
    }

    // MARK: - Disassembly & Source

    public func disassembleRaw(
        range: DisassemblyRange,
        mode: DisassemblyMode,
        syntax: DisassemblySyntax
    ) async throws -> DriverDisassemblyPayload {
        let baseAddr: Address
        let instructionOffset: Int
        let instructionCount: Int

        switch range {
        case .aroundAddress(let addr, let before, let after):
            baseAddr = addr
            if currentArch == .aarch64 || currentArch == .arm32 || currentArch == .riscv64 {
                instructionOffset = -Int(min(before / 4, 24))
                instructionCount = Int(min((before + after) / 4, 96))
            } else {
                instructionOffset = 0
                instructionCount = 64
            }
        case .addressRange(let start, let end):
            baseAddr = start
            instructionOffset = 0
            let span = end.rawValue > start.rawValue ? end.rawValue - start.rawValue : 128
            instructionCount = max(16, min(128, Int(span / 4)))
        case .sourceFile(let path, let line, let limit):
            let basename = (path as NSString).lastPathComponent
            var resolvedAddr: Address? = nil
            if line > 1,
               let out = try? await executeConsoleCommand("image lookup -f \"\(basename)\" -l \(line)") {
                resolvedAddr = Self.extractFirstHexAddress(from: out)
            }
            if resolvedAddr == nil,
               let out = try? await executeConsoleCommand("source info -f \"\(basename)\"") {
                resolvedAddr = Self.extractFirstHexAddress(from: out)
            }
            guard let found = resolvedAddr else { return .native([]) }
            baseAddr = found
            instructionOffset = 0
            instructionCount = max(32, limit)
        }

        let resp = try await transport.sendRequest("disassemble", arguments: [
            "memoryReference": .string(baseAddr.shortHex),
            "offset": .int(0),
            "instructionOffset": .int(instructionOffset),
            "instructionCount": .int(max(16, instructionCount)),
            "resolveSymbols": .bool(true)
        ])

        guard resp.success, let rawInsns = resp.body["instructions"]?.arrayValue else {
            if !resp.success {
                throw BackendError.commandFailed(command: "disassemble", message: resp.errorMessage)
            }
            return .native([])
        }

        var instructions: [DisassemblyInstruction] = []
        var activeFile: String? = nil
        var activeLine: Int? = nil
        var lastSymbol: String? = nil

        for entry in rawInsns {
            guard let addrStr = entry["address"]?.stringValue,
                  let addr = Address(hexString: addrStr),
                  let text = entry["instruction"]?.stringValue
            else { continue }

            let bytes = entry["instructionBytes"]?.stringValue ?? ""
            if let sym = entry["symbol"]?.stringValue, !sym.isEmpty {
                lastSymbol = sym
            }

            if let loc = entry["location"],
               (loc["sourceReference"]?.intValue ?? 0) == 0,
               let path = loc["path"]?.stringValue ?? loc["name"]?.stringValue {
                activeFile = path
                activeLine = entry["line"]?.intValue
            } else if let line = entry["line"]?.intValue, activeFile != nil {
                activeLine = line
            }

            instructions.append(DisassemblyInstruction(
                address: addr,
                opcodes: bytes,
                fullText: text,
                functionName: lastSymbol,
                sourceFile: activeFile,
                sourceLine: activeLine
            ))
        }

        return .native(instructions)
    }

    public func fetchVirtualSource(path: String) async -> String? {
        nil
    }

    // MARK: - Memory & Regions

    public func readMemory(address: Address, count: Int, space: MemorySpace) async throws -> MemoryChunk {
        let resp = try await transport.sendRequest("readMemory", arguments: [
            "memoryReference": .string(address.shortHex),
            "offset": .int(0),
            "count": .int(count)
        ])

        guard resp.success else {
            return MemoryChunk(
                address: address,
                space: space,
                bytes: Data(repeating: 0, count: count),
                unreadableOffsets: Set(0..<count)
            )
        }

        let b64 = resp.body["data"]?.stringValue ?? ""
        var data = Data(base64Encoded: b64) ?? Data()
        var unreadable = Set<Int>()
        if data.count < count {
            for idx in data.count..<count {
                unreadable.insert(idx)
            }
            data.append(Data(repeating: 0, count: count - data.count))
        }
        return MemoryChunk(address: address, space: space, bytes: data.prefix(count), unreadableOffsets: unreadable)
    }

    public func writeMemory(address: Address, bytes: Data) async throws {
        guard !bytes.isEmpty else { return }
        if supportsWriteMemoryRequest {
            let resp = try await transport.sendRequest("writeMemory", arguments: [
                "memoryReference": .string(address.shortHex),
                "offset": .int(0),
                "data": .string(bytes.base64EncodedString())
            ])
            guard resp.success else {
                throw BackendError.commandFailed(command: "writeMemory", message: resp.errorMessage)
            }
        } else {
            // Apple's lldb-dap (Xcode 16 / lldb-1700) does not advertise supportsWriteMemoryRequest
            // and terminates the debug session on raw DAP writeMemory requests; use LLDB CLI `memory write`.
            let byteTokens = bytes.map { String(format: "0x%02x", $0) }.joined(separator: " ")
            _ = try await executeConsoleCommand("memory write \(address.shortHex) \(byteTokens)")
        }
    }

    public func fetchMemoryRegions() async throws -> [MemoryRegion] {
        guard let output = try? await executeConsoleCommand("memory region --all") else { return [] }
        return Self.parseLLDBMemoryRegions(output)
    }

    // MARK: - Variables & Expressions

    public func fetchLocals(threadID: String?, frameIndex: Int) async throws -> [VariableNode] {
        guard let dapFrameID = try await resolveDAPFrameID(threadID: threadID, frameIndex: frameIndex) else {
            return []
        }

        let scopesResp = try await transport.sendRequest("scopes", arguments: [
            "frameId": .int(dapFrameID)
        ])
        guard scopesResp.success, let scopes = scopesResp.body["scopes"]?.arrayValue else { return [] }

        var nodes: [VariableNode] = []
        for scope in scopes {
            let scopeName = (scope["name"]?.stringValue ?? "").lowercased()
            guard scopeName.contains("local") || scopeName.contains("argument"),
                  let ref = scope["variablesReference"]?.intValue, ref > 0
            else { continue }

            if let varsResp = try? await transport.sendRequest("variables", arguments: [
                "variablesReference": .int(ref)
            ]), varsResp.success, let vars = varsResp.body["variables"]?.arrayValue {
                for v in vars {
                    if let node = parseDAPVariable(v) {
                        nodes.append(node)
                    }
                }
            }
        }
        return nodes
    }

    public func createWatch(expression: String, threadID: String?, frameIndex: Int) async throws -> VariableNode? {
        let dapFrameID = try? await resolveDAPFrameID(threadID: threadID, frameIndex: frameIndex)
        var args: [String: DAPValue] = [
            "expression": .string(expression),
            "context": .string("watch")
        ]
        if let dapFrameID {
            args["frameId"] = .int(dapFrameID)
        }
        let resp = try await transport.sendRequest("evaluate", arguments: args)
        guard resp.success else {
            throw BackendError.commandFailed(command: "evaluate", message: resp.errorMessage)
        }

        let result = resp.body["result"]?.stringValue ?? ""
        let typeName = resp.body["type"]?.stringValue ?? "auto"
        let varRef = resp.body["variablesReference"]?.intValue ?? 0
        let id = varRef > 0 ? String(varRef) : "watch_\(UUID().uuidString.prefix(6))"
        activeWatches[id] = expression

        return VariableNode(
            id: id,
            name: expression,
            expression: expression,
            typeName: typeName,
            value: result,
            childCount: varRef > 0 ? 1 : 0
        )
    }

    public func expandVariable(id: String) async throws -> [VariableNode] {
        guard let ref = Int(id), ref > 0 else { return [] }
        let resp = try await transport.sendRequest("variables", arguments: [
            "variablesReference": .int(ref)
        ])
        guard resp.success, let vars = resp.body["variables"]?.arrayValue else { return [] }
        return vars.compactMap(parseDAPVariable)
    }

    public func releaseVariableHandles(_ ids: [String]) async {
        for id in ids {
            activeWatches.removeValue(forKey: id)
        }
    }

    public func evaluateExpression(_ expr: String, threadID: String?, frameIndex: Int) async throws -> EvalResult {
        let dapFrameID = try? await resolveDAPFrameID(threadID: threadID, frameIndex: frameIndex)
        var args: [String: DAPValue] = [
            "expression": .string(expr),
            "context": .string("hover")
        ]
        if let dapFrameID {
            args["frameId"] = .int(dapFrameID)
        }
        let resp = try await transport.sendRequest("evaluate", arguments: args)
        guard resp.success else {
            throw BackendError.commandFailed(command: "evaluate", message: resp.errorMessage)
        }
        return EvalResult(
            expression: expr,
            value: resp.body["result"]?.stringValue ?? "",
            typeName: resp.body["type"]?.stringValue
        )
    }

    public func selectFrame(threadID: String?, frameIndex: Int) async throws {
        if let tid = threadID, let intTid = Int(tid) {
            currentThreadID = intTid
        }
        _ = try? await resolveDAPFrameID(threadID: threadID, frameIndex: frameIndex)
    }

    // MARK: - Console

    public func executeConsoleCommand(_ command: String) async throws -> String {
        let dapFrameID = frameIDByIndex[0]
        var args: [String: DAPValue] = [
            "expression": .string(command),
            "context": .string("repl")
        ]
        if let dapFrameID {
            args["frameId"] = .int(dapFrameID)
        }
        let resp = try await transport.sendRequest("evaluate", arguments: args)
        if !resp.success {
            throw BackendError.commandFailed(command: command, message: resp.errorMessage)
        }
        return resp.body["result"]?.stringValue ?? ""
    }

    // MARK: - Private DAP Sync & Helpers

    private static let initializeArguments: [String: DAPValue] = [
        "clientID": .string("gdb-ui"),
        "clientName": .string("gdb-ui"),
        "adapterID": .string("lldb-dap"),
        "pathFormat": .string("path"),
        "linesStartAt1": .bool(true),
        "columnsStartAt1": .bool(true),
        "supportsVariableType": .bool(true),
        "supportsMemoryReferences": .bool(true),
        "supportsInvalidatedEvent": .bool(true)
    ]

    private func resolveDAPFrameID(threadID: String?, frameIndex: Int) async throws -> Int? {
        if let cached = frameIDByIndex[frameIndex] {
            return cached
        }
        _ = try await fetchStackFrames(threadID: threadID, range: 0..<(frameIndex + 4))
        return frameIDByIndex[frameIndex]
    }

    private func parseDAPVariable(_ entry: DAPValue) -> VariableNode? {
        guard let name = entry["name"]?.stringValue else { return nil }
        let value = entry["value"]?.stringValue ?? ""
        let typeName = entry["type"]?.stringValue ?? "auto"
        let varRef = entry["variablesReference"]?.intValue ?? 0
        let id = varRef > 0 ? String(varRef) : "var:\(name):\(UUID().uuidString.prefix(4))"
        return VariableNode(
            id: id,
            name: name,
            expression: entry["evaluateName"]?.stringValue ?? name,
            typeName: typeName,
            value: value,
            childCount: varRef > 0 ? 1 : 0
        )
    }

    private func syncSourceBreakpoints(forFile file: String) async throws {
        let matchingIndices = managedBreakpoints.indices.filter {
            managedBreakpoints[$0].file == file && managedBreakpoints[$0].enabled
        }
        let specs: [DAPValue] = matchingIndices.compactMap { idx in
            let bp = managedBreakpoints[idx]
            guard let line = bp.line else { return nil }
            var obj: [String: DAPValue] = ["line": .int(line)]
            if let cond = bp.condition, !cond.isEmpty { obj["condition"] = .string(cond) }
            if let log = bp.logMessage, !log.isEmpty { obj["logMessage"] = .string(log) }
            return .object(obj)
        }

        let resp = try await transport.sendRequest("setBreakpoints", arguments: [
            "source": .object(["path": .string(file)]),
            "breakpoints": .array(specs)
        ])
        guard resp.success else {
            throw BackendError.commandFailed(command: "setBreakpoints", message: resp.errorMessage)
        }
        if let returned = resp.body["breakpoints"]?.arrayValue {
            for (pos, idx) in matchingIndices.enumerated() where pos < returned.count {
                let b = returned[pos]
                if let addrStr = b["instructionReference"]?.stringValue {
                    managedBreakpoints[idx].resolvedAddress = Address(hexString: addrStr)
                }
                let line = b["line"]?.intValue ?? managedBreakpoints[idx].line ?? 1
                let srcPath = b["source"]?["path"]?.stringValue ?? file
                managedBreakpoints[idx].resolvedLocation = SourceLocation(
                    file: (srcPath as NSString).lastPathComponent,
                    fullPath: srcPath,
                    line: line
                )
            }
        }
    }

    private func syncFunctionBreakpoints() async throws {
        let matchingIndices = managedBreakpoints.indices.filter {
            managedBreakpoints[$0].functionName != nil && managedBreakpoints[$0].enabled
        }
        let specs: [DAPValue] = matchingIndices.compactMap { idx in
            let bp = managedBreakpoints[idx]
            guard let fn = bp.functionName else { return nil }
            var obj: [String: DAPValue] = ["name": .string(fn)]
            if let cond = bp.condition, !cond.isEmpty { obj["condition"] = .string(cond) }
            return .object(obj)
        }

        let resp = try await transport.sendRequest("setFunctionBreakpoints", arguments: [
            "breakpoints": .array(specs)
        ])
        guard resp.success else {
            throw BackendError.commandFailed(command: "setFunctionBreakpoints", message: resp.errorMessage)
        }
        if let returned = resp.body["breakpoints"]?.arrayValue {
            for (pos, idx) in matchingIndices.enumerated() where pos < returned.count {
                let b = returned[pos]
                if let addrStr = b["instructionReference"]?.stringValue,
                   let addr = Address(hexString: addrStr),
                   addr.rawValue != UInt64.max {
                    managedBreakpoints[idx].resolvedAddress = addr
                }
                if let src = b["source"],
                   let path = src["path"]?.stringValue ?? src["name"]?.stringValue,
                   let line = b["line"]?.intValue, line > 0 {
                    managedBreakpoints[idx].resolvedLocation = SourceLocation(
                        file: (path as NSString).lastPathComponent,
                        fullPath: path,
                        line: line
                    )
                }
            }
        }
    }

    private func syncInstructionBreakpoints() async throws {
        let matchingIndices = managedBreakpoints.indices.filter {
            managedBreakpoints[$0].instructionAddress != nil && managedBreakpoints[$0].enabled
        }
        let specs: [DAPValue] = matchingIndices.compactMap { idx in
            let bp = managedBreakpoints[idx]
            guard let addr = bp.instructionAddress else { return nil }
            var obj: [String: DAPValue] = ["instructionReference": .string(addr.shortHex)]
            if let cond = bp.condition, !cond.isEmpty { obj["condition"] = .string(cond) }
            return .object(obj)
        }

        let resp = try await transport.sendRequest("setInstructionBreakpoints", arguments: [
            "breakpoints": .array(specs)
        ])
        guard resp.success else {
            throw BackendError.commandFailed(command: "setInstructionBreakpoints", message: resp.errorMessage)
        }
        if let returned = resp.body["breakpoints"]?.arrayValue {
            for (pos, idx) in matchingIndices.enumerated() where pos < returned.count {
                let b = returned[pos]
                if let addrStr = b["instructionReference"]?.stringValue {
                    managedBreakpoints[idx].resolvedAddress = Address(hexString: addrStr)
                } else {
                    managedBreakpoints[idx].resolvedAddress = managedBreakpoints[idx].instructionAddress
                }
            }
        }
    }

    private func toPublicBreakpoint(_ bp: ManagedBreakpoint) -> Breakpoint {
        Breakpoint(
            id: bp.id,
            kind: bp.kind,
            address: bp.resolvedAddress ?? bp.instructionAddress,
            location: bp.resolvedLocation ?? (bp.file != nil && bp.line != nil ? SourceLocation(file: bp.file!, line: bp.line!) : nil),
            symbol: bp.functionName,
            originalLocation: bp.originalLocation,
            enabled: bp.enabled,
            condition: bp.condition,
            hitCount: bp.hitCount,
            logMessage: bp.logMessage
        )
    }

    private func startEventPump() {
        eventPumpTask?.cancel()
        eventPumpTask = Task { [weak self] in
            guard let self else { return }
            for await event in self.transport.events {
                await self.handleDAPEvent(event)
            }
        }
        wirePumpTask?.cancel()
        wirePumpTask = Task { [weak self] in
            guard let self else { return }
            for await trace in self.transport.wireTraces {
                self.eventContinuation.yield(.wireTrace(trace))
            }
        }
    }

    private func handleDAPEvent(_ event: DAPEvent) {
        switch event.event {
        case "initialized":
            didReceiveInitialized = true
            if let waiter = initializedWaiter {
                initializedWaiter = nil
                waiter.resume()
            }

        case "continued":
            eventContinuation.yield(.running)

        case "stopped":
            frameIDByIndex.removeAll()
            if let tid = event.body["threadId"]?.intValue, tid > 0 {
                currentThreadID = tid
            }
            let rawReason = (event.body["reason"]?.stringValue ?? "").lowercased()
            let rawDesc = (event.body["description"]?.stringValue ?? "").lowercased()
            let reason: StopReason
            if rawReason.contains("data breakpoint") || rawReason.contains("watchpoint") || rawDesc.contains("watchpoint") {
                reason = .watchpointTrigger
            } else if rawReason.contains("breakpoint") {
                reason = .breakpointHit
            } else {
                switch rawReason {
                case "step": reason = .endSteppingRange
                case "exception", "signal": reason = .signalReceived
                case "entry", "pause": reason = .paused
                default: reason = .paused
                }
            }

            let stop = StopInfo(
                reason: reason,
                address: nil,
                threadID: String(currentThreadID),
                location: nil,
                functionName: nil,
                breakpointID: event.body["hitBreakpointIds"]?.arrayValue?.first?.intValue.map(String.init),
                signalName: event.body["text"]?.stringValue,
                signalMeaning: event.body["description"]?.stringValue
            )
            lastStopInfo = stop
            if let waiter = firstStopWaiter {
                firstStopWaiter = nil
                waiter.resume(returning: stop)
            } else if !isConnecting {
                eventContinuation.yield(.stopped(stop))
            }

        case "output":
            let category = (event.body["category"]?.stringValue ?? "console").lowercased()
            let text = event.body["output"]?.stringValue ?? ""
            guard !text.isEmpty else { return }
            let stream: ConsoleStream
            switch category {
            case "stdout": stream = .target
            case "stderr", "wire": stream = .log
            default: stream = .debugger
            }
            eventContinuation.yield(.consoleOutput(stream, text))

        case "exited":
            hasExited = true
            let code = event.body["exitCode"]?.intValue ?? 0
            eventContinuation.yield(.consoleOutput(.log, "[Process exited with status \(code)]\n"))
            eventContinuation.yield(.stopped(StopInfo(reason: .exited)))

        case "terminated":
            let reason = event.body["reason"]?.stringValue ?? "Target terminated"
            if let waiter = initializedWaiter {
                initializedWaiter = nil
                waiter.resume()
            }
            if let waiter = firstStopWaiter {
                firstStopWaiter = nil
                waiter.resume(returning: nil)
            }
            if !hasExited {
                eventContinuation.yield(.disconnected(reason: reason))
            }

        default:
            break
        }
    }

    private func waitForInitialized(timeoutSeconds: Double) async {
        if didReceiveInitialized { return }
        let timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            await self?.resumeInitializedWaiterIfNeeded()
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if didReceiveInitialized {
                cont.resume()
            } else {
                initializedWaiter = cont
            }
        }
        timeout.cancel()
    }

    private func resumeInitializedWaiterIfNeeded() {
        if let waiter = initializedWaiter {
            initializedWaiter = nil
            waiter.resume()
        }
    }

    private func waitForFirstStop(timeoutSeconds: Double) async -> StopInfo? {
        if let existing = lastStopInfo { return existing }
        let timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            await self?.resumeFirstStopWaiterIfNeeded()
        }
        let result = await withCheckedContinuation { (cont: CheckedContinuation<StopInfo?, Never>) in
            if let existing = lastStopInfo {
                cont.resume(returning: existing)
            } else {
                firstStopWaiter = cont
            }
        }
        timeout.cancel()
        return result
    }

    private func resumeFirstStopWaiterIfNeeded() {
        if let waiter = firstStopWaiter {
            firstStopWaiter = nil
            waiter.resume(returning: nil)
        }
    }

    // MARK: - Static Helpers (Mach-O Inspection, Shell Args, Memory Regions)

    public static func resolvedProgramPath(from config: TargetConnectionConfig) -> String {
        let exe = config.executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !exe.isEmpty { return exe }
        return config.symbolFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public struct MachOInfo: Sendable {
        public let architecture: TargetArchitecture
        public let summary: String
    }

    public static func inspectMachO(atPath path: String) -> MachOInfo? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16), data.count >= 8 else { return nil }

        let magic = data.withUnsafeBytes { $0.load(as: UInt32.self) }
        switch magic {
        case 0xFEEDFACF, 0xCFFAEDFE: // MH_MAGIC_64 / MH_CIGAM_64
            let cputype = data.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) }
            if cputype == 0x0100000C { // CPU_TYPE_ARM64
                return MachOInfo(architecture: .aarch64, summary: "Mach-O 64-bit arm64")
            } else if cputype == 0x01000007 { // CPU_TYPE_X86_64
                return MachOInfo(architecture: .x86_64, summary: "Mach-O 64-bit x86_64")
            }
            return MachOInfo(architecture: .aarch64, summary: "Mach-O 64-bit")
        case 0xCAFEBABE, 0xBEBAFECA, 0xCAFEBABF, 0xBFBAFECA: // Universal / Fat Mach-O
            return MachOInfo(architecture: .aarch64, summary: "Mach-O Universal")
        case 0xFEEDFACE, 0xCEFAEDFE: // 32-bit Mach-O
            return MachOInfo(architecture: .arm32, summary: "Mach-O 32-bit")
        default:
            return nil
        }
    }

    /// LLDB reports AArch64 x29/x30 under their ABI aliases `fp`/`lr`. Map them back to the
    /// architectural names so the register list reads x0…x30 contiguously, keeping the role as an annotation.
    /// LLDB accepts both spellings for `register write`, so the canonical name stays writable.
    public static func canonicalRegister(
        name: String,
        annotation: String?,
        architecture: TargetArchitecture
    ) -> (name: String, annotation: String?) {
        guard architecture == .aarch64 else { return (name, annotation) }
        let role: String
        let canonical: String
        switch name.lowercased() {
        case "fp": canonical = "x29"; role = "FP"
        case "lr": canonical = "x30"; role = "LR"
        default: return (name, annotation)
        }
        if let note = annotation, !note.isEmpty {
            return (canonical, "\(role) \(note)")
        }
        return (canonical, role)
    }

    public static func extractFirstHexAddress(from output: String) -> Address? {
        for line in output.components(separatedBy: .newlines) {
            let parts = line.split { ch in
                ch.isWhitespace || ch == "[" || ch == "]" || ch == "(" || ch == ")" || ch == "-" || ch == ","
            }
            for part in parts {
                let s = String(part)
                if (s.hasPrefix("0x") || s.hasPrefix("0X")),
                   let addr = Address(hexString: s),
                   addr.rawValue >= 0x1000 {
                    return addr
                }
            }
        }
        return nil
    }

    public static func splitRegisterValue(_ raw: String) -> (hex: String, annotation: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X"),
           let space = trimmed.firstIndex(where: { $0.isWhitespace }) {
            let hex = String(trimmed[..<space])
            let note = String(trimmed[space...]).trimmingCharacters(in: .whitespaces)
            return (hex, note.isEmpty ? nil : note)
        }
        return (trimmed, nil)
    }

    public static func splitShellArgs(_ input: String) -> [String] {
        var args: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false

        for ch in input {
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch.isWhitespace && !inSingle && !inDouble {
                if !current.isEmpty {
                    args.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { args.append(current) }
        return args
    }

    public static func parseLLDBMemoryRegions(_ output: String) -> [MemoryRegion] {
        var regions: [MemoryRegion] = []
        for line in output.components(separatedBy: .newlines) {
            // Pattern: [0x0000000100000000-0x0000000100004000) r-x /path/to/hello __TEXT
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: ")") else { continue }
            let rangePart = trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]
            let bounds = rangePart.split(separator: "-")
            guard bounds.count == 2,
                  let start = Address(hexString: String(bounds[0])),
                  let end = Address(hexString: String(bounds[1]))
            else { continue }

            let tail = trimmed[trimmed.index(after: closeIdx)...].trimmingCharacters(in: .whitespaces)
            let parts = tail.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).map(String.init)
            var perms: MemoryPermissions = []
            if let permStr = parts.first {
                if permStr.contains("r") { perms.insert(.read) }
                if permStr.contains("w") { perms.insert(.write) }
                if permStr.contains("x") { perms.insert(.execute) }
            }
            let name = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : "[mapped]"
            regions.append(MemoryRegion(start: start, end: end, permissions: perms, name: name.isEmpty ? "[mapped]" : name))
        }
        return regions
    }
}
