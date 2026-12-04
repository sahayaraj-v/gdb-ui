import Foundation
import DebuggerCore

/// Production GDB/MI3 driver tailored for local programs, gdbserver, QEMU, OSDev, and remote/cross GDB targets.
public actor GDBMI3Backend: DebuggerDriver {
    public nonisolated let id: String = "gdb-mi3"
    public nonisolated let displayName: String = "GDB/MI3 (Local / Remote / QEMU)"

    public nonisolated let profile: AdapterDriverProfile = AdapterDriverProfile(
        id: "gdb-mi3",
        displayName: "GDB/MI3 (Local / Remote / Cross)",
        subtitle: "Connect to local ELF binaries, gdbserver, QEMU stubs, OpenOCD, or SSH GDB via MI3",
        iconSystemName: "network",
        supportsTestConnection: true,
        defaultTransport: .localProcess,
        supportedTransports: [
            TransportPreset(transport: .localProcess, label: "Local Executable"),
            TransportPreset(transport: .remoteTCP, label: "Remote TCP / gdbserver / QEMU"),
            TransportPreset(transport: .sshRemote, label: "SSH Remote GDB")
        ],
        fields: [
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.gdbBinaryPath,
                label: "GDB Binary",
                kind: .executablePath,
                section: "Debugger Binary",
                placeholder: GDBPathDetector.defaultPath(),
                defaultValue: .string(GDBPathDetector.defaultPath()),
                detectedCandidates: GDBPathDetector.discoverInstalledBinaries()
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.architecture,
                label: "Target Architecture",
                kind: .picker,
                section: "Target",
                defaultValue: .string(TargetArchitecture.aarch64.rawValue),
                options: TargetArchitecture.allCases.filter { $0 != .jvm }.map {
                    ConfigFieldOption(value: $0.rawValue, label: $0.displayName)
                }
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.executablePath,
                label: "Executable ELF / Binary",
                kind: .filePath,
                section: "Local Program",
                placeholder: "/path/to/program",
                visibleWhen: ConfigFieldCondition(transports: [.localProcess])
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.executableArgs,
                label: "Program Arguments",
                kind: .text,
                section: "Local Program",
                placeholder: "arg1 arg2",
                visibleWhen: ConfigFieldCondition(transports: [.localProcess])
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.workingDirectory,
                label: "Working Directory",
                kind: .directoryPath,
                section: "Local Program",
                placeholder: "/path/to/cwd",
                visibleWhen: ConfigFieldCondition(transports: [.localProcess, .sshRemote])
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.stopOnEntry,
                label: "Stop on Entry (starti / break main)",
                kind: .toggle,
                section: "Local Program",
                defaultValue: .bool(true),
                visibleWhen: ConfigFieldCondition(transports: [.localProcess])
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.sshTarget,
                label: "SSH Destination",
                kind: .text,
                section: "SSH Remote",
                placeholder: "user@remote-host",
                visibleWhen: ConfigFieldCondition(transports: [.sshRemote])
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.host,
                label: "Remote Host",
                kind: .text,
                section: "Remote Target",
                placeholder: "127.0.0.1",
                defaultValue: .string("127.0.0.1"),
                visibleWhen: ConfigFieldCondition(transports: [.remoteTCP, .sshRemote])
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.port,
                label: "Remote Port",
                kind: .integer,
                section: "Remote Target",
                placeholder: "1234",
                defaultValue: .int(1234),
                visibleWhen: ConfigFieldCondition(transports: [.remoteTCP, .sshRemote])
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.useExtendedRemote,
                label: "Use target extended-remote",
                kind: .toggle,
                section: "Remote Target",
                defaultValue: .bool(false),
                visibleWhen: ConfigFieldCondition(transports: [.remoteTCP, .sshRemote])
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.symbolFilePath,
                label: "Symbol File (ELF / DWARF)",
                kind: .filePath,
                section: "Symbols & Disassembly",
                placeholder: "/path/to/kernel.elf"
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.symbolTextOffset,
                label: "Symbol .text Offset (Hex)",
                kind: .text,
                section: "Symbols & Disassembly",
                placeholder: "0x0 (optional)"
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.disassemblySyntax,
                label: "x86 Disassembly Syntax",
                kind: .picker,
                section: "Symbols & Disassembly",
                defaultValue: .string(DisassemblySyntax.intel.rawValue),
                options: DisassemblySyntax.allCases.map {
                    ConfigFieldOption(value: $0.rawValue, label: $0.displayName)
                }
            )
        ]
    )

    public nonisolated let capabilities: DriverCapabilities = DriverCapabilities(
        supportsStepInstruction: true,
        supportsReadMemory: true,
        supportsWriteMemory: true,
        supportsPhysicalMemory: true,
        supportsHardwareBreakpoints: true,
        supportsWatchpoints: true,
        supportsNativeConditions: true,
        supportsNativeHitCount: true,
        supportsDisassembly: true,
        supportsRegisters: true,
        supportsReverseExecution: false,
        supportsLiveEvaluation: true,
        supportsRuntimeReset: true,
        supportsDynamicArchitectureSwitch: true,
        supportsSymbolRelocation: true,
        supportsSetNextStatement: true,
        supportsClassPrepareEvents: false,
        prefersSourceFilesBrowser: false,
        usesBytecodeAddressing: false,
        supportsBreakpointLocations: true,
        breakpointModel: .imperative,
        defaultDisassemblySyntax: .intel,
        consolePrompt: "(gdb)",
        consoleTitle: "GDB Console",
        secondaryConsole: SecondaryConsoleSpec(
            id: "monitor",
            title: "Target Monitor",
            prompt: "(monitor)",
            placeholder: "Enter target monitor command (e.g. info mem)…",
            quickCommands: ["info mem", "info registers", "system_reset"]
        ),
        customActions: [
            CustomActionDescriptor(
                id: "gdb-monitor-info-mem",
                title: "Target Monitor: info mem",
                subtitle: "Query QEMU/stub MMU page table mappings",
                iconSystemName: "memorychip",
                command: "info mem"
            ),
            CustomActionDescriptor(
                id: "gdb-monitor-system-reset",
                title: "Target Monitor: system_reset",
                subtitle: "Reset QEMU / remote stub machine",
                iconSystemName: "arrow.counterclockwise",
                command: "system_reset"
            )
        ]
    )

    public nonisolated let events: AsyncStream<DriverEvent>
    private let eventContinuation: AsyncStream<DriverEvent>.Continuation

    private let transport = MI3Transport()
    private var readerTask: Task<Void, Never>?
    private var wirePumpTask: Task<Void, Never>?
    private var registerNames: [String] = []
    private var currentArch: TargetArchitecture = .aarch64
    private var currentSyntax: DisassemblySyntax = .intel
    private var activeWatches: [String: String] = [:] // handle -> expression
    private var isConnected = false
    private var isConnecting = false
    private var isRemoteSession = false
    private var hasStartedLocalProcess = false
    private var hasExited = false

    public static var descriptor: DriverDescriptor {
        let sample = GDBMI3Backend()
        return DriverDescriptor(
            profile: sample.profile,
            capabilities: sample.capabilities
        ) {
            GDBMI3Backend()
        }
    }

    public init() {
        var cont: AsyncStream<DriverEvent>.Continuation!
        self.events = AsyncStream<DriverEvent> { continuation in
            cont = continuation
        }
        self.eventContinuation = cont
    }

    // MARK: - Session Lifecycle

    public func testConnection(config: TargetConnectionConfig) async -> ConnectionTestResult {
        var checks: [ConnectionTestCheck] = []
        let fm = FileManager.default

        if config.transport == .sshRemote {
            let trimmedSSH = config.sshTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedSSH.isEmpty {
                checks.append(ConnectionTestCheck(label: "SSH Target", passed: false, detail: "Enter user@host for SSH remote GDB."))
                return ConnectionTestResult(success: false, summary: "SSH target is missing", checks: checks)
            }
            checks.append(ConnectionTestCheck(label: "SSH Target", passed: true, detail: trimmedSSH))
        } else {
            let bin = config.gdbBinaryPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if bin.isEmpty || !fm.isExecutableFile(atPath: bin) {
                checks.append(ConnectionTestCheck(
                    label: "GDB Binary",
                    passed: false,
                    detail: "Not found or not executable: \(bin.isEmpty ? "(empty)" : bin)"
                ))
                return ConnectionTestResult(success: false, summary: "GDB binary not found", checks: checks)
            }
            checks.append(ConnectionTestCheck(label: "GDB Binary", passed: true, detail: bin))
        }

        let probeBinary = !config.symbolFilePath.isEmpty ? config.symbolFilePath : (config.transport == .localProcess ? config.executablePath : "")
        if !probeBinary.isEmpty {
            let exists = fm.fileExists(atPath: probeBinary)
            checks.append(ConnectionTestCheck(
                label: config.transport == .localProcess ? "Executable" : "Symbol File",
                passed: exists,
                detail: exists ? probeBinary : "File not found: \(probeBinary)"
            ))
            if !exists {
                return ConnectionTestResult(success: false, summary: "Target binary does not exist", checks: checks)
            }
        }

        let probe = MI3Transport()
        let executable: String
        let args: [String]
        if config.transport == .sshRemote {
            executable = "/usr/bin/ssh"
            args = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", config.sshTarget, config.gdbBinaryPath, "--interpreter=mi3", "--quiet", "--nx"]
        } else {
            executable = config.gdbBinaryPath
            args = ["--interpreter=mi3", "--quiet", "--nx"]
        }

        do {
            try await probe.start(
                executable: executable,
                arguments: args,
                workingDirectory: config.workingDirectory.isEmpty ? nil : config.workingDirectory
            )
        } catch {
            checks.append(ConnectionTestCheck(label: "GDB/MI3 Handshake", passed: false, detail: error.localizedDescription))
            return ConnectionTestResult(success: false, summary: "Failed to launch GDB", checks: checks)
        }

        defer {
            Task { await probe.stop() }
        }

        do {
            _ = try? await probe.send("-gdb-set pagination off")
            _ = try? await probe.send("-gdb-set confirm off")
            _ = try? await probe.send("-gdb-set debuginfod enabled off")
            _ = try? await probe.send("-gdb-set remotetimeout 4")

            let verResp = try await probe.send("-gdb-version", captureConsole: true)
            let firstVerLine = verResp.capturedConsole
                .components(separatedBy: .newlines)
                .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? "GDB/MI3 responded"
            checks.append(ConnectionTestCheck(label: "GDB/MI3 Handshake", passed: true, detail: firstVerLine))

            if config.architecture != .unknown {
                let archResp = try await probe.send("-gdb-set architecture \(config.architecture.rawValue)")
                if archResp.isError {
                    checks.append(ConnectionTestCheck(label: "Architecture (\(config.architecture.displayName))", passed: false, detail: archResp.errorMessage))
                    return ConnectionTestResult(success: false, summary: "GDB does not support \(config.architecture.displayName)", checks: checks)
                }
                checks.append(ConnectionTestCheck(label: "Architecture", passed: true, detail: config.architecture.displayName))
            }

            if config.transport == .remoteTCP || (config.transport == .sshRemote && !config.host.isEmpty && config.port > 0) {
                let mode = config.useExtendedRemote ? "extended-remote" : "remote"
                let targetResp = try await probe.send("-target-select \(mode) \(config.host):\(config.port)")
                if targetResp.isError {
                    checks.append(ConnectionTestCheck(
                        label: "Remote Target (\(config.host):\(config.port))",
                        passed: false,
                        detail: targetResp.errorMessage
                    ))
                    return ConnectionTestResult(success: false, summary: "Remote target unreachable", checks: checks)
                }

                var pcDetail = "Connected via \(mode) to \(config.host):\(config.port)"
                if let frameResp = try? await probe.send("-stack-list-frames 0 0"),
                   let addr = frameResp.results["stack"]?.namedListValue?.first?.1["addr"]?.stringValue {
                    pcDetail += " (PC: \(addr))"
                }
                checks.append(ConnectionTestCheck(label: "Remote Target", passed: true, detail: pcDetail))
                // Disconnect without detaching so QEMU / gdbserver stays paused at its current PC
                let discResp = try? await probe.send("-target-disconnect")
                if discResp == nil || discResp?.isError == true {
                    _ = try? await probe.send("-target-detach")
                }
            }

            return ConnectionTestResult(success: true, summary: "Connection test succeeded", checks: checks)
        } catch {
            checks.append(ConnectionTestCheck(label: "GDB/MI3 Probe", passed: false, detail: error.localizedDescription))
            return ConnectionTestResult(success: false, summary: "Connection test failed", checks: checks)
        }
    }

    public func connect(config: TargetConnectionConfig) async throws -> SessionInfo {
        let executable: String
        let args: [String]

        switch config.transport {
        case .sshRemote:
            executable = "/usr/bin/ssh"
            args = [config.sshTarget, config.gdbBinaryPath, "--interpreter=mi3", "--quiet", "--nx"]
        default:
            executable = config.gdbBinaryPath
            args = ["--interpreter=mi3", "--quiet", "--nx"]
        }

        isConnecting = true
        hasExited = false
        hasStartedLocalProcess = false
        defer { isConnecting = false }

        try await transport.start(
            executable: executable,
            arguments: args,
            workingDirectory: config.workingDirectory.isEmpty ? nil : config.workingDirectory
        )

        startRecordPump()
        isConnected = true
        isRemoteSession = config.transport != .localProcess
        currentArch = config.architecture

        // Prevent GDB from hanging on interactive debuginfod prompts or pagination
        _ = try? await runMI("-gdb-set pagination off")
        _ = try? await runMI("-gdb-set confirm off")
        _ = try? await runMI("-gdb-set debuginfod enabled off")

        if config.architecture != .unknown {
            _ = try? await runMI("-gdb-set architecture \(config.architecture.rawValue)")
        }

        if config.architecture == .x86_64 || config.architecture == .x86_32 || config.architecture == .x86_16 {
            _ = try? await runMI("-gdb-set disassembly-flavor \(config.disassemblySyntax.rawValue)")
        }

        let targetBinary = !config.symbolFilePath.isEmpty ? config.symbolFilePath : config.executablePath
        if !targetBinary.isEmpty {
            try await loadSymbols(path: targetBinary, textOffset: config.symbolTextOffset)
        }

        switch config.transport {
        case .remoteTCP:
            let mode = config.useExtendedRemote ? "extended-remote" : "remote"
            _ = try await runMI("-target-select \(mode) \(config.host):\(config.port)")
        case .sshRemote:
            if !config.host.isEmpty && config.port > 0 {
                let mode = config.useExtendedRemote ? "extended-remote" : "remote"
                _ = try? await runMI("-target-select \(mode) \(config.host):\(config.port)")
            }
        case .localProcess:
            if !config.workingDirectory.isEmpty {
                _ = try? await runMI("-environment-cd \"\(escapeMI(config.workingDirectory))\"")
            }
            if !config.executableArgs.isEmpty {
                _ = try? await runMI("-exec-arguments \(config.executableArgs)")
            }
            if config.stopOnEntry {
                _ = try? await runMI("-break-insert -t main")
                _ = try await runMI("-exec-run")
                hasStartedLocalProcess = true
            }
        case .mockFixture:
            break
        }

        try await refreshRegisterNames()

        let frames = (try? await fetchStackFrames(threadID: nil, range: 0..<1)) ?? []
        let initialPC = frames.first?.address
        let title: String
        if config.transport == .localProcess && !targetBinary.isEmpty {
            title = (targetBinary as NSString).lastPathComponent + " (local)"
        } else if !config.symbolFilePath.isEmpty {
            title = (config.symbolFilePath as NSString).lastPathComponent + " (\(config.host):\(config.port))"
        } else {
            title = "Remote \(config.host):\(config.port)"
        }

        let info = SessionInfo(
            backendID: id,
            targetTitle: title,
            architecture: currentArch,
            initialPC: initialPC,
            isRemote: config.transport != .localProcess,
            consolePrompt: "(gdb)",
            consoleTitle: "GDB Console"
        )
        return info
    }

    public func disconnect(killTarget: Bool) async throws {
        if isConnected && !hasExited {
            if !activeWatches.isEmpty {
                await releaseVariableHandles(Array(activeWatches.keys))
            }
            if killTarget {
                _ = try? await runMI("-interpreter-exec console \"kill\"", timeoutSeconds: 1.5)
            } else if isRemoteSession {
                // Use -target-disconnect so remote targets stay paused instead of resuming
                if (try? await runMI("-target-disconnect", timeoutSeconds: 1.5)) == nil {
                    _ = try? await runMI("-target-detach", timeoutSeconds: 1.5)
                }
            } else {
                _ = try? await runMI("-target-detach", timeoutSeconds: 1.5)
            }
        }
        readerTask?.cancel()
        readerTask = nil
        wirePumpTask?.cancel()
        wirePumpTask = nil
        await transport.stop()
        isConnected = false
        isRemoteSession = false
        hasStartedLocalProcess = false
        hasExited = false
        registerNames.removeAll()
        activeWatches.removeAll()
        eventContinuation.yield(.disconnected(reason: "Disconnected"))
    }

    public func loadSymbols(path: String, textOffset: Address?) async throws {
        let escaped = escapeMI(path)
        if let offset = textOffset {
            _ = try await runMI("-interpreter-exec console \"add-symbol-file \\\"\(escaped)\\\" \(offset.shortHex)\"")
        } else {
            _ = try await runMI("-file-exec-and-symbols \"\(escaped)\"")
        }
        let name = (path as NSString).lastPathComponent
        eventContinuation.yield(.modulesChanged([SymbolModule(name: name, path: path, baseAddress: textOffset, hasDebugSymbols: true)]))
    }

    public func setArchitecture(_ arch: TargetArchitecture) async throws {
        guard arch != .unknown else { return }
        _ = try await runMI("-gdb-set architecture \(arch.rawValue)")
        currentArch = arch
        try await refreshRegisterNames()
    }

    public func setDisassemblySyntax(_ syntax: DisassemblySyntax) async throws {
        _ = try? await runMI("-gdb-set disassembly-flavor \(syntax.rawValue)")
    }

    // MARK: - Execution Control

    public func continueExecution() async throws {
        if !isRemoteSession && !hasStartedLocalProcess {
            hasStartedLocalProcess = true
            _ = try await runMI("-exec-run")
        } else {
            _ = try await runMI("-exec-continue")
        }
    }

    public func interrupt() async throws {
        await transport.sendInterruptSignal()
        _ = try? await runMI("-exec-interrupt")
    }

    public func stepOver(granularity: StepGranularity) async throws {
        switch granularity {
        case .sourceLine:
            _ = try await runMI("-exec-next")
        case .instruction:
            _ = try await runMI("-exec-next-instruction")
        }
    }

    public func stepInto(granularity: StepGranularity) async throws {
        switch granularity {
        case .sourceLine:
            _ = try await runMI("-exec-step")
        case .instruction:
            _ = try await runMI("-exec-step-instruction")
        }
    }

    public func stepOut() async throws {
        _ = try await runMI("-exec-finish")
    }

    public func runToAddress(_ address: Address) async throws {
        _ = try await runMI("-break-insert -t *\(address.shortHex)")
        _ = try await runMI("-exec-continue")
    }

    public func setProgramCounter(_ address: Address) async throws {
        let pcReg = currentArch.programCounterRegister
        _ = try await runMI("-gdb-set $\(pcReg)=\(address.shortHex)")
    }

    // MARK: - Breakpoints & Watchpoints

    public func addBreakpoint(_ spec: BreakpointSpec) async throws -> Breakpoint {
        switch spec.kind {
        case .watchWrite, .watchRead, .watchAccess:
            let flag: String
            switch spec.kind {
            case .watchWrite: flag = ""
            case .watchRead: flag = "-r "
            case .watchAccess: flag = "-a "
            default: flag = ""
            }
            let resp = try await runMI("-break-watch \(flag)\(spec.location)")
            let wpt = resp.results["wpt"]?.tupleValue ?? resp.results["hw-rwpt"]?.tupleValue ?? resp.results["hw-awpt"]?.tupleValue
            let num = wpt?["number"]?.stringValue ?? UUID().uuidString
            return Breakpoint(
                id: num,
                kind: spec.kind,
                originalLocation: spec.location,
                enabled: true,
                condition: spec.condition
            )

        case .software, .hardware, .logpoint:
            var flags: [String] = []
            if spec.kind == .hardware { flags.append("-h") }
            if spec.temporary { flags.append("-t") }
            if let cond = spec.condition, !cond.isEmpty {
                flags.append("-c \"\(escapeMI(cond))\"")
            }
            let flagStr = flags.isEmpty ? "" : flags.joined(separator: " ") + " "
            let locArg = spec.location.contains(" ") ? "\"\(escapeMI(spec.location))\"" : spec.location
            let resp = try await runMI("-break-insert \(flagStr)\(locArg)")
            guard let bkptTuple = resp.results["bkpt"]?.tupleValue else {
                throw BackendError.protocolError("Missing bkpt tuple in -break-insert response")
            }
            var bp = parseBreakpointTuple(bkptTuple, overrideKind: spec.kind, logMessage: spec.logMessage)
            if spec.kind == .logpoint, let msg = spec.logMessage {
                let escaped = escapeMI(msg)
                _ = try? await runMI("-break-commands \(bp.id) \"printf \\\"\(escaped)\\\\n\\\"\" \"continue\"")
                bp.logMessage = msg
            }
            return bp
        }
    }

    public func removeBreakpoint(id: String) async throws {
        _ = try await runMI("-break-delete \(id)")
    }

    public func setBreakpointEnabled(id: String, enabled: Bool) async throws {
        _ = try await runMI(enabled ? "-break-enable \(id)" : "-break-disable \(id)")
    }

    public func setBreakpointCondition(id: String, condition: String?) async throws {
        let expr = condition ?? ""
        _ = try await runMI("-break-condition \(id) \(expr)")
    }

    public func listBreakpoints() async throws -> [Breakpoint] {
        let resp = try await runMI("-break-list")
        guard let body = resp.results["BreakpointTable"]?["body"] else { return [] }
        var out: [Breakpoint] = []
        if let named = body.namedListValue {
            for (_, value) in named {
                if let tuple = value.tupleValue {
                    out.append(parseBreakpointTuple(tuple))
                }
            }
        }
        return out
    }

    // MARK: - Threads, Stack, Registers

    public func fetchThreads() async throws -> [ThreadInfo] {
        let resp = try await runMI("-thread-info")
        let currentID = resp.results["current-thread-id"]?.stringValue
        guard let list = resp.results["threads"]?.listValue else { return [] }

        return list.compactMap { entry -> ThreadInfo? in
            guard let t = entry.tupleValue, let id = t["id"]?.stringValue else { return nil }
            let targetID = t["target-id"]?.stringValue ?? "CPU \(id)"
            let name = t["name"]?.stringValue ?? targetID
            let state = t["state"]?.stringValue ?? "stopped"
            let core = t["core"]?.stringValue
            let frame = t["frame"]?.tupleValue
            let pc = frame?["addr"]?.stringValue.flatMap(Address.init(hexString:))
            let fn = frame?["func"]?.stringValue
            return ThreadInfo(
                id: id,
                name: name,
                targetID: targetID,
                state: state,
                core: core,
                pc: pc,
                functionName: fn,
                isCurrent: id == currentID
            )
        }
    }

    public func selectThread(id: String) async throws {
        _ = try await runMI("-thread-select \(id)")
    }

    public func fetchStackFrames(threadID: String?, range: Range<Int>) async throws -> [StackFrame] {
        let threadFlag = threadID.map { "--thread \($0) " } ?? ""
        let low = range.lowerBound
        let high = max(low, range.upperBound - 1)
        let resp = try await runMI("-stack-list-frames \(threadFlag)\(low) \(high)")

        guard let stack = resp.results["stack"]?.namedListValue else { return [] }
        return stack.compactMap { (_, val) -> StackFrame? in
            guard let t = val.tupleValue,
                  let levelStr = t["level"]?.stringValue, let level = Int(levelStr),
                  let addrStr = t["addr"]?.stringValue, let addr = Address(hexString: addrStr)
            else { return nil }

            let fn = t["func"]?.stringValue ?? "??"
            let file = t["file"]?.stringValue
            let full = t["fullname"]?.stringValue ?? file
            let line = t["line"]?.stringValue.flatMap(Int.init)
            let loc = (file != nil && line != nil) ? SourceLocation(file: file!, fullPath: full, line: line!) : nil
            let arch = t["arch"]?.stringValue.map(TargetArchitecture.fromGDBString)
            return StackFrame(level: level, address: addr, functionName: fn, location: loc, architecture: arch)
        }
    }

    public func fetchRegisters(threadID: String?, frameIndex: Int) async throws -> [RegisterValue] {
        if registerNames.isEmpty {
            try await refreshRegisterNames()
        }
        let scope = try await buildThreadFrameOptions(threadID: threadID, frameIndex: frameIndex)
        let resp = try await runMI("-data-list-register-values \(scope)x")
        guard let values = resp.results["register-values"]?.listValue else { return [] }

        var out: [RegisterValue] = []
        for entry in values {
            guard let tuple = entry.tupleValue,
                  let numStr = tuple["number"]?.stringValue, let num = Int(numStr),
                  let valStr = tuple["value"]?.stringValue,
                  num >= 0, num < registerNames.count
            else { continue }

            let name = registerNames[num]
            guard !name.isEmpty else { continue }
            let group = RegisterClassifier.classify(name: name, architecture: currentArch)
            out.append(RegisterValue(number: num, name: name, rawHex: valStr, group: group))
        }
        return out
    }

    public func writeRegister(name: String, hexValue: String) async throws {
        _ = try await runMI("-gdb-set $\(name)=\(hexValue)")
    }

    // MARK: - Disassembly

    public func disassembleRaw(
        range: DisassemblyRange,
        mode: DisassemblyMode,
        syntax: DisassemblySyntax
    ) async throws -> DriverDisassemblyPayload {
        if (currentArch == .x86_64 || currentArch == .x86_32 || currentArch == .x86_16), syntax != currentSyntax {
            _ = try? await runMI("-gdb-set disassembly-flavor \(syntax.rawValue)")
            currentSyntax = syntax
        }

        let items: [DisassemblyItem]
        switch range {
        case .aroundAddress(let addr, let before, let after):
            let isFixedWidth = (currentArch == .aarch64 || currentArch == .arm32 || currentArch == .riscv64)
            let alignedBefore = isFixedWidth ? (before & ~3) : 0
            let start = (alignedBefore > 0 && addr.rawValue > alignedBefore)
                ? Address((addr.rawValue - alignedBefore) & ~3)
                : addr
            let end = Address(addr.rawValue &+ after)

            if let res = try? await queryDisassembly(start: start, end: end, mode: mode, miMode: 5), !res.isEmpty {
                items = res
            } else if start != addr,
                      let res = try? await queryDisassembly(start: addr, end: end, mode: mode, miMode: 5), !res.isEmpty {
                items = res
            } else if let res = try? await queryDisassembly(start: addr, end: end, mode: mode, miMode: 2), !res.isEmpty {
                items = res
            } else {
                items = try await queryDisassembly(start: addr, end: Address(addr.rawValue &+ 64), mode: mode, miMode: 2)
            }

        case .addressRange(let start, let end):
            if let res = try? await queryDisassembly(start: start, end: end, mode: mode, miMode: 5), !res.isEmpty {
                items = res
            } else {
                items = try await queryDisassembly(start: start, end: end, mode: mode, miMode: 2)
            }

        case .sourceFile(let path, let line, let limit):
            let candidates = [path, (path as NSString).lastPathComponent].filter { !$0.isEmpty }
            var tried = Set<String>()
            var resolved: [DisassemblyItem] = []
            for candidate in candidates where tried.insert(candidate).inserted {
                let escaped = escapeMI(candidate)
                if let resp = try? await runMI("-data-disassemble -f \"\(escaped)\" -l \(max(1, line)) -n \(limit) -- 5") {
                    let parsed = parseDisassemblyResponse(resp, mode: mode)
                    if !parsed.isEmpty { resolved = parsed; break }
                }
                if let resp = try? await runMI("-data-disassemble -f \"\(escaped)\" -l \(max(1, line)) -n \(limit) -- 2") {
                    let parsed = parseDisassemblyResponse(resp, mode: mode)
                    if !parsed.isEmpty { resolved = parsed; break }
                }
            }
            items = resolved
        }

        let insns: [DisassemblyInstruction] = items.compactMap { item in
            if case .instruction(let ins) = item.kind { return ins }
            return nil
        }
        return .native(insns)
    }

    private func queryDisassembly(
        start: Address,
        end: Address,
        mode: DisassemblyMode,
        miMode: Int
    ) async throws -> [DisassemblyItem] {
        let cmd = "-data-disassemble -s \(start.shortHex) -e \(end.shortHex) -- \(miMode)"
        let resp = try await runMI(cmd)
        return parseDisassemblyResponse(resp, mode: mode)
    }

    private func parseDisassemblyResponse(_ resp: MI3CommandResponse, mode: DisassemblyMode) -> [DisassemblyItem] {
        guard let insnsVal = resp.results["asm_insns"] else { return [] }

        if let named = insnsVal.namedListValue {
            var items: [DisassemblyItem] = []
            for (key, groupVal) in named {
                guard let group = groupVal.tupleValue else { continue }
                if key.isEmpty, group["address"] != nil {
                    if let ins = parseInstructionTuple(group) {
                        items.append(DisassemblyItem(instruction: ins))
                    }
                    continue
                }
                let file = group["fullname"]?.stringValue ?? group["file"]?.stringValue ?? ""
                let line = group["line"]?.stringValue.flatMap(Int.init) ?? 0
                if mode == .mixedSourceAndAssembly && !file.isEmpty && line > 0 {
                    items.append(DisassemblyItem(sourceFile: file, line: line))
                }
                if let subList = group["line_asm_insn"]?.listValue {
                    for sub in subList {
                        if let t = sub.tupleValue, let ins = parseInstructionTuple(t, sourceFile: file.isEmpty ? nil : file, sourceLine: line > 0 ? line : nil) {
                            items.append(DisassemblyItem(instruction: ins))
                        }
                    }
                }
            }
            return items
        } else if let flat = insnsVal.listValue {
            return flat.compactMap { entry in
                guard let t = entry.tupleValue, let ins = parseInstructionTuple(t) else { return nil }
                return DisassemblyItem(instruction: ins)
            }
        }
        return []
    }

    // MARK: - Memory & Regions (Virtual + QEMU Physical)

    public func readMemory(address: Address, count: Int, space: MemorySpace) async throws -> MemoryChunk {
        switch space {
        case .virtual:
            let resp = try await runMI("-data-read-memory-bytes \(address.shortHex) \(count)")
            guard let list = resp.results["memory"]?.listValue,
                  let first = list.first?.tupleValue,
                  let hexContents = first["contents"]?.stringValue
            else {
                return MemoryChunk(address: address, space: .virtual, bytes: Data(repeating: 0, count: count), unreadableOffsets: Set(0..<count))
            }
            let bytes = decodeHexBytes(hexContents)
            return MemoryChunk(address: address, space: .virtual, bytes: bytes)

        case .physical:
            let raw = try await executeSecondaryCommand("xp/\(count)xb \(address.shortHex)")
            let parsed = parseQEMUPhysicalDump(raw, expectedCount: count)
            return MemoryChunk(address: address, space: .physical, bytes: parsed)
        }
    }

    public func writeMemory(address: Address, bytes: Data) async throws {
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        _ = try await runMI("-data-write-memory-bytes \(address.shortHex) \"\(hex)\"")
    }

    public func fetchMemoryRegions() async throws -> [MemoryRegion] {
        var regions: [MemoryRegion] = []

        // 1. Live OS virtual memory mappings (Linux / gdbserver)
        if let procMaps = try? await executeConsoleCommand("info proc mappings") {
            regions.append(contentsOf: Self.parseInfoProcMappings(procMaps))
        }

        // 2. QEMU MMU page tables (bare-metal / OSDev kernels)
        if let qemuMem = try? await executeSecondaryCommand("info mem") {
            regions.append(contentsOf: Self.parseQEMUInfoMem(qemuMem))
        }

        // 3. ELF / Target sections (always works even before MMU or on bare-metal ELFs)
        if regions.isEmpty, let infoFiles = try? await executeConsoleCommand("info files") {
            regions.append(contentsOf: Self.parseInfoFilesRegions(infoFiles))
        }

        return regions
    }

    // MARK: - Variables & Expressions

    public func fetchLocals(threadID: String?, frameIndex: Int) async throws -> [VariableNode] {
        let scope = try await buildThreadFrameOptions(threadID: threadID, frameIndex: frameIndex)
        let resp = try await runMI("-stack-list-variables \(scope)--simple-values")
        guard let list = resp.results["variables"]?.listValue else { return [] }
        return list.compactMap { entry -> VariableNode? in
            guard let t = entry.tupleValue, let name = t["name"]?.stringValue else { return nil }
            let typeName = t["type"]?.stringValue ?? "auto"
            let value = t["value"]?.stringValue ?? "{...}"
            let isStructLike = value == "{...}" || typeName.contains("*") || typeName.contains("struct")
            return VariableNode(
                id: "local:\(frameIndex):\(name)",
                name: name,
                expression: name,
                typeName: typeName,
                value: value,
                childCount: isStructLike ? 1 : 0
            )
        }
    }

    public func createWatch(expression: String, threadID: String?, frameIndex: Int) async throws -> VariableNode? {
        if let tid = threadID, !tid.isEmpty {
            _ = try? await runMI("-thread-select \(tid)")
        }
        if frameIndex > 0 {
            _ = try? await runMI("-stack-select-frame \(frameIndex)")
        }
        let escaped = escapeMI(expression)
        let resp = try await runMI("-var-create - * \"\(escaped)\"")
        let handle = resp.results["name"]?.stringValue ?? "var_\(UUID().uuidString.prefix(6))"
        let value = resp.results["value"]?.stringValue ?? ""
        let typeName = resp.results["type"]?.stringValue ?? ""
        let numChild = resp.results["numchild"]?.stringValue.flatMap(Int.init) ?? 0
        activeWatches[handle] = expression
        return VariableNode(id: handle, name: expression, expression: expression, typeName: typeName, value: value, childCount: numChild)
    }

    public func expandVariable(id: String) async throws -> [VariableNode] {
        let varHandle: String
        if id.hasPrefix("local:") {
            let expr = id.split(separator: ":", maxSplits: 2).last.map(String.init) ?? id
            let created = try await createWatch(expression: expr, threadID: nil, frameIndex: 0)
            varHandle = created?.id ?? id
        } else {
            varHandle = id
        }

        let resp = try await runMI("-var-list-children --all-values \"\(escapeMI(varHandle))\"")
        guard let children = resp.results["children"]?.namedListValue else { return [] }
        return children.compactMap { (_, val) -> VariableNode? in
            guard let t = val.tupleValue, let handle = t["name"]?.stringValue else { return nil }
            let exp = t["exp"]?.stringValue ?? handle
            let typeName = t["type"]?.stringValue ?? ""
            let value = t["value"]?.stringValue ?? "{...}"
            let numChild = t["numchild"]?.stringValue.flatMap(Int.init) ?? 0
            return VariableNode(id: handle, name: exp, expression: exp, typeName: typeName, value: value, childCount: numChild)
        }
    }

    public func releaseVariableHandles(_ ids: [String]) async {
        for handle in ids where !handle.hasPrefix("local:") {
            _ = try? await runMI("-var-delete \"\(escapeMI(handle))\"", timeoutSeconds: 2.0)
            activeWatches.removeValue(forKey: handle)
        }
    }

    public func evaluateExpression(_ expr: String, threadID: String?, frameIndex: Int) async throws -> EvalResult {
        let escaped = escapeMI(expr)
        let scope = try await buildThreadFrameOptions(threadID: threadID, frameIndex: frameIndex)
        let resp = try await runMI("-data-evaluate-expression \(scope)\"\(escaped)\"")
        let val = resp.results["value"]?.stringValue ?? ""
        return EvalResult(expression: expr, value: val)
    }

    /// GDB/MI forbids `--frame` without `--thread`. Only emit `--frame` when `--thread` is present,
    /// otherwise select the frame directly when non-zero.
    private func buildThreadFrameOptions(threadID: String?, frameIndex: Int) async throws -> String {
        if let tid = threadID, !tid.isEmpty {
            return "--thread \(tid) --frame \(frameIndex) "
        }
        if frameIndex > 0 {
            _ = try? await runMI("-stack-select-frame \(frameIndex)")
        }
        return ""
    }

    public func selectFrame(threadID: String?, frameIndex: Int) async throws {
        if let tid = threadID, !tid.isEmpty {
            _ = try? await runMI("-thread-select \(tid)")
        }
        _ = try? await runMI("-stack-select-frame \(frameIndex)")
    }

    // MARK: - Console & Target Monitor

    public func executeConsoleCommand(_ command: String) async throws -> String {
        let escaped = escapeMI(command)
        let resp = try await runMI("-interpreter-exec console \"\(escaped)\"", captureConsole: true)
        return resp.capturedConsole
    }

    public func executeSecondaryCommand(_ command: String) async throws -> String {
        let escaped = escapeMI("monitor \(command)")
        let resp = try await runMI("-interpreter-exec console \"\(escaped)\"", captureConsole: true)
        return resp.capturedConsole
    }

    // MARK: - Internal Helpers

    private func runMI(
        _ command: String,
        captureConsole: Bool = false,
        timeoutSeconds: Double = 15.0
    ) async throws -> MI3CommandResponse {
        let resp = try await transport.send(command, captureConsole: captureConsole, timeoutSeconds: timeoutSeconds)
        if resp.isError {
            throw BackendError.commandFailed(command: command, message: resp.errorMessage)
        }
        return resp
    }

    private func refreshRegisterNames() async throws {
        let resp = try await runMI("-data-list-register-names")
        if let list = resp.results["register-names"]?.listValue {
            registerNames = list.map { $0.stringValue ?? "" }
        }
    }

    private func startRecordPump() {
        readerTask?.cancel()
        readerTask = Task { [weak self] in
            guard let self else { return }
            for await record in self.transport.records {
                await self.handleAsyncRecord(record)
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

    private func handleAsyncRecord(_ record: MI3Record) {
        switch record {
        case .execAsync(_, let asyncClass, let results):
            if asyncClass == "running" {
                guard !hasExited else { return }
                eventContinuation.yield(.running)
            } else if asyncClass == "stopped" {
                guard !isConnecting else { return }
                let stop = parseStopInfo(results)
                if stop.reason == .exited {
                    hasExited = true
                }
                eventContinuation.yield(.stopped(stop))
            }
        case .notifyAsync(_, let asyncClass, let results):
            if asyncClass == "thread-group-started" {
                hasExited = false
            } else if asyncClass == "thread-group-exited" {
                guard !isConnecting else { return }
                if !hasExited {
                    hasExited = true
                    if let code = results["exit-code"]?.stringValue {
                        eventContinuation.yield(.consoleOutput(.log, "[Target exited with status \(code)]\n"))
                    }
                    eventContinuation.yield(.stopped(StopInfo(reason: .exited)))
                }
            } else if asyncClass == "gdb-exited" {
                isConnected = false
                if !hasExited {
                    let status = results["status"]?.stringValue ?? "?"
                    eventContinuation.yield(.disconnected(reason: "GDB exited with status \(status)"))
                }
            }
        case .consoleStream(let text):
            eventContinuation.yield(.consoleOutput(.debugger, text))
        case .targetStream(let text):
            eventContinuation.yield(.consoleOutput(.target, text))
        case .logStream(let text):
            eventContinuation.yield(.consoleOutput(.log, text))
        default:
            break
        }
    }

    private func parseStopInfo(_ results: [String: MI3Value]) -> StopInfo {
        let rawReason = results["reason"]?.stringValue ?? ""
        let reason: StopReason
        switch rawReason {
        case "breakpoint-hit": reason = .breakpointHit
        case "watchpoint-trigger", "read-watchpoint-trigger", "access-watchpoint-trigger": reason = .watchpointTrigger
        case "end-stepping-range": reason = .endSteppingRange
        case "function-finished": reason = .functionFinished
        case "signal-received": reason = .signalReceived
        case "exited", "exited-normally": reason = .exited
        default: reason = .paused
        }

        let frame = results["frame"]?.tupleValue
        let addr = frame?["addr"]?.stringValue.flatMap(Address.init(hexString:))
        let fn = frame?["func"]?.stringValue
        let file = frame?["file"]?.stringValue
        let full = frame?["fullname"]?.stringValue ?? file
        let line = frame?["line"]?.stringValue.flatMap(Int.init)
        let loc = (file != nil && line != nil) ? SourceLocation(file: file!, fullPath: full, line: line!) : nil

        if let archStr = frame?["arch"]?.stringValue {
            let detected = TargetArchitecture.fromGDBString(archStr)
            if detected != .unknown { currentArch = detected }
        }

        return StopInfo(
            reason: reason,
            address: addr,
            threadID: results["thread-id"]?.stringValue,
            location: loc,
            functionName: fn,
            breakpointID: results["bkptno"]?.stringValue,
            signalName: results["signal-name"]?.stringValue,
            signalMeaning: results["signal-meaning"]?.stringValue
        )
    }

    private func parseBreakpointTuple(
        _ t: [String: MI3Value],
        overrideKind: BreakpointKind? = nil,
        logMessage: String? = nil
    ) -> Breakpoint {
        let id = t["number"]?.stringValue ?? "?"
        let rawType = t["type"]?.stringValue ?? ""
        let kind: BreakpointKind = overrideKind ?? (rawType.contains("hw") ? .hardware : .software)
        let firstLocTuple = t["locations"]?.listValue?.first?.tupleValue
        let addr = (t["addr"]?.stringValue ?? firstLocTuple?["addr"]?.stringValue).flatMap(Address.init(hexString:))
        var file = t["file"]?.stringValue ?? firstLocTuple?["file"]?.stringValue
        var full = t["fullname"]?.stringValue ?? firstLocTuple?["fullname"]?.stringValue ?? file
        var line = (t["line"]?.stringValue ?? firstLocTuple?["line"]?.stringValue).flatMap(Int.init)
        if (file == nil || line == nil),
           let orig = t["original-location"]?.stringValue,
           let colon = orig.lastIndex(of: ":"),
           let parsedLine = Int(orig[orig.index(after: colon)...]) {
            let parsedFile = String(orig[..<colon])
            if !parsedFile.isEmpty && !parsedFile.hasPrefix("*") {
                file = file ?? parsedFile
                full = full ?? parsedFile
                line = line ?? parsedLine
            }
        }
        let loc = (file != nil && line != nil) ? SourceLocation(file: file!, fullPath: full, line: line!) : nil
        return Breakpoint(
            id: id,
            kind: kind,
            address: addr,
            location: loc,
            symbol: t["func"]?.stringValue,
            originalLocation: t["original-location"]?.stringValue ?? addr?.shortHex ?? "",
            enabled: (t["enabled"]?.stringValue ?? "y") == "y",
            condition: t["cond"]?.stringValue,
            hitCount: t["times"]?.stringValue.flatMap(Int.init) ?? 0,
            logMessage: logMessage
        )
    }

    private func parseInstructionTuple(
        _ t: [String: MI3Value],
        sourceFile: String? = nil,
        sourceLine: Int? = nil
    ) -> DisassemblyInstruction? {
        guard let addrStr = t["address"]?.stringValue, let addr = Address(hexString: addrStr),
              let inst = t["inst"]?.stringValue else { return nil }
        return DisassemblyInstruction(
            address: addr,
            opcodes: t["opcodes"]?.stringValue ?? "",
            fullText: inst,
            functionName: t["func-name"]?.stringValue,
            functionOffset: t["offset"]?.stringValue.flatMap(Int.init),
            sourceFile: sourceFile,
            sourceLine: sourceLine
        )
    }

    private func escapeMI(_ str: String) -> String {
        str.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func decodeHexBytes(_ hex: String) -> Data {
        var data = Data()
        data.reserveCapacity(hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            if let byte = UInt8(hex[idx..<next], radix: 16) {
                data.append(byte)
            }
            idx = next
        }
        return data
    }

    private func parseQEMUPhysicalDump(_ raw: String, expectedCount: Int) -> Data {
        var bytes = Data()
        for line in raw.components(separatedBy: .newlines) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let rhs = line[line.index(after: colon)...]
            for token in rhs.split(whereSeparator: { $0.isWhitespace }) {
                let s = String(token)
                if s.hasPrefix("0x"), let b = UInt8(s.dropFirst(2), radix: 16) {
                    bytes.append(b)
                }
            }
        }
        if bytes.count < expectedCount {
            bytes.append(Data(repeating: 0, count: expectedCount - bytes.count))
        }
        return bytes.prefix(expectedCount)
    }

    /// Fallback for SSH/remote GDB sessions where source exists on the GDB host but not locally on macOS.
    public func fetchVirtualSource(path: String) async -> String? {
        guard isConnected, !path.isEmpty else { return nil }
        guard let output = try? await executeConsoleCommand("list \(path):1,5000"),
              !output.isEmpty,
              !output.contains("No such file or directory"),
              !output.contains("No source file named")
        else { return nil }

        var numbered: [Int: String] = [:]
        var maxLine = 0
        for rawLine in output.components(separatedBy: .newlines) {
            guard let tab = rawLine.firstIndex(of: "\t") else { continue }
            let prefix = rawLine[..<tab].trimmingCharacters(in: .whitespaces)
            guard let num = Int(prefix), num > 0 else { continue }
            let code = String(rawLine[rawLine.index(after: tab)...])
            numbered[num] = code
            if num > maxLine { maxLine = num }
        }
        guard maxLine > 0 else { return nil }
        return (1...maxLine).map { numbered[$0] ?? "" }.joined(separator: "\n")
    }

    public static func parseInfoProcMappings(_ text: String) -> [MemoryRegion] {
        var regions: [MemoryRegion] = []
        for line in text.components(separatedBy: .newlines) {
            // Pattern: 0x555555555000  0x555555556000  0x1000  0x1000  r-xp  /path/to/bin
            let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count >= 4,
                  parts[0].hasPrefix("0x"),
                  parts[1].hasPrefix("0x"),
                  let start = Address(hexString: parts[0]),
                  let end = Address(hexString: parts[1])
            else { continue }

            var perms: MemoryPermissions = []
            var nameStartIdx = 4
            if parts.count >= 5, parts[4].count >= 3,
               parts[4].allSatisfy({ "rwxps-".contains($0) }) {
                let p = parts[4].lowercased()
                if p.contains("r") { perms.insert(.read) }
                if p.contains("w") { perms.insert(.write) }
                if p.contains("x") { perms.insert(.execute) }
                nameStartIdx = 5
            } else {
                perms = [.read]
            }

            let name = parts.count > nameStartIdx
                ? parts[nameStartIdx...].joined(separator: " ")
                : "[anonymous]"
            regions.append(MemoryRegion(start: start, end: end, permissions: perms, name: name))
        }
        return regions
    }

    public static func parseInfoFilesRegions(_ text: String) -> [MemoryRegion] {
        var regions: [MemoryRegion] = []
        for line in text.components(separatedBy: .newlines) {
            // Pattern: \t0x0000555555555040 - 0x000055555555516a is .text [in /path]
            let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count >= 5,
                  parts[0].hasPrefix("0x"),
                  parts[1] == "-",
                  parts[2].hasPrefix("0x"),
                  parts[3] == "is",
                  let start = Address(hexString: parts[0]),
                  let end = Address(hexString: parts[2])
            else { continue }

            let name = parts.dropFirst(4).joined(separator: " ")
            var perms: MemoryPermissions = [.read]
            if name.contains(".text") || name.contains(".init") || name.contains(".plt") || name.contains(".fini") {
                perms.insert(.execute)
            }
            if name.contains(".data") || name.contains(".bss") || name.contains(".got") || name.contains(".dynamic") {
                perms.insert(.write)
            }
            regions.append(MemoryRegion(start: start, end: end, permissions: perms, name: name))
        }
        return regions
    }

    public static func parseQEMUInfoMem(_ text: String) -> [MemoryRegion] {
        var regions: [MemoryRegion] = []
        for line in text.components(separatedBy: .newlines) {
            // Pattern: ffff800000100000-ffff800000104000 0000000000004000 -rw
            let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count >= 3, parts[0].contains("-") else { continue }
            let bounds = parts[0].split(separator: "-")
            guard bounds.count == 2,
                  let start = Address(hexString: String(bounds[0])),
                  let end = Address(hexString: String(bounds[1])) else { continue }
            let permStr = parts[2].lowercased()
            var perms: MemoryPermissions = [.read]
            if permStr.contains("w") { perms.insert(.write) }
            if permStr.contains("x") || (!permStr.contains("nx") && !permStr.contains("w")) {
                perms.insert(.execute)
            }
            regions.append(MemoryRegion(start: start, end: end, permissions: perms, name: "MMU Mapping"))
        }
        return regions
    }

    public func listSourceEntries() async throws -> [SourceFileEntry] {
        let resp = try await runMI("-file-list-exec-source-files", timeoutSeconds: 8.0)
        guard let list = resp.results["files"]?.listValue else { return [] }
        var seen = Set<String>()
        var entries: [SourceFileEntry] = []
        for entry in list {
            guard let t = entry.tupleValue else { continue }
            let fullname = t["fullname"]?.stringValue
            let file = t["file"]?.stringValue
            guard let path = fullname ?? file, !path.isEmpty else { continue }
            if seen.insert(path).inserted {
                let onDisk = fullname.map { FileManager.default.fileExists(atPath: $0) } ?? false
                entries.append(SourceFileEntry(
                    id: path,
                    fileName: URL(fileURLWithPath: path).lastPathComponent,
                    displayPath: file ?? path,
                    fullPath: fullname,
                    origin: onDisk ? .localFilesystem : .symbolDebugInfo,
                    isResolvedOnDisk: onDisk
                ))
            }
        }
        return entries.sorted { $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending }
    }
}
