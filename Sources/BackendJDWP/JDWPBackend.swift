import Foundation
import DebuggerCore

/// Production Java debugger driver speaking the Java Debug Wire Protocol (JDWP) over TCP.
public actor JDWPBackend: DebuggerDriver {
    public nonisolated let id: String = "jdwp"
    public nonisolated let displayName: String = "Java (JDWP)"

    public nonisolated let profile: AdapterDriverProfile = AdapterDriverProfile(
        id: "jdwp",
        displayName: "Java (JDWP)",
        subtitle: "Attach to any JVM via JDWP TCP socket (-agentlib:jdwp, default port 5005)",
        iconSystemName: "cup.and.saucer",
        supportsTestConnection: true,
        defaultTransport: .remoteTCP,
        supportedTransports: [
            TransportPreset(
                transport: .remoteTCP,
                label: "JDWP Socket Attach",
                helpText: "Start target JVM with: java -agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=5005 Main"
            )
        ],
        fields: [
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.host,
                label: "JVM Host",
                kind: .text,
                section: "JDWP Socket",
                placeholder: "127.0.0.1",
                defaultValue: .string("127.0.0.1")
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.port,
                label: "JDWP Port",
                kind: .integer,
                section: "JDWP Socket",
                placeholder: "5005",
                defaultValue: .int(5005)
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.workingDirectory,
                label: "Java Source Root (Optional)",
                kind: .directoryPath,
                section: "Source Lookup",
                placeholder: "/path/to/src/main/java"
            )
        ]
    )

    public nonisolated let capabilities: DriverCapabilities = DriverCapabilities(
        supportsStepInstruction: true,
        supportsReadMemory: false,
        supportsWriteMemory: false,
        supportsPhysicalMemory: false,
        supportsHardwareBreakpoints: false,
        supportsWatchpoints: false,
        supportsNativeConditions: false,
        supportsNativeHitCount: false,
        supportsDisassembly: true,
        supportsRegisters: false,
        supportsReverseExecution: false,
        supportsLiveEvaluation: true,
        supportsRuntimeReset: false,
        supportsClassPrepareEvents: true,
        prefersSourceFilesBrowser: true,
        usesBytecodeAddressing: true,
        supportsBreakpointLocations: true,
        breakpointModel: .bytecodeLocation,
        defaultDisassemblySyntax: .intel,
        consolePrompt: "(jdwp)",
        consoleTitle: "JDWP Console",
        emptySourcesHint: "VM suspended before application classes loaded — press Continue or open Sources once classes prepare."
    )

    public nonisolated let events: AsyncStream<DriverEvent>
    private let eventContinuation: AsyncStream<DriverEvent>.Continuation

    private let transport = JDWPTransport()
    private var idSizes = JDWPIDSizes()
    private var eventPumpTask: Task<Void, Never>?
    private var logPumpTask: Task<Void, Never>?
    private var wirePumpTask: Task<Void, Never>?
    private var isConnected = false
    private var hasExited = false

    private var currentThreadID: UInt64 = 0
    private var selectedFrameIndex: Int = 0
    private var cachedFrames: [CachedFrame] = []
    private var activeStepRequestID: Int32?
    private var activeRunToRequestID: Int32?
    private var managedBreakpoints: [ManagedBP] = []
    private var nextBPID: Int = 1
    private var watches: [VariableNode] = []

    // Lightweight metadata caches (cleared on disconnect)
    private var classSignatureCache: [UInt64: String] = [:]
    private var classSourceFileCache: [UInt64: String] = [:]
    private var methodInfoCache: [UInt64: [MethodEntry]] = [:]

    private struct CachedFrame {
        let frameID: UInt64
        let threadID: UInt64
        let typeTag: UInt8
        let classID: UInt64
        let methodID: UInt64
        let codeIndex: UInt64
        let methodName: String
        let className: String
        let sourceFile: String?
        let line: Int?
    }

    private struct MethodEntry {
        let id: UInt64
        let name: String
        let signature: String
    }

    private struct ManagedBP {
        let id: String
        let kind: BreakpointKind
        let originalLocation: String
        let fileQuery: String
        let line: Int
        var enabled: Bool
        var condition: String?
        var logMessage: String?
        var hitCount: Int = 0
        var jdwpRequestID: Int32?
        var classPrepareRequestID: Int32?
        var resolvedLocation: SourceLocation?
        var resolvedAddress: Address?
    }

    public static var descriptor: DriverDescriptor {
        let sample = JDWPBackend()
        return DriverDescriptor(
            profile: sample.profile,
            capabilities: sample.capabilities
        ) {
            JDWPBackend()
        }
    }

    public init() {
        var cont: AsyncStream<DriverEvent>.Continuation!
        self.events = AsyncStream<DriverEvent> { c in cont = c }
        self.eventContinuation = cont
    }

    // MARK: - Session & Target Lifecycle

    public func testConnection(config: TargetConnectionConfig) async -> ConnectionTestResult {
        var checks: [ConnectionTestCheck] = []
        let probe = JDWPTransport(logTraffic: false)
        defer { Task { await probe.stop() } }

        do {
            try await probe.connect(host: config.host, port: config.port, timeoutSeconds: 5.0)
            checks.append(ConnectionTestCheck(
                label: "JDWP TCP Handshake",
                passed: true,
                detail: "Connected and completed JDWP-Handshake on \(config.host):\(config.port)"
            ))

            let verReply = try await probe.sendCommand(set: 1, command: 1, timeoutSeconds: 5.0)
            guard verReply.errorCode == 0 else {
                checks.append(ConnectionTestCheck(
                    label: "VirtualMachine.Version",
                    passed: false,
                    detail: "JDWP error code \(verReply.errorCode)"
                ))
                return ConnectionTestResult(success: false, summary: "JDWP version query failed", checks: checks)
            }

            var reader = JDWPReader(verReply.payload)
            let desc = (try? reader.readString()) ?? "JVM"
            let major = (try? reader.readInt32()) ?? 0
            let minor = (try? reader.readInt32()) ?? 0
            let vmVersion = (try? reader.readString()) ?? ""
            let vmName = (try? reader.readString()) ?? ""
            checks.append(ConnectionTestCheck(
                label: "Target JVM",
                passed: true,
                detail: "\(vmName) \(vmVersion) (JDWP \(major).\(minor)) — \(desc.components(separatedBy: .newlines).first ?? desc)"
            ))

            return ConnectionTestResult(success: true, summary: "JDWP connection succeeded", checks: checks)
        } catch {
            checks.append(ConnectionTestCheck(
                label: "JDWP Connection",
                passed: false,
                detail: "\(error.localizedDescription). Ensure JVM is started with -agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=*:\(config.port)"
            ))
            return ConnectionTestResult(success: false, summary: "JDWP connection failed", checks: checks)
        }
    }

    public func connect(config: TargetConnectionConfig) async throws -> SessionInfo {
        hasExited = false
        startLogPump()
        try await transport.connect(host: config.host, port: config.port, timeoutSeconds: 8.0)

        // 1. Query ID sizes
        let idReply = try await sendChecked(set: 1, command: 7)
        var idReader = JDWPReader(idReply.payload)
        self.idSizes = JDWPIDSizes(
            fieldIDSize: Int(try idReader.readInt32()),
            methodIDSize: Int(try idReader.readInt32()),
            objectIDSize: Int(try idReader.readInt32()),
            referenceTypeIDSize: Int(try idReader.readInt32()),
            frameIDSize: Int(try idReader.readInt32())
        )

        // 2. Query VM version
        let verReply = try await sendChecked(set: 1, command: 1)
        var verReader = JDWPReader(verReply.payload)
        let desc = (try? verReader.readString()) ?? "JVM"
        _ = try? verReader.readInt32()
        _ = try? verReader.readInt32()
        let vmVersion = (try? verReader.readString()) ?? ""
        let vmName = (try? verReader.readString()) ?? "Java VM"

        isConnected = true
        startEventPump()

        // 3. Subscribe to VM_DEATH so exit is detected cleanly
        var deathWriter = JDWPWriter()
        deathWriter.writeByte(99) // VM_DEATH
        deathWriter.writeByte(0)  // SUSPEND_NONE
        deathWriter.writeInt32(0) // 0 modifiers
        _ = try? await transport.sendCommand(set: 15, command: 1, payload: deathWriter.data)

        // 4. Only suspend VM if it is not already suspended (JDWP suspend counts are reference-counted;
        //    calling VirtualMachine.Suspend on a `suspend=y` JVM would bump the count to 2 and block Continue).
        let initialThreads = (try? await fetchThreads()) ?? []
        let alreadySuspended = initialThreads.contains(where: { $0.state == "suspended" })
        if !alreadySuspended {
            _ = try? await transport.sendCommand(set: 1, command: 8)
        }

        let threads = alreadySuspended ? initialThreads : ((try? await fetchThreads()) ?? initialThreads)
        if let preferred = threads.first(where: { $0.name == "main" }) ?? threads.first,
           let tid = UInt64(preferred.id) {
            currentThreadID = tid
        }

        let frames = (try? await fetchStackFrames(threadID: currentThreadID > 0 ? String(currentThreadID) : nil, range: 0..<16)) ?? []
        let initialPC = frames.first?.address

        eventContinuation.yield(.consoleOutput(.log, "[JDWP] Connected to \(vmName) \(vmVersion) at \(config.host):\(config.port)\n"))
        eventContinuation.yield(.consoleOutput(.log, "[JDWP] \(desc.trimmingCharacters(in: .whitespacesAndNewlines))\n"))

        let title = "\(config.host):\(config.port) (JVM \(vmVersion))"
        let info = SessionInfo(
            backendID: id,
            targetTitle: title,
            architecture: .jvm,
            initialPC: initialPC,
            isRemote: true,
            consolePrompt: "(jdwp)",
            consoleTitle: "JDWP Console",
            prefersSourceFirst: true
        )
        return info
    }

    public func disconnect(killTarget: Bool) async throws {
        if isConnected && !hasExited {
            if killTarget {
                var w = JDWPWriter()
                w.writeInt32(0)
                _ = try? await transport.sendCommand(set: 1, command: 10, payload: w.data, timeoutSeconds: 1.5)
            } else {
                _ = try? await transport.sendCommand(set: 1, command: 6, timeoutSeconds: 1.5) // Dispose
            }
        }
        eventPumpTask?.cancel()
        eventPumpTask = nil
        logPumpTask?.cancel()
        logPumpTask = nil
        wirePumpTask?.cancel()
        wirePumpTask = nil
        await transport.stop()
        isConnected = false
        hasExited = false
        currentThreadID = 0
        selectedFrameIndex = 0
        activeStepRequestID = nil
        activeRunToRequestID = nil
        cachedFrames.removeAll()
        managedBreakpoints.removeAll()
        watches.removeAll()
        classSignatureCache.removeAll()
        classSourceFileCache.removeAll()
        methodInfoCache.removeAll()
        eventContinuation.yield(.disconnected(reason: "JDWP disconnected"))
    }

    public func loadSymbols(path: String, textOffset: Address?) async throws {}
    public func setArchitecture(_ arch: TargetArchitecture) async throws {}

    // MARK: - Execution Control

    public func continueExecution() async throws {
        await clearActiveStepIfNeeded()
        cachedFrames.removeAll()
        selectedFrameIndex = 0
        _ = try await sendChecked(set: 1, command: 9) // VirtualMachine.Resume
        if !hasExited {
            eventContinuation.yield(.running)
        }
    }

    public func interrupt() async throws {
        _ = try await sendChecked(set: 1, command: 8) // VirtualMachine.Suspend
        let frames = (try? await fetchStackFrames(threadID: currentThreadID > 0 ? String(currentThreadID) : nil, range: 0..<1)) ?? []
        let top = frames.first
        eventContinuation.yield(.stopped(StopInfo(
            reason: .paused,
            address: top?.address,
            codeLocation: top?.codeLocation,
            threadID: currentThreadID > 0 ? String(currentThreadID) : nil,
            location: top?.location,
            functionName: top?.functionName
        )))
    }

    public func stepOver(granularity: StepGranularity) async throws {
        try await performStep(depth: 1, granularity: granularity) // OVER = 1
    }

    public func stepInto(granularity: StepGranularity) async throws {
        try await performStep(depth: 0, granularity: granularity) // INTO = 0
    }

    public func stepOut() async throws {
        if cachedFrames.isEmpty {
            throw BackendError.commandFailed(
                command: "stepOut",
                message: "Cannot Step Out before execution enters a Java method (use Continue or Step Into)"
            )
        }
        try await performStep(depth: 2, granularity: .sourceLine) // OUT = 2
    }

    public func runToAddress(_ address: Address) async throws {
        let frameIdx = (selectedFrameIndex >= 0 && selectedFrameIndex < cachedFrames.count) ? selectedFrameIndex : 0
        guard frameIdx < cachedFrames.count else {
            throw BackendError.unsupportedCapability("Run to bytecode index (no active Java frame)")
        }
        let targetFrame = cachedFrames[frameIdx]
        await clearActiveStepIfNeeded()
        activeRunToRequestID = try await setLocationBreakpoint(
            typeTag: targetFrame.typeTag,
            classID: targetFrame.classID,
            methodID: targetFrame.methodID,
            codeIndex: address.rawValue,
            oneShot: true
        )
        cachedFrames.removeAll()
        selectedFrameIndex = 0
        _ = try await sendChecked(set: 1, command: 9) // VirtualMachine.Resume
        if !hasExited {
            eventContinuation.yield(.running)
        }
    }

    public func setProgramCounter(_ address: Address) async throws {
        throw BackendError.unsupportedCapability("Set Program Counter in JVM")
    }

    private static let excludedStepPackages = [
        "java.*",
        "javax.*",
        "sun.*",
        "com.sun.*",
        "jdk.*"
    ]

    private func performStep(depth: Int32, granularity: StepGranularity) async throws {
        guard currentThreadID != 0 else {
            throw BackendError.commandFailed(command: "step", message: "No active JVM thread selected")
        }
        await clearActiveStepIfNeeded()

        let exclusions = (granularity == .sourceLine) ? Self.excludedStepPackages : []
        let modCount = Int32(2 + exclusions.count)

        var w = JDWPWriter()
        w.writeByte(1) // EventKind: SINGLE_STEP
        w.writeByte(2) // SuspendPolicy: SUSPEND_ALL
        w.writeInt32(modCount)

        // Modifier 1: Step (modKind = 10)
        w.writeByte(10)
        w.writeID(currentThreadID, size: idSizes.objectIDSize)
        w.writeInt32(granularity == .instruction ? 0 : 1) // MIN = 0, LINE = 1
        w.writeInt32(depth) // INTO = 0, OVER = 1, OUT = 2

        // Modifiers 2..N: ClassExclude (modKind = 6) BEFORE Count so excluded JDK frames
        // do not consume the one-shot Count filter.
        for pattern in exclusions {
            w.writeByte(6) // ClassExclude
            w.writeString(pattern)
        }

        // Last Modifier: Count = 1 (one-shot)
        w.writeByte(1)
        w.writeInt32(1)

        let reply = try await sendChecked(set: 15, command: 1, payload: w.data)
        var reader = JDWPReader(reply.payload)
        activeStepRequestID = try reader.readInt32()

        cachedFrames.removeAll()
        selectedFrameIndex = 0
        _ = try await sendChecked(set: 1, command: 9) // VirtualMachine.Resume
        if !hasExited {
            eventContinuation.yield(.running)
        }
    }

    private func clearActiveStepIfNeeded() async {
        if let reqID = activeStepRequestID {
            activeStepRequestID = nil
            var w = JDWPWriter()
            w.writeByte(1) // SINGLE_STEP
            w.writeInt32(reqID)
            _ = try? await transport.sendCommand(set: 15, command: 2, payload: w.data)
        }
        if let runToID = activeRunToRequestID {
            activeRunToRequestID = nil
            var w = JDWPWriter()
            w.writeByte(2) // BREAKPOINT
            w.writeInt32(runToID)
            _ = try? await transport.sendCommand(set: 15, command: 2, payload: w.data)
        }
    }

    // MARK: - Breakpoints

    public func addBreakpoint(_ spec: BreakpointSpec) async throws -> Breakpoint {
        let loc = spec.location.trimmingCharacters(in: .whitespacesAndNewlines)

        // Support *0x<bci> bytecode-offset breakpoints from the Disassembly gutter
        let rawAddr = loc.hasPrefix("*") ? String(loc.dropFirst()) : loc
        if (loc.hasPrefix("*") || loc.hasPrefix("0x") || loc.hasPrefix("0X")),
           let addr = Address(hexString: rawAddr) {
            let frameIdx = (selectedFrameIndex >= 0 && selectedFrameIndex < cachedFrames.count) ? selectedFrameIndex : 0
            guard frameIdx < cachedFrames.count else {
                throw BackendError.commandFailed(
                    command: "addBreakpoint",
                    message: "Pause in a Java method before toggling a bytecode offset breakpoint"
                )
            }
            let frame = cachedFrames[frameIdx]
            let reqID = try await setLocationBreakpoint(
                typeTag: frame.typeTag,
                classID: frame.classID,
                methodID: frame.methodID,
                codeIndex: addr.rawValue,
                oneShot: false
            )
            let lineNum = await resolveLineNumber(classID: frame.classID, methodID: frame.methodID, codeIndex: addr.rawValue)
            let srcLoc = frame.sourceFile.map { SourceLocation(file: $0, fullPath: $0, line: lineNum ?? (frame.line ?? 1)) }
            let id = "\(nextBPID)"
            nextBPID += 1
            let bp = ManagedBP(
                id: id,
                kind: spec.kind == .hardware ? .software : spec.kind,
                originalLocation: loc,
                fileQuery: frame.sourceFile ?? frame.className,
                line: lineNum ?? (frame.line ?? 1),
                enabled: true,
                condition: spec.condition,
                logMessage: spec.logMessage,
                jdwpRequestID: reqID,
                resolvedLocation: srcLoc,
                resolvedAddress: addr
            )
            managedBreakpoints.append(bp)
            return toPublicBreakpoint(bp)
        }

        guard let colon = loc.lastIndex(of: ":"),
              let line = Int(loc[loc.index(after: colon)...])
        else {
            throw BackendError.commandFailed(command: "addBreakpoint", message: "Expected File.java:line or *0x<bci> format")
        }
        let filePart = String(loc[..<colon])
        let id = "\(nextBPID)"
        nextBPID += 1

        var bp = ManagedBP(
            id: id,
            kind: spec.kind == .hardware ? .software : spec.kind,
            originalLocation: loc,
            fileQuery: filePart,
            line: line,
            enabled: true,
            condition: spec.condition,
            logMessage: spec.logMessage
        )

        if let resolved = try? await resolveBreakpointInLoadedClasses(fileQuery: filePart, line: line) {
            let reqID = try await setLocationBreakpoint(
                typeTag: resolved.typeTag,
                classID: resolved.classID,
                methodID: resolved.methodID,
                codeIndex: resolved.codeIndex,
                oneShot: false
            )
            bp.jdwpRequestID = reqID
            bp.resolvedAddress = Address(resolved.codeIndex)
            bp.resolvedLocation = SourceLocation(file: filePart, fullPath: filePart, line: line)
        } else {
            // Class not loaded yet: install a deferred CLASS_PREPARE request.
            // Note: JDWP pattern matching only supports prefix (`foo*`), suffix (`*foo`), or exact matches — never `*foo*`.
            let targetBase = (filePart as NSString).lastPathComponent
            let stem = (targetBase as NSString).deletingPathExtension

            // Reuse existing pending CLASS_PREPARE request if another breakpoint already watches this class/file
            if let existingPrepID = managedBreakpoints.first(where: {
                $0.classPrepareRequestID != nil && (($0.fileQuery as NSString).lastPathComponent == targetBase)
            })?.classPrepareRequestID {
                bp.classPrepareRequestID = existingPrepID
            } else {
                // Prefer SourceNameMatch (modKind = 12) so inner/package/secondary classes in the file also match
                var snW = JDWPWriter()
                snW.writeByte(8) // CLASS_PREPARE
                snW.writeByte(2) // SUSPEND_ALL
                snW.writeInt32(1)
                snW.writeByte(12) // SourceNameMatch
                snW.writeString("*\(targetBase)")
                let snReply = try? await transport.sendCommand(set: 15, command: 1, payload: snW.data)
                if let snReply, snReply.errorCode == 0 {
                    var r = JDWPReader(snReply.payload)
                    bp.classPrepareRequestID = try? r.readInt32()
                } else {
                    // Fallback to ClassMatch (modKind = 5) with suffix wildcard (`*ClassName`)
                    var cmW = JDWPWriter()
                    cmW.writeByte(8) // CLASS_PREPARE
                    cmW.writeByte(2) // SUSPEND_ALL
                    cmW.writeInt32(1)
                    cmW.writeByte(5) // ClassMatch
                    cmW.writeString("*\(stem)")
                    if let rep = try? await sendChecked(set: 15, command: 1, payload: cmW.data) {
                        var r = JDWPReader(rep.payload)
                        bp.classPrepareRequestID = try? r.readInt32()
                    }
                }
            }
            bp.resolvedLocation = SourceLocation(file: filePart, fullPath: filePart, line: line)
        }

        managedBreakpoints.append(bp)
        return toPublicBreakpoint(bp)
    }

    public func removeBreakpoint(id: String) async throws {
        guard let idx = managedBreakpoints.firstIndex(where: { $0.id == id }) else { return }
        let bp = managedBreakpoints.remove(at: idx)
        if let reqID = bp.jdwpRequestID {
            var w = JDWPWriter()
            w.writeByte(2) // BREAKPOINT
            w.writeInt32(reqID)
            _ = try? await transport.sendCommand(set: 15, command: 2, payload: w.data)
        }
        if let prepID = bp.classPrepareRequestID {
            var w = JDWPWriter()
            w.writeByte(8) // CLASS_PREPARE
            w.writeInt32(prepID)
            _ = try? await transport.sendCommand(set: 15, command: 2, payload: w.data)
        }
    }

    public func setBreakpointEnabled(id: String, enabled: Bool) async throws {
        guard let idx = managedBreakpoints.firstIndex(where: { $0.id == id }) else { return }
        managedBreakpoints[idx].enabled = enabled
        if !enabled, let reqID = managedBreakpoints[idx].jdwpRequestID {
            var w = JDWPWriter()
            w.writeByte(2)
            w.writeInt32(reqID)
            _ = try? await transport.sendCommand(set: 15, command: 2, payload: w.data)
            managedBreakpoints[idx].jdwpRequestID = nil
        } else if enabled && managedBreakpoints[idx].jdwpRequestID == nil {
            let bp = managedBreakpoints[idx]
            if let resolved = try? await resolveBreakpointInLoadedClasses(fileQuery: bp.fileQuery, line: bp.line) {
                managedBreakpoints[idx].jdwpRequestID = try? await setLocationBreakpoint(
                    typeTag: resolved.typeTag,
                    classID: resolved.classID,
                    methodID: resolved.methodID,
                    codeIndex: resolved.codeIndex,
                    oneShot: false
                )
            }
        }
    }

    public func setBreakpointCondition(id: String, condition: String?) async throws {
        guard let idx = managedBreakpoints.firstIndex(where: { $0.id == id }) else { return }
        managedBreakpoints[idx].condition = condition
    }

    public func listBreakpoints() async throws -> [Breakpoint] {
        managedBreakpoints.map(toPublicBreakpoint)
    }

    private func setLocationBreakpoint(
        typeTag: UInt8,
        classID: UInt64,
        methodID: UInt64,
        codeIndex: UInt64,
        oneShot: Bool
    ) async throws -> Int32 {
        var w = JDWPWriter()
        w.writeByte(2) // EventKind: BREAKPOINT
        w.writeByte(2) // SuspendPolicy: SUSPEND_ALL
        w.writeInt32(oneShot ? 2 : 1)
        if oneShot {
            w.writeByte(1) // Count
            w.writeInt32(1)
        }
        w.writeByte(7) // LocationOnly
        w.writeByte(typeTag)
        w.writeID(classID, size: idSizes.referenceTypeIDSize)
        w.writeID(methodID, size: idSizes.methodIDSize)
        w.writeUInt64(codeIndex)
        let reply = try await sendChecked(set: 15, command: 1, payload: w.data)
        var r = JDWPReader(reply.payload)
        return try r.readInt32()
    }

    private func resolveBreakpointInLoadedClasses(
        fileQuery: String,
        line: Int
    ) async throws -> (typeTag: UInt8, classID: UInt64, methodID: UInt64, codeIndex: UInt64)? {
        let targetBase = (fileQuery as NSString).lastPathComponent
        let targetStem = (targetBase as NSString).deletingPathExtension

        let reply = try await sendChecked(set: 1, command: 3) // VirtualMachine.AllClasses
        var reader = JDWPReader(reply.payload)
        let count = Int(try reader.readInt32())

        var candidates: [(typeTag: UInt8, classID: UInt64, sig: String)] = []
        for _ in 0..<count {
            let typeTag = try reader.readByte()
            let classID = try reader.readID(size: idSizes.referenceTypeIDSize)
            let sig = try reader.readString()
            _ = try reader.readInt32() // status
            classSignatureCache[classID] = sig
            if sig.contains("/\(targetStem);") || sig.contains("/\(targetStem)$") || sig == "L\(targetStem);" || sig.hasPrefix("L\(targetStem)$") {
                candidates.append((typeTag, classID, sig))
            }
        }

        for cand in candidates {
            if let srcFile = await fetchSourceFileName(classID: cand.classID), srcFile != targetBase {
                continue
            }
            let methods = await fetchMethods(classID: cand.classID)
            var nearestFallback: (typeTag: UInt8, classID: UInt64, methodID: UInt64, codeIndex: UInt64, line: Int)?
            for m in methods {
                if let table = await fetchLineTable(classID: cand.classID, methodID: m.id) {
                    if let hit = table.first(where: { $0.line == line }) {
                        return (cand.typeTag, cand.classID, m.id, hit.codeIndex)
                    }
                    if let next = table.first(where: { $0.line > line && $0.line <= line + 3 }) {
                        if nearestFallback == nil || next.line < nearestFallback!.line {
                            nearestFallback = (cand.typeTag, cand.classID, m.id, next.codeIndex, next.line)
                        }
                    }
                }
            }
            if let fb = nearestFallback {
                return (fb.typeTag, fb.classID, fb.methodID, fb.codeIndex)
            }
        }
        return nil
    }

    private func toPublicBreakpoint(_ bp: ManagedBP) -> Breakpoint {
        Breakpoint(
            id: bp.id,
            kind: bp.kind,
            address: bp.resolvedAddress,
            location: bp.resolvedLocation,
            symbol: nil,
            originalLocation: bp.originalLocation,
            enabled: bp.enabled,
            condition: bp.condition,
            hitCount: bp.hitCount,
            logMessage: bp.logMessage
        )
    }

    // MARK: - Threads & Stack Frames

    public func fetchThreads() async throws -> [ThreadInfo] {
        let reply = try await sendChecked(set: 1, command: 4) // VirtualMachine.AllThreads
        var reader = JDWPReader(reply.payload)
        let count = Int(try reader.readInt32())
        var tids: [UInt64] = []
        tids.reserveCapacity(count)
        for _ in 0..<count {
            tids.append(try reader.readID(size: idSizes.objectIDSize))
        }

        var result: [ThreadInfo] = []
        for tid in tids {
            let name = await fetchThreadName(threadID: tid)
            let statusStr = await fetchThreadStatus(threadID: tid)
            result.append(ThreadInfo(
                id: String(tid),
                name: name.isEmpty ? "Thread-\(tid)" : name,
                targetID: "jvm-thread-\(tid)",
                state: statusStr,
                isCurrent: tid == currentThreadID
            ))
        }
        return result
    }

    public func selectThread(id: String) async throws {
        if let tid = UInt64(id) {
            if tid != currentThreadID {
                cachedFrames.removeAll()
            }
            currentThreadID = tid
            selectedFrameIndex = 0
        }
    }

    public func selectFrame(threadID: String?, frameIndex: Int) async throws {
        if let tid = threadID.flatMap(UInt64.init), tid > 0 {
            currentThreadID = tid
        }
        selectedFrameIndex = max(0, frameIndex)
    }

    public func fetchStackFrames(threadID: String?, range: Range<Int>) async throws -> [StackFrame] {
        let tid = threadID.flatMap(UInt64.init) ?? currentThreadID
        guard tid != 0 else { return [] }

        // 1. Query ThreadReference.FrameCount (CmdSet 11, Cmd 7) first.
        // Calling Frames when frameCount == 0 (e.g. VM suspended before main() or native system thread)
        // returns JDWP 503 (INVALID_INDEX), and passing length > remaining frames returns 504 (INVALID_LENGTH).
        var fcW = JDWPWriter()
        fcW.writeID(tid, size: idSizes.objectIDSize)
        let fcReply = try await transport.sendCommand(set: 11, command: 7, payload: fcW.data)
        if fcReply.errorCode == 13 || fcReply.errorCode == 15 || fcReply.errorCode == 10 {
            // THREAD_NOT_SUSPENDED (13), THREAD_NOT_ALIVE (15), INVALID_THREAD (10)
            return []
        }
        guard fcReply.errorCode == 0 else {
            throw BackendError.commandFailed(command: "JDWP(11,7)", message: "JDWP error \(fcReply.errorCode)")
        }
        var fcReader = JDWPReader(fcReply.payload)
        let totalFrames = Int(try fcReader.readInt32())
        guard totalFrames > 0, range.lowerBound < totalFrames, range.count > 0 else {
            if range.lowerBound == 0 {
                cachedFrames = []
                selectedFrameIndex = 0
            }
            return []
        }

        let clampedLength = min(range.count, totalFrames - range.lowerBound)

        var w = JDWPWriter()
        w.writeID(tid, size: idSizes.objectIDSize)
        w.writeInt32(Int32(range.lowerBound))
        w.writeInt32(Int32(clampedLength))

        let reply = try await sendChecked(set: 11, command: 6, payload: w.data) // ThreadReference.Frames
        var reader = JDWPReader(reply.payload)
        let count = Int(try reader.readInt32())

        var frames: [StackFrame] = []
        var newCached: [CachedFrame] = []

        for idx in 0..<count {
            let frameID = try reader.readID(size: idSizes.frameIDSize)
            let typeTag = try reader.readByte()
            let classID = try reader.readID(size: idSizes.referenceTypeIDSize)
            let methodID = try reader.readID(size: idSizes.methodIDSize)
            let codeIndex = try reader.readUInt64()

            let sig = await fetchClassSignature(classID: classID) ?? "Unknown"
            let className = Self.formatJavaClassName(fromSignature: sig)
            let methods = await fetchMethods(classID: classID)
            let methodName = methods.first(where: { $0.id == methodID })?.name ?? "method#\(methodID)"
            let srcName = await fetchSourceFileName(classID: classID)
            let lineNum = await resolveLineNumber(classID: classID, methodID: methodID, codeIndex: codeIndex)

            let relativePath: String? = {
                guard let srcName else { return nil }
                let pkgPath = Self.packagePath(fromSignature: sig)
                return pkgPath.isEmpty ? srcName : "\(pkgPath)/\(srcName)"
            }()
            let sourceLoc = (relativePath != nil && lineNum != nil)
                ? SourceLocation(file: relativePath!, fullPath: relativePath!, line: lineNum!)
                : nil

            newCached.append(CachedFrame(
                frameID: frameID,
                threadID: tid,
                typeTag: typeTag,
                classID: classID,
                methodID: methodID,
                codeIndex: codeIndex,
                methodName: methodName,
                className: className,
                sourceFile: relativePath,
                line: lineNum
            ))

            frames.append(StackFrame(
                level: range.lowerBound + idx,
                address: Address(codeIndex),
                codeLocation: .bytecodeOffset(scopeID: methodID, bci: UInt32(clamping: codeIndex), methodName: "\(className).\(methodName)"),
                functionName: "\(className).\(methodName)",
                location: sourceLoc,
                architecture: .jvm
            ))
        }

        if range.lowerBound == 0 {
            cachedFrames = newCached
            if selectedFrameIndex >= newCached.count {
                selectedFrameIndex = 0
            }
        }
        return frames
    }

    // MARK: - Registers & Memory (Not applicable to JVM)

    public func fetchRegisters(threadID: String?, frameIndex: Int) async throws -> [RegisterValue] { [] }
    public func writeRegister(name: String, hexValue: String) async throws {
        throw BackendError.unsupportedCapability("CPU registers in JVM")
    }
    public func readMemory(address: Address, count: Int, space: MemorySpace) async throws -> MemoryChunk {
        MemoryChunk(address: address, space: space, bytes: Data())
    }
    public func writeMemory(address: Address, bytes: Data) async throws {
        throw BackendError.unsupportedCapability("Raw memory write in JVM")
    }
    public func fetchMemoryRegions() async throws -> [MemoryRegion] { [] }

    // MARK: - Disassembly (JVM Bytecode via Method.Bytecodes)

    public func disassembleRaw(
        range: DisassemblyRange,
        mode: DisassemblyMode,
        syntax: DisassemblySyntax
    ) async throws -> DriverDisassemblyPayload {
        switch range {
        case .sourceFile(let path, let line, _):
            let orderedFrames: [CachedFrame] = {
                if selectedFrameIndex >= 0 && selectedFrameIndex < cachedFrames.count {
                    return [cachedFrames[selectedFrameIndex]] + cachedFrames.enumerated().compactMap { $0.offset == selectedFrameIndex ? nil : $0.element }
                }
                return cachedFrames
            }()
            for frame in orderedFrames {
                if let sf = frame.sourceFile, SourceLocation(file: sf, fullPath: sf, line: frame.line ?? 1).matches(filePath: path) {
                    if let payload = try await fetchRawBytecodePayload(
                        classID: frame.classID,
                        methodID: frame.methodID,
                        functionName: "\(frame.className).\(frame.methodName)",
                        sourceFile: frame.sourceFile
                    ) {
                        return payload
                    }
                }
            }
            if let resolved = try? await resolveClassAndMethod(forSourcePath: path, line: line),
               let payload = try await fetchRawBytecodePayload(
                   classID: resolved.classID,
                   methodID: resolved.methodID,
                   functionName: resolved.functionName,
                   sourceFile: resolved.sourceFile
               ) {
                return payload
            }
            return .native([])

        case .aroundAddress(let addr, _, _), .addressRange(let addr, _):
            guard !cachedFrames.isEmpty else { return .native([]) }
            let primaryIdx = (selectedFrameIndex >= 0 && selectedFrameIndex < cachedFrames.count) ? selectedFrameIndex : 0
            let primary = cachedFrames[primaryIdx]
            if let payload = try await fetchRawBytecodePayload(
                classID: primary.classID,
                methodID: primary.methodID,
                functionName: "\(primary.className).\(primary.methodName)",
                sourceFile: primary.sourceFile
            ) {
                return payload
            }

            for candidate in cachedFrames where candidate.methodID != primary.methodID || candidate.classID != primary.classID {
                if candidate.codeIndex == addr.rawValue || primaryIdx == 0 {
                    if let fallback = try await fetchRawBytecodePayload(
                        classID: candidate.classID,
                        methodID: candidate.methodID,
                        functionName: "\(candidate.className).\(candidate.methodName)",
                        sourceFile: candidate.sourceFile
                    ) {
                        return fallback
                    }
                }
            }
            return .native([])
        }
    }

    private func fetchRawBytecodePayload(
        classID: UInt64,
        methodID: UInt64,
        functionName: String,
        sourceFile: String?
    ) async throws -> DriverDisassemblyPayload? {
        var w = JDWPWriter()
        w.writeID(classID, size: idSizes.referenceTypeIDSize)
        w.writeID(methodID, size: idSizes.methodIDSize)

        let reply = try await transport.sendCommand(set: 6, command: 3, payload: w.data) // Method.Bytecodes
        if reply.errorCode == 511 || reply.errorCode == 101 || reply.errorCode == 99 {
            // NATIVE_METHOD (511), ABSENT_INFORMATION (101), NOT_IMPLEMENTED (99)
            return nil
        }
        guard reply.errorCode == 0 else {
            throw BackendError.commandFailed(
                command: "Method.Bytecodes (6,3)",
                message: "JDWP error \(reply.errorCode) (\(JDWPProtocolDescriber.errorName(reply.errorCode)))"
            )
        }
        var reader = JDWPReader(reply.payload)
        let len = Int(try reader.readInt32())
        let bytes = try reader.readBytes(len)
        guard !bytes.isEmpty else { return nil }

        let lineTable = await fetchLineTable(classID: classID, methodID: methodID) ?? []
        var lineByBCI: [Int: Int] = [:]
        for entry in lineTable {
            lineByBCI[Int(entry.codeIndex)] = entry.line
        }

        return .bytecode(
            scopeID: methodID,
            methodName: functionName,
            sourceFile: sourceFile,
            rawBytes: [UInt8](bytes),
            lineByBCI: lineByBCI
        )
    }

    private func resolveClassAndMethod(
        forSourcePath path: String,
        line: Int
    ) async throws -> (classID: UInt64, methodID: UInt64, functionName: String, sourceFile: String)? {
        let baseName = (path as NSString).lastPathComponent
        let stem = (baseName as NSString).deletingPathExtension

        let reply = try await sendChecked(set: 1, command: 3) // VirtualMachine.AllClasses
        var reader = JDWPReader(reply.payload)
        let count = Int(try reader.readInt32())

        var candidates: [(classID: UInt64, sig: String)] = []
        for _ in 0..<count {
            _ = try reader.readByte()
            let cid = try reader.readID(size: idSizes.referenceTypeIDSize)
            let sig = try reader.readString()
            _ = try reader.readInt32()
            classSignatureCache[cid] = sig
            if Self.isSystemClassSignature(sig) { continue }
            if sig.contains("/\(stem);") || sig == "L\(stem);" || sig.contains("/\(stem)$") {
                candidates.append((cid, sig))
            }
        }

        for cand in candidates {
            if let src = await fetchSourceFileName(classID: cand.classID), src != baseName {
                continue
            }
            let pkg = Self.packagePath(fromSignature: cand.sig)
            let relPath = pkg.isEmpty ? baseName : "\(pkg)/\(baseName)"
            let className = Self.formatJavaClassName(fromSignature: cand.sig)
            let methods = await fetchMethods(classID: cand.classID)

            // Prefer the method whose LineTable spans `line`
            for m in methods {
                if let table = await fetchLineTable(classID: cand.classID, methodID: m.id), !table.isEmpty {
                    let minLine = table.map(\.line).min() ?? Int.max
                    let maxLine = table.map(\.line).max() ?? Int.min
                    if line >= minLine && line <= maxLine {
                        return (cand.classID, m.id, "\(className).\(m.name)", relPath)
                    }
                }
            }
            // Fallback to `main` or first non-init method with line info
            if let m = methods.first(where: { $0.name == "main" }) ?? methods.first(where: { $0.name != "<init>" }) ?? methods.first {
                return (cand.classID, m.id, "\(className).\(m.name)", relPath)
            }
        }
        return nil
    }

    public struct LoadedClassEntry: Sendable, Equatable {
        public let refTypeTag: UInt8
        public let classID: UInt64
        public let signature: String
        public let status: Int32

        public init(refTypeTag: UInt8, classID: UInt64, signature: String, status: Int32) {
            self.refTypeTag = refTypeTag
            self.classID = classID
            self.signature = signature
            self.status = status
        }
    }

    public static func parseAllClassesPayload(
        _ data: Data,
        referenceTypeIDSize: Int = 8
    ) throws -> [LoadedClassEntry] {
        var reader = JDWPReader(data)
        let count = Int(try reader.readInt32())
        guard count >= 0 else { return [] }
        var entries: [LoadedClassEntry] = []
        entries.reserveCapacity(min(count, 4096))
        for _ in 0..<count {
            let tag = try reader.readByte()
            let classID = try reader.readID(size: referenceTypeIDSize)
            let sig = try reader.readString()
            let status = try reader.readInt32()
            entries.append(LoadedClassEntry(refTypeTag: tag, classID: classID, signature: sig, status: status))
        }
        return entries
    }

    public static func inferredSourcePath(fromSignature sig: String) -> String? {
        guard !isSystemClassSignature(sig), !sig.contains("$") else { return nil }
        guard sig.hasPrefix("L"), sig.hasSuffix(";") else { return nil }
        let inner = String(sig.dropFirst().dropLast())
        guard !inner.isEmpty else { return nil }
        if let lastSlash = inner.lastIndex(of: "/") {
            let pkg = String(inner[..<lastSlash])
            let simple = String(inner[inner.index(after: lastSlash)...])
            guard !simple.isEmpty else { return nil }
            return "\(pkg)/\(simple).java"
        }
        return "\(inner).java"
    }

    private static func isLikelyThirdPartySignature(_ sig: String) -> Bool {
        sig.hasPrefix("Lorg/apache/")
            || sig.hasPrefix("Lorg/springframework/")
            || sig.hasPrefix("Lcom/fasterxml/")
            || sig.hasPrefix("Lcom/google/")
            || sig.hasPrefix("Lio/netty/")
            || sig.hasPrefix("Lorg/slf4j/")
            || sig.hasPrefix("Lch/qos/")
            || sig.hasPrefix("Lorg/junit/")
            || sig.hasPrefix("Lkotlin/")
            || sig.hasPrefix("Lscala/")
            || sig.hasPrefix("Lgroovy/")
            || sig.hasPrefix("Lreactor/")
            || sig.hasPrefix("Lorg/eclipse/")
            || sig.hasPrefix("Ljakarta/")
    }

    public func listSourceEntries() async throws -> [SourceFileEntry] {
        let reply = try await transport.sendCommand(set: 1, command: 3, timeoutSeconds: 20.0) // VirtualMachine.AllClasses
        guard reply.errorCode == 0 else {
            throw BackendError.commandFailed(
                command: "VirtualMachine.AllClasses (1,3)",
                message: "JDWP error \(reply.errorCode) (\(JDWPProtocolDescriber.errorName(reply.errorCode)))"
            )
        }
        let entries = try Self.parseAllClassesPayload(reply.payload, referenceTypeIDSize: idSizes.referenceTypeIDSize)

        var seen = Set<String>()
        var result: [SourceFileEntry] = []
        var appLookupCandidates: [LoadedClassEntry] = []
        var deferredCandidates: [LoadedClassEntry] = []

        func makeEntry(displayPath: String, packagePath: String, origin: SourceOrigin) -> SourceFileEntry {
            SourceFileEntry(
                id: displayPath,
                fileName: URL(fileURLWithPath: displayPath).lastPathComponent,
                displayPath: displayPath,
                fullPath: nil,
                packageName: packagePath.isEmpty ? nil : packagePath.replacingOccurrences(of: "/", with: "."),
                origin: origin,
                isResolvedOnDisk: false
            )
        }

        for entry in entries {
            classSignatureCache[entry.classID] = entry.signature
            if Self.isSystemClassSignature(entry.signature) || entry.signature.contains("$") {
                continue
            }
            if let cachedName = classSourceFileCache[entry.classID] {
                let pkg = Self.packagePath(fromSignature: entry.signature)
                let rel = pkg.isEmpty ? cachedName : "\(pkg)/\(cachedName)"
                if seen.insert(rel).inserted {
                    result.append(makeEntry(displayPath: rel, packagePath: pkg, origin: .driverCache))
                }
                continue
            }
            if Self.isLikelyThirdPartySignature(entry.signature) {
                deferredCandidates.append(entry)
            } else {
                appLookupCandidates.append(entry)
            }
        }

        let maxSourceFileRPCs = 30
        let rpcDeadline = Date().addingTimeInterval(1.5)
        var rpcCount = 0
        var rpcTransportFailed = false
        for entry in appLookupCandidates.reversed() {
            let pkg = Self.packagePath(fromSignature: entry.signature)
            if !rpcTransportFailed && rpcCount < maxSourceFileRPCs && Date() < rpcDeadline && isConnected {
                rpcCount += 1
                let lookup = await fetchSourceFileNameChecked(classID: entry.classID, timeoutSeconds: 2.0)
                if let srcName = lookup.name {
                    let rel = pkg.isEmpty ? srcName : "\(pkg)/\(srcName)"
                    if seen.insert(rel).inserted {
                        result.append(makeEntry(displayPath: rel, packagePath: pkg, origin: .driverCache))
                    }
                    continue
                }
                if lookup.transportFailed {
                    rpcTransportFailed = true
                }
            }
            if let inferred = Self.inferredSourcePath(fromSignature: entry.signature),
               seen.insert(inferred).inserted {
                result.append(makeEntry(displayPath: inferred, packagePath: pkg, origin: .symbolDebugInfo))
            }
        }

        for entry in deferredCandidates {
            let pkg = Self.packagePath(fromSignature: entry.signature)
            if let inferred = Self.inferredSourcePath(fromSignature: entry.signature),
               seen.insert(inferred).inserted {
                result.append(makeEntry(displayPath: inferred, packagePath: pkg, origin: .symbolDebugInfo))
            }
        }

        return result.sorted { $0.displayPath.localizedCaseInsensitiveCompare($1.displayPath) == .orderedAscending }
    }

    private static func isSystemClassSignature(_ sig: String) -> Bool {
        sig.hasPrefix("[")
            || sig.hasPrefix("Ljava/")
            || sig.hasPrefix("Ljavax/")
            || sig.hasPrefix("Lsun/")
            || sig.hasPrefix("Ljdk/")
            || sig.hasPrefix("Lcom/sun/")
            || sig.hasPrefix("Lorg/omg/")
            || sig.hasPrefix("Lorg/w3c/")
            || sig.hasPrefix("Lorg/xml/")
            || sig.hasPrefix("Lorg/ietf/")
            || sig.hasPrefix("Lapple/")
            || sig.hasPrefix("Lcom/apple/")
    }

    // MARK: - Variables, Lazy Expansion & Expressions

    public func fetchLocals(threadID: String?, frameIndex: Int) async throws -> [VariableNode] {
        let requestedTID = threadID.flatMap(UInt64.init) ?? currentThreadID
        if requestedTID != 0 && (cachedFrames.isEmpty || cachedFrames.first?.threadID != requestedTID) {
            _ = try? await fetchStackFrames(threadID: String(requestedTID), range: 0..<32)
        }
        guard frameIndex >= 0, frameIndex < cachedFrames.count else { return [] }
        let frame = cachedFrames[frameIndex]
        var nodes: [VariableNode] = []

        // 1. `this` object (if instance method)
        var thisW = JDWPWriter()
        thisW.writeID(frame.threadID, size: idSizes.objectIDSize)
        thisW.writeID(frame.frameID, size: idSizes.frameIDSize)
        if let thisReply = try? await sendChecked(set: 16, command: 3, payload: thisW.data) {
            var r = JDWPReader(thisReply.payload)
            if let tag = try? r.readByte(), let objID = try? r.readID(size: idSizes.objectIDSize), objID != 0 {
                let formatted = await formatTaggedObject(tag: tag, objectID: objID, name: "this")
                nodes.append(formatted)
            }
        }

        // 2. Method.VariableTable (CmdSet 6, Cmd 2)
        var vtW = JDWPWriter()
        vtW.writeID(frame.classID, size: idSizes.referenceTypeIDSize)
        vtW.writeID(frame.methodID, size: idSizes.methodIDSize)
        guard let vtReply = try? await sendChecked(set: 6, command: 2, payload: vtW.data) else {
            return nodes
        }

        var vtReader = JDWPReader(vtReply.payload)
        _ = try vtReader.readInt32() // argCnt
        let slotCount = Int(try vtReader.readInt32())

        struct SlotInfo {
            let name: String
            let signature: String
            let slot: Int32
            let tag: UInt8
        }

        var activeSlots: [SlotInfo] = []
        var seenSlots = Set<Int32>()
        for _ in 0..<slotCount {
            let codeIndex = try vtReader.readUInt64()
            let name = try vtReader.readString()
            let sig = try vtReader.readString()
            let length = try vtReader.readUInt32()
            let slot = try vtReader.readInt32()
            if name == "this" { continue }
            let inRange = length > 0
                ? (frame.codeIndex >= codeIndex && frame.codeIndex < codeIndex &+ UInt64(length))
                : (frame.codeIndex == codeIndex)
            if inRange && seenSlots.insert(slot).inserted {
                let tag = sig.utf8.first ?? UInt8(ascii: "L")
                activeSlots.append(SlotInfo(name: name, signature: sig, slot: slot, tag: tag))
            }
        }

        guard !activeSlots.isEmpty else { return nodes }

        // 3. StackFrame.GetValues (CmdSet 16, Cmd 1)
        var gvW = JDWPWriter()
        gvW.writeID(frame.threadID, size: idSizes.objectIDSize)
        gvW.writeID(frame.frameID, size: idSizes.frameIDSize)
        gvW.writeInt32(Int32(activeSlots.count))
        for s in activeSlots {
            gvW.writeInt32(s.slot)
            gvW.writeByte(s.tag)
        }

        let gvReply = try await transport.sendCommand(set: 16, command: 1, payload: gvW.data)
        if gvReply.errorCode == 35 || gvReply.errorCode == 34 || gvReply.errorCode == 30 {
            // Fallback per-slot if any single slot was invalid (INVALID_SLOT 35 / OPAQUE_FRAME 32 / etc.)
            for s in activeSlots {
                var oneW = JDWPWriter()
                oneW.writeID(frame.threadID, size: idSizes.objectIDSize)
                oneW.writeID(frame.frameID, size: idSizes.frameIDSize)
                oneW.writeInt32(1)
                oneW.writeInt32(s.slot)
                oneW.writeByte(s.tag)
                if let oneRep = try? await sendChecked(set: 16, command: 1, payload: oneW.data) {
                    var r = JDWPReader(oneRep.payload)
                    let cnt = (try? r.readInt32()) ?? 0
                    if cnt >= 1, let node = try? await readTaggedValue(from: &r, name: s.name, fallbackType: Self.formatJavaType(s.signature)) {
                        nodes.append(node)
                    }
                }
            }
            return nodes
        }
        guard gvReply.errorCode == 0 else {
            throw BackendError.commandFailed(command: "JDWP(16,1)", message: "JDWP error \(gvReply.errorCode)")
        }
        var gvReader = JDWPReader(gvReply.payload)
        let valCount = Int(try gvReader.readInt32())
        for idx in 0..<min(valCount, activeSlots.count) {
            let s = activeSlots[idx]
            let node = try await readTaggedValue(from: &gvReader, name: s.name, fallbackType: Self.formatJavaType(s.signature))
            nodes.append(node)
        }

        return nodes
    }

    public func createWatch(expression: String, threadID: String?, frameIndex: Int) async throws -> VariableNode? {
        let eval = try await evaluateExpression(expression, threadID: threadID, frameIndex: frameIndex)
        let node = VariableNode(
            id: "watch_\(watches.count + 1)_\(expression)",
            name: expression,
            expression: expression,
            typeName: eval.typeName ?? "Object",
            value: eval.value
        )
        watches.append(node)
        return node
    }

    public func expandVariable(id: String) async throws -> [VariableNode] {
        if id.hasPrefix("arr:"), let arrID = UInt64(id.dropFirst(4)) {
            return try await expandArray(objectID: arrID)
        }
        if id.hasPrefix("obj:"), let objID = UInt64(id.dropFirst(4)) {
            return try await expandObject(objectID: objID)
        }
        return []
    }

    public func releaseVariableHandles(_ ids: [String]) async {
        let idSet = Set(ids)
        watches.removeAll { idSet.contains($0.id) }
    }

    public func evaluateExpression(_ expr: String, threadID: String?, frameIndex: Int) async throws -> EvalResult {
        let trimmed = expr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BackendError.commandFailed(command: "evaluate", message: "Empty expression")
        }

        let segments = Self.splitExpressionPath(trimmed)
        guard let rootName = segments.first else {
            throw BackendError.commandFailed(command: "evaluate", message: "Invalid expression")
        }

        let locals = try await fetchLocals(threadID: threadID, frameIndex: frameIndex)
        guard var current = locals.first(where: { $0.name == rootName }) else {
            throw BackendError.commandFailed(command: "evaluate", message: "No local variable '\(rootName)' in current frame")
        }

        for seg in segments.dropFirst() {
            let children = try await expandVariable(id: current.id)
            guard let next = children.first(where: { $0.name == seg }) else {
                throw BackendError.commandFailed(command: "evaluate", message: "Member '\(seg)' not found on '\(current.name)'")
            }
            current = next
        }

        return EvalResult(expression: trimmed, value: current.value, typeName: current.typeName)
    }

    // MARK: - Console

    public func executeConsoleCommand(_ command: String) async throws -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).map(String.init)
        let cmd = parts.first?.lowercased() ?? ""
        let arg = parts.count > 1 ? parts[1] : ""

        switch cmd {
        case "help", "?":
            return "JDWP console commands: c/continue, n/next, s/step, fin/out, ni, si, pause, version, threads, bt, locals, eval <expr>, classes [filter]\n"
        case "c", "cont", "continue":
            try await continueExecution()
            return "Resumed JVM execution.\n"
        case "n", "next":
            try await stepOver(granularity: .sourceLine)
            return ""
        case "s", "step":
            try await stepInto(granularity: .sourceLine)
            return ""
        case "fin", "finish", "out", "stepout":
            try await stepOut()
            return ""
        case "ni", "nexti":
            try await stepOver(granularity: .instruction)
            return ""
        case "si", "stepi":
            try await stepInto(granularity: .instruction)
            return ""
        case "pause", "interrupt":
            try await interrupt()
            return ""
        case "version":
            let rep = try await sendChecked(set: 1, command: 1)
            var r = JDWPReader(rep.payload)
            return ((try? r.readString()) ?? "JVM") + "\n"
        case "threads":
            let list = try await fetchThreads()
            return list.map { "\($0.isCurrent ? "*" : " ") [\($0.id)] \($0.name) (\($0.state))" }.joined(separator: "\n") + "\n"
        case "bt", "where":
            let frames = try await fetchStackFrames(threadID: nil, range: 0..<32)
            return frames.map { "#\($0.level) \($0.functionName) (\($0.location?.displayName ?? "bci:\($0.address.rawValue)"))" }.joined(separator: "\n") + "\n"
        case "locals":
            let locs = try await fetchLocals(threadID: nil, frameIndex: selectedFrameIndex)
            return locs.map { "\($0.name): \($0.typeName) = \($0.value)" }.joined(separator: "\n") + "\n"
        case "eval", "p", "print":
            let res = try await evaluateExpression(arg, threadID: nil, frameIndex: selectedFrameIndex)
            return "\(res.expression) = \(res.value) (\(res.typeName ?? ""))\n"
        case "classes":
            let files = try await fetchSourceFiles()
            let filtered = arg.isEmpty ? files : files.filter { $0.localizedCaseInsensitiveContains(arg) }
            return filtered.prefix(50).joined(separator: "\n") + "\n"
        default:
            if !trimmed.isEmpty, let res = try? await evaluateExpression(trimmed, threadID: nil, frameIndex: selectedFrameIndex) {
                return "\(res.expression) = \(res.value)\n"
            }
            return "Unknown JDWP command '\(trimmed)'. Type 'help' for available commands.\n"
        }
    }

    // MARK: - Event Pump

    private func startLogPump() {
        if logPumpTask == nil {
            logPumpTask = Task { [weak self] in
                guard let self else { return }
                for await line in self.transport.logs {
                    self.eventContinuation.yield(.consoleOutput(.log, line))
                }
            }
        }
        if wirePumpTask == nil {
            wirePumpTask = Task { [weak self] in
                guard let self else { return }
                for await trace in self.transport.wireTraces {
                    self.eventContinuation.yield(.wireTrace(trace))
                }
            }
        }
    }

    private func startEventPump() {
        eventPumpTask?.cancel()
        eventPumpTask = Task { [weak self] in
            guard let self else { return }
            for await packet in self.transport.events {
                await self.handleEventPacket(packet)
            }
        }
    }

    private func handleEventPacket(_ packet: JDWPPacket) async {
        // Synthetic disconnect notification from transport readLoop
        if packet.commandSet == 64 && packet.command == 255 {
            isConnected = false
            if !hasExited {
                hasExited = true
                eventContinuation.yield(.stopped(StopInfo(reason: .exited)))
            }
            return
        }

        // Event.Composite (CmdSet 64, Cmd 100)
        guard packet.commandSet == 64, packet.command == 100 else { return }
        var reader = JDWPReader(packet.payload)
        guard let suspendPolicy = try? reader.readByte(),
              let eventCount = try? reader.readInt32()
        else { return }

        var didStopForUser = false
        var shouldResumeAfterComposite = false

        for _ in 0..<Int(eventCount) {
            guard let kind = try? reader.readByte() else { break }
            switch kind {
            case 1, 2: // SINGLE_STEP or BREAKPOINT
                guard let reqID = try? reader.readInt32(),
                      let tid = try? reader.readID(size: idSizes.objectIDSize),
                      let _ = try? reader.readByte(), // typeTag
                      let classID = try? reader.readID(size: idSizes.referenceTypeIDSize),
                      let methodID = try? reader.readID(size: idSizes.methodIDSize),
                      let codeIndex = try? reader.readUInt64()
                else { return }

                currentThreadID = tid
                cachedFrames.removeAll()
                selectedFrameIndex = 0
                if kind == 1 { activeStepRequestID = nil }
                if kind == 2, activeRunToRequestID == reqID {
                    activeRunToRequestID = nil
                }

                var bpID: String? = nil
                var matchedCondition: String? = nil
                var matchedLogMessage: String? = nil
                if kind == 2, let idx = managedBreakpoints.firstIndex(where: { $0.jdwpRequestID == reqID }) {
                    managedBreakpoints[idx].hitCount += 1
                    bpID = managedBreakpoints[idx].id
                    matchedCondition = managedBreakpoints[idx].condition
                    matchedLogMessage = managedBreakpoints[idx].logMessage
                    eventContinuation.yield(.breakpointUpdated(DriverBreakpointUpdate(
                        id: managedBreakpoints[idx].id,
                        isResolved: true,
                        isPending: false,
                        address: managedBreakpoints[idx].resolvedAddress,
                        resolvedLocation: managedBreakpoints[idx].resolvedLocation,
                        hitCount: managedBreakpoints[idx].hitCount
                    )))
                }

                if let cond = matchedCondition, !cond.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    _ = try? await fetchStackFrames(threadID: String(tid), range: 0..<8)
                    if !(await evaluateCondition(cond)) {
                        shouldResumeAfterComposite = true
                        continue
                    }
                }

                if let logMsg = matchedLogMessage, !logMsg.isEmpty {
                    eventContinuation.yield(.consoleOutput(.target, "[logpoint #\(bpID ?? "?")] \(logMsg)\n"))
                    shouldResumeAfterComposite = true
                    continue
                }

                let sig = await fetchClassSignature(classID: classID) ?? ""
                let src = await fetchSourceFileName(classID: classID)
                let line = await resolveLineNumber(classID: classID, methodID: methodID, codeIndex: codeIndex)
                let relPath = src.map { name -> String in
                    let pkg = Self.packagePath(fromSignature: sig)
                    return pkg.isEmpty ? name : "\(pkg)/\(name)"
                }
                let loc = (relPath != nil && line != nil) ? SourceLocation(file: relPath!, fullPath: relPath!, line: line!) : nil

                didStopForUser = true
                eventContinuation.yield(.stopped(StopInfo(
                    reason: kind == 2 ? .breakpointHit : .endSteppingRange,
                    address: Address(codeIndex),
                    codeLocation: .bytecodeOffset(scopeID: methodID, bci: UInt32(clamping: codeIndex), methodName: nil),
                    threadID: String(tid),
                    location: loc,
                    breakpointID: bpID
                )))

            case 8: // CLASS_PREPARE
                guard let reqID = try? reader.readInt32(),
                      let _ = try? reader.readID(size: idSizes.objectIDSize), // thread
                      let typeTag = try? reader.readByte(),
                      let classID = try? reader.readID(size: idSizes.referenceTypeIDSize),
                      let sig = try? reader.readString(),
                      let _ = try? reader.readInt32() // status
                else { return }
                classSignatureCache[classID] = sig

                let preparedSrcFile = await fetchSourceFileName(classID: classID)
                if let resolvedDisplay = preparedSrcFile.map({ name -> String in
                    let pkg = Self.packagePath(fromSignature: sig)
                    return pkg.isEmpty ? name : "\(pkg)/\(name)"
                }) ?? Self.inferredSourcePath(fromSignature: sig) {
                    let pkg = Self.packagePath(fromSignature: sig)
                    eventContinuation.yield(.classPrepared(SourceFileEntry(
                        id: resolvedDisplay,
                        fileName: URL(fileURLWithPath: resolvedDisplay).lastPathComponent,
                        displayPath: resolvedDisplay,
                        packageName: pkg.isEmpty ? nil : pkg.replacingOccurrences(of: "/", with: "."),
                        origin: preparedSrcFile != nil ? .driverCache : .symbolDebugInfo,
                        isResolvedOnDisk: false
                    )))
                }

                var prepIDsToClear = Set<Int32>()

                for idx in managedBreakpoints.indices where managedBreakpoints[idx].jdwpRequestID == nil {
                    let bp = managedBreakpoints[idx]
                    let targetBase = (bp.fileQuery as NSString).lastPathComponent
                    let matchesReq = (bp.classPrepareRequestID == reqID)
                    let matchesFile = (preparedSrcFile != nil && preparedSrcFile == targetBase)
                    guard matchesReq || matchesFile else { continue }
                    if let preparedSrcFile, preparedSrcFile != targetBase {
                        continue
                    }

                    let methods = await fetchMethods(classID: classID)
                    for m in methods {
                        if let table = await fetchLineTable(classID: classID, methodID: m.id),
                           let hit = table.first(where: { $0.line == bp.line }) ?? table.first(where: { $0.line > bp.line && $0.line <= bp.line + 3 }) {
                            managedBreakpoints[idx].jdwpRequestID = try? await setLocationBreakpoint(
                                typeTag: typeTag,
                                classID: classID,
                                methodID: m.id,
                                codeIndex: hit.codeIndex,
                                oneShot: false
                            )
                            managedBreakpoints[idx].resolvedAddress = Address(hit.codeIndex)
                            if let prepID = managedBreakpoints[idx].classPrepareRequestID {
                                managedBreakpoints[idx].classPrepareRequestID = nil
                                prepIDsToClear.insert(prepID)
                            }
                            eventContinuation.yield(.breakpointUpdated(DriverBreakpointUpdate(
                                id: managedBreakpoints[idx].id,
                                isResolved: true,
                                isPending: false,
                                address: managedBreakpoints[idx].resolvedAddress,
                                resolvedLocation: managedBreakpoints[idx].resolvedLocation
                            )))
                            break
                        }
                    }
                }

                for prepID in prepIDsToClear {
                    let stillNeeded = managedBreakpoints.contains { $0.classPrepareRequestID == prepID }
                    if !stillNeeded {
                        var clearW = JDWPWriter()
                        clearW.writeByte(8) // CLASS_PREPARE
                        clearW.writeInt32(prepID)
                        _ = try? await transport.sendCommand(set: 15, command: 2, payload: clearW.data)
                    }
                }

                if suspendPolicy != 0 {
                    shouldResumeAfterComposite = true
                }

            case 90: // VM_START
                guard let _ = try? reader.readInt32(), // requestID
                      let tid = try? reader.readID(size: idSizes.objectIDSize)
                else { return }
                if currentThreadID == 0 {
                    currentThreadID = tid
                }

            case 99: // VM_DEATH
                guard let _ = try? reader.readInt32() else { return }
                hasExited = true
                eventContinuation.yield(.consoleOutput(.log, "[JVM exited]\n"))
                eventContinuation.yield(.stopped(StopInfo(reason: .exited)))

            default:
                // Unknown variable-length event payload cannot be skipped safely; stop parsing this composite packet.
                return
            }
        }

        if shouldResumeAfterComposite && !didStopForUser && !hasExited {
            cachedFrames.removeAll()
            selectedFrameIndex = 0
            _ = try? await transport.sendCommand(set: 1, command: 9) // VirtualMachine.Resume
        }
    }

    // MARK: - JDWP Query Helpers

    private func sendChecked(set: UInt8, command: UInt8, payload: Data = Data()) async throws -> JDWPPacket {
        let reply = try await transport.sendCommand(set: set, command: command, payload: payload)
        guard reply.errorCode == 0 else {
            let cmdName = JDWPProtocolDescriber.commandName(set: set, command: command)
            let errName = JDWPProtocolDescriber.errorName(reply.errorCode)
            throw BackendError.commandFailed(
                command: "\(cmdName) (\(set),\(command))",
                message: "JDWP error \(reply.errorCode) (\(errName))"
            )
        }
        return reply
    }

    private func fetchThreadName(threadID: UInt64) async -> String {
        var w = JDWPWriter()
        w.writeID(threadID, size: idSizes.objectIDSize)
        guard let rep = try? await sendChecked(set: 11, command: 1, payload: w.data) else { return "" }
        var r = JDWPReader(rep.payload)
        return (try? r.readString()) ?? ""
    }

    private func fetchThreadStatus(threadID: UInt64) async -> String {
        var w = JDWPWriter()
        w.writeID(threadID, size: idSizes.objectIDSize)
        guard let rep = try? await sendChecked(set: 11, command: 4, payload: w.data) else { return "unknown" }
        var r = JDWPReader(rep.payload)
        let threadStatus = (try? r.readInt32()) ?? -1
        let suspendStatus = (try? r.readInt32()) ?? 0
        if suspendStatus != 0 { return "suspended" }
        switch threadStatus {
        case 0: return "zombie"
        case 1: return "running"
        case 2: return "sleeping"
        case 3: return "monitor"
        case 4: return "wait"
        default: return "unknown"
        }
    }

    private func fetchClassSignature(classID: UInt64) async -> String? {
        if let cached = classSignatureCache[classID] { return cached }
        var w = JDWPWriter()
        w.writeID(classID, size: idSizes.referenceTypeIDSize)
        guard let rep = try? await sendChecked(set: 2, command: 1, payload: w.data) else { return nil }
        var r = JDWPReader(rep.payload)
        if let sig = try? r.readString() {
            classSignatureCache[classID] = sig
            return sig
        }
        return nil
    }

    private func fetchSourceFileName(classID: UInt64, timeoutSeconds: TimeInterval = 10.0) async -> String? {
        await fetchSourceFileNameChecked(classID: classID, timeoutSeconds: timeoutSeconds).name
    }

    private func fetchSourceFileNameChecked(
        classID: UInt64,
        timeoutSeconds: TimeInterval = 10.0
    ) async -> (name: String?, transportFailed: Bool) {
        if let cached = classSourceFileCache[classID] { return (cached, false) }
        guard isConnected else { return (nil, true) }
        var w = JDWPWriter()
        w.writeID(classID, size: idSizes.referenceTypeIDSize)
        do {
            let rep = try await transport.sendCommand(set: 2, command: 7, payload: w.data, timeoutSeconds: timeoutSeconds)
            guard rep.errorCode == 0 else {
                return (nil, false)
            }
            var r = JDWPReader(rep.payload)
            if let name = try? r.readString(), !name.isEmpty {
                classSourceFileCache[classID] = name
                return (name, false)
            }
            return (nil, false)
        } catch {
            return (nil, true)
        }
    }

    private func fetchMethods(classID: UInt64) async -> [MethodEntry] {
        if let cached = methodInfoCache[classID] { return cached }
        var w = JDWPWriter()
        w.writeID(classID, size: idSizes.referenceTypeIDSize)
        guard let rep = try? await sendChecked(set: 2, command: 5, payload: w.data) else { return [] }
        var r = JDWPReader(rep.payload)
        guard let count = try? r.readInt32() else { return [] }
        var out: [MethodEntry] = []
        for _ in 0..<Int(count) {
            guard let mid = try? r.readID(size: idSizes.methodIDSize),
                  let name = try? r.readString(),
                  let sig = try? r.readString(),
                  let _ = try? r.readInt32()
            else { break }
            out.append(MethodEntry(id: mid, name: name, signature: sig))
        }
        methodInfoCache[classID] = out
        return out
    }

    private func fetchLineTable(classID: UInt64, methodID: UInt64) async -> [(codeIndex: UInt64, line: Int)]? {
        var w = JDWPWriter()
        w.writeID(classID, size: idSizes.referenceTypeIDSize)
        w.writeID(methodID, size: idSizes.methodIDSize)
        guard let rep = try? await sendChecked(set: 6, command: 1, payload: w.data) else { return nil }
        var r = JDWPReader(rep.payload)
        _ = try? r.readUInt64() // start
        _ = try? r.readUInt64() // end
        guard let count = try? r.readInt32() else { return nil }
        var entries: [(UInt64, Int)] = []
        for _ in 0..<Int(count) {
            guard let bci = try? r.readUInt64(), let line = try? r.readInt32() else { break }
            entries.append((bci, Int(line)))
        }
        return entries
    }

    private func resolveLineNumber(classID: UInt64, methodID: UInt64, codeIndex: UInt64) async -> Int? {
        guard let table = await fetchLineTable(classID: classID, methodID: methodID), !table.isEmpty else { return nil }
        var best: Int? = nil
        for entry in table {
            if entry.codeIndex <= codeIndex {
                best = entry.line
            } else {
                break
            }
        }
        return best ?? table.first?.line
    }

    // MARK: - Tagged Values & Object/Array Expansion

    private func readTaggedValue(from r: inout JDWPReader, name: String, fallbackType: String) async throws -> VariableNode {
        let tag = try r.readByte()
        switch tag {
        case UInt8(ascii: "B"):
            let v = Int8(bitPattern: try r.readByte())
            return VariableNode(id: "val_\(name)", name: name, typeName: "byte", value: "\(v)")
        case UInt8(ascii: "C"):
            let v = try r.readUInt16()
            let ch = UnicodeScalar(v).map { "'\($0)'" } ?? "\(v)"
            return VariableNode(id: "val_\(name)", name: name, typeName: "char", value: ch)
        case UInt8(ascii: "D"):
            let bits = try r.readUInt64()
            return VariableNode(id: "val_\(name)", name: name, typeName: "double", value: "\(Double(bitPattern: bits))")
        case UInt8(ascii: "F"):
            let bits = try r.readUInt32()
            return VariableNode(id: "val_\(name)", name: name, typeName: "float", value: "\(Float(bitPattern: bits))")
        case UInt8(ascii: "I"):
            let v = try r.readInt32()
            return VariableNode(id: "val_\(name)", name: name, typeName: "int", value: "\(v)")
        case UInt8(ascii: "J"):
            let v = try r.readInt64()
            return VariableNode(id: "val_\(name)", name: name, typeName: "long", value: "\(v)")
        case UInt8(ascii: "S"):
            let v = try r.readInt16()
            return VariableNode(id: "val_\(name)", name: name, typeName: "short", value: "\(v)")
        case UInt8(ascii: "Z"):
            let v = try r.readByte()
            return VariableNode(id: "val_\(name)", name: name, typeName: "boolean", value: v != 0 ? "true" : "false")
        case UInt8(ascii: "V"):
            return VariableNode(id: "val_\(name)", name: name, typeName: "void", value: "void")
        default:
            let objID = try r.readID(size: idSizes.objectIDSize)
            if objID == 0 {
                return VariableNode(id: "null_\(name)", name: name, typeName: fallbackType, value: "null")
            }
            return await formatTaggedObject(tag: tag, objectID: objID, name: name)
        }
    }

    private func formatTaggedObject(tag: UInt8, objectID: UInt64, name: String) async -> VariableNode {
        if tag == UInt8(ascii: "s") { // StringReference.Value
            var w = JDWPWriter()
            w.writeID(objectID, size: idSizes.objectIDSize)
            if let rep = try? await sendChecked(set: 10, command: 1, payload: w.data) {
                var r = JDWPReader(rep.payload)
                let str = (try? r.readString()) ?? ""
                return VariableNode(id: "obj:\(objectID)", name: name, typeName: "String", value: "\"\(str)\"")
            }
        }
        if tag == UInt8(ascii: "[") { // ArrayReference.Length
            var w = JDWPWriter()
            w.writeID(objectID, size: idSizes.objectIDSize)
            var len = 0
            if let rep = try? await sendChecked(set: 13, command: 1, payload: w.data) {
                var r = JDWPReader(rep.payload)
                len = Int((try? r.readInt32()) ?? 0)
            }
            return VariableNode(id: "arr:\(objectID)", name: name, typeName: "Array[\(len)]", value: "[\(len) elements]", childCount: len)
        }
        let typeName = await fetchObjectTypeName(objectID: objectID)
        return VariableNode(id: "obj:\(objectID)", name: name, typeName: typeName, value: "\(typeName)@\(objectID)", childCount: 1)
    }

    private func fetchObjectTypeName(objectID: UInt64) async -> String {
        var w = JDWPWriter()
        w.writeID(objectID, size: idSizes.objectIDSize)
        guard let rep = try? await sendChecked(set: 9, command: 1, payload: w.data) else { return "Object" }
        var r = JDWPReader(rep.payload)
        _ = try? r.readByte() // refTypeTag
        guard let typeID = try? r.readID(size: idSizes.referenceTypeIDSize),
              let sig = await fetchClassSignature(classID: typeID)
        else { return "Object" }
        return Self.formatJavaClassName(fromSignature: sig)
    }

    private func evaluateCondition(_ condition: String) async -> Bool {
        let trimmed = condition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let ops = ["==", "!=", ">=", "<=", ">", "<"]
        for op in ops {
            if let range = trimmed.range(of: op) {
                let lhsExpr = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let rhsRaw = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                guard let lhsVal = (try? await evaluateExpression(lhsExpr, frameIndex: 0))?.value else {
                    return true
                }
                if let a = Double(lhsVal), let b = Double(rhsRaw) {
                    switch op {
                    case "==": return a == b
                    case "!=": return a != b
                    case ">=": return a >= b
                    case "<=": return a <= b
                    case ">": return a > b
                    case "<": return a < b
                    default: return true
                    }
                }
                switch op {
                case "==": return lhsVal == rhsRaw
                case "!=": return lhsVal != rhsRaw
                default: return true
                }
            }
        }
        if let val = (try? await evaluateExpression(trimmed, frameIndex: 0))?.value {
            return val != "false" && val != "0" && val != "null"
        }
        return true
    }

    private func expandObject(objectID: UInt64) async throws -> [VariableNode] {
        var rtW = JDWPWriter()
        rtW.writeID(objectID, size: idSizes.objectIDSize)
        let rtRep = try await sendChecked(set: 9, command: 1, payload: rtW.data)
        var rtR = JDWPReader(rtRep.payload)
        _ = try rtR.readByte()
        let rootClassID = try rtR.readID(size: idSizes.referenceTypeIDSize)

        struct FieldInfo { let id: UInt64; let name: String; let sig: String }
        var instanceFields: [FieldInfo] = []
        var seenFieldNames = Set<String>()

        // Walk superclass chain up to java.lang.Object so inherited fields are visible
        var currentClassID: UInt64 = rootClassID
        for _ in 0..<16 where currentClassID != 0 {
            if let sig = await fetchClassSignature(classID: currentClassID), sig == "Ljava/lang/Object;" {
                break
            }
            var fW = JDWPWriter()
            fW.writeID(currentClassID, size: idSizes.referenceTypeIDSize)
            if let fRep = try? await sendChecked(set: 2, command: 4, payload: fW.data) { // ReferenceType.Fields
                var fR = JDWPReader(fRep.payload)
                let fieldCount = Int((try? fR.readInt32()) ?? 0)
                for _ in 0..<fieldCount {
                    guard let fid = try? fR.readID(size: idSizes.fieldIDSize),
                          let name = try? fR.readString(),
                          let sig = try? fR.readString(),
                          let modBits = try? fR.readInt32()
                    else { break }
                    if (modBits & 0x0008) == 0 && seenFieldNames.insert(name).inserted {
                        instanceFields.append(FieldInfo(id: fid, name: name, sig: sig))
                    }
                }
            }
            // ClassType.Superclass (CmdSet 3, Cmd 1)
            var supW = JDWPWriter()
            supW.writeID(currentClassID, size: idSizes.referenceTypeIDSize)
            if let supRep = try? await sendChecked(set: 3, command: 1, payload: supW.data) {
                var supR = JDWPReader(supRep.payload)
                currentClassID = (try? supR.readID(size: idSizes.referenceTypeIDSize)) ?? 0
            } else {
                break
            }
        }

        guard !instanceFields.isEmpty else { return [] }

        var gvW = JDWPWriter()
        gvW.writeID(objectID, size: idSizes.objectIDSize)
        gvW.writeInt32(Int32(instanceFields.count))
        for f in instanceFields {
            gvW.writeID(f.id, size: idSizes.fieldIDSize)
        }
        let gvRep = try await sendChecked(set: 9, command: 2, payload: gvW.data) // ObjectReference.GetValues
        var gvR = JDWPReader(gvRep.payload)
        let valCount = Int(try gvR.readInt32())
        var children: [VariableNode] = []
        for i in 0..<min(valCount, instanceFields.count) {
            let f = instanceFields[i]
            children.append(try await readTaggedValue(from: &gvR, name: f.name, fallbackType: Self.formatJavaType(f.sig)))
        }
        return children
    }

    private func expandArray(objectID: UInt64) async throws -> [VariableNode] {
        var lenW = JDWPWriter()
        lenW.writeID(objectID, size: idSizes.objectIDSize)
        let lenRep = try await sendChecked(set: 13, command: 1, payload: lenW.data)
        var lenR = JDWPReader(lenRep.payload)
        let total = Int(try lenR.readInt32())
        let count = min(total, 64)
        guard count > 0 else { return [] }

        var gvW = JDWPWriter()
        gvW.writeID(objectID, size: idSizes.objectIDSize)
        gvW.writeInt32(0)
        gvW.writeInt32(Int32(count))
        let gvRep = try await sendChecked(set: 13, command: 2, payload: gvW.data) // ArrayReference.GetValues
        var gvR = JDWPReader(gvRep.payload)
        let elemTag = try gvR.readByte()
        let elemCount = Int(try gvR.readInt32())

        var children: [VariableNode] = []
        let isObjectElem = (elemTag == UInt8(ascii: "L") || elemTag == UInt8(ascii: "[") || elemTag == UInt8(ascii: "s"))
        for idx in 0..<elemCount {
            if isObjectElem {
                children.append(try await readTaggedValue(from: &gvR, name: "[\(idx)]", fallbackType: "Object"))
            } else {
                // Primitive arrays pack untagged values; synthesize a 1-byte tag + value reader
                let node = try await readUntaggedPrimitive(tag: elemTag, from: &gvR, name: "[\(idx)]")
                children.append(node)
            }
        }
        return children
    }

    private func readUntaggedPrimitive(tag: UInt8, from r: inout JDWPReader, name: String) async throws -> VariableNode {
        switch tag {
        case UInt8(ascii: "B"): return VariableNode(id: "elem_\(name)", name: name, typeName: "byte", value: "\(Int8(bitPattern: try r.readByte()))")
        case UInt8(ascii: "C"):
            let v = try r.readUInt16()
            let ch = UnicodeScalar(v).map { "'\($0)'" } ?? "\(v)"
            return VariableNode(id: "elem_\(name)", name: name, typeName: "char", value: ch)
        case UInt8(ascii: "D"): return VariableNode(id: "elem_\(name)", name: name, typeName: "double", value: "\(Double(bitPattern: try r.readUInt64()))")
        case UInt8(ascii: "F"): return VariableNode(id: "elem_\(name)", name: name, typeName: "float", value: "\(Float(bitPattern: try r.readUInt32()))")
        case UInt8(ascii: "I"): return VariableNode(id: "elem_\(name)", name: name, typeName: "int", value: "\(try r.readInt32())")
        case UInt8(ascii: "J"): return VariableNode(id: "elem_\(name)", name: name, typeName: "long", value: "\(try r.readInt64())")
        case UInt8(ascii: "S"): return VariableNode(id: "elem_\(name)", name: name, typeName: "short", value: "\(try r.readInt16())")
        case UInt8(ascii: "Z"): return VariableNode(id: "elem_\(name)", name: name, typeName: "boolean", value: (try r.readByte()) != 0 ? "true" : "false")
        default: return VariableNode(id: "elem_\(name)", name: name, typeName: "?", value: "?")
        }
    }

    // MARK: - JNI Signature & Path Helpers

    public static func formatJavaClassName(fromSignature sig: String) -> String {
        var s = sig
        if s.hasPrefix("L") && s.hasSuffix(";") {
            s.removeFirst()
            s.removeLast()
        }
        return s.replacingOccurrences(of: "/", with: ".")
    }

    public static func packagePath(fromSignature sig: String) -> String {
        var s = sig
        if s.hasPrefix("L") && s.hasSuffix(";") {
            s.removeFirst()
            s.removeLast()
        }
        if let lastSlash = s.lastIndex(of: "/") {
            return String(s[..<lastSlash])
        }
        return ""
    }

    public static func formatJavaType(_ sig: String) -> String {
        switch sig {
        case "B": return "byte"
        case "C": return "char"
        case "D": return "double"
        case "F": return "float"
        case "I": return "int"
        case "J": return "long"
        case "S": return "short"
        case "Z": return "boolean"
        case "V": return "void"
        default:
            if sig.hasPrefix("[") {
                return formatJavaType(String(sig.dropFirst())) + "[]"
            }
            return formatJavaClassName(fromSignature: sig)
        }
    }

    public static func splitExpressionPath(_ expr: String) -> [String] {
        var out: [String] = []
        var current = ""
        for ch in expr {
            if ch == "." {
                if !current.isEmpty { out.append(current); current = "" }
            } else if ch == "[" {
                if !current.isEmpty { out.append(current); current = "" }
                current = "["
            } else if ch == "]" {
                current.append("]")
                out.append(current)
                current = ""
            } else if !ch.isWhitespace {
                current.append(ch)
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}
