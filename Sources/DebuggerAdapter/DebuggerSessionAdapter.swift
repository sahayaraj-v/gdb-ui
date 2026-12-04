import Foundation
import DebuggerCore

/// Central stateful session coordinator sitting between thin `DebuggerDriver` transports and `DebuggerUI`.
/// Owns stop-epoch cancellation, breakpoint coordination, variable tree diffs & handle cleanup,
/// disassembly/bytecode enrichment, source indexing, memory anchoring, and wire telemetry separation.
public actor DebuggerSessionAdapter: DebugAdapterClient {
    public nonisolated let registry: DriverRegistry
    public nonisolated let events: AsyncStream<UIAdapterEnvelope>
    private let eventContinuation: AsyncStream<UIAdapterEnvelope>.Continuation

    private let breakpointCoordinator = BreakpointCoordinator()
    private let variableManager = VariableManager()
    private let disassemblyEnricher = DisassemblyEnricher()
    private let sourceResolver = SourceResolver()
    private let memoryManager = MemoryManager()
    private let telemetry = TelemetryPipeline()

    private var activeDriver: (any DebuggerDriver)?
    private var driverEventPumpTask: Task<Void, Never>?
    private var hydrationTask: Task<Void, Never>?

    private var sequence: UInt64 = 0
    private var stopEpoch: UInt64 = 0
    private var isHydrating: Bool = false

    private var status: SessionStatusKind = .disconnected
    private var sessionInfo: SessionInfo?
    private var activeProfile: AdapterDriverProfile?
    private var capabilities: SessionCapabilities = .empty
    private var lastStopInfo: StopInfo?

    private var threads: [ThreadInfo] = []
    private var frames: [StackFrame] = []
    private var selectedThreadID: String?
    private var selectedFrameIndex: Int = 0
    private var stackDump: [Address] = []

    private var disassemblyItems: [DisassemblyItem] = []
    private var branchArrows: [BranchArrow] = []
    private var activeCodeLocation: CodeLocation?
    private var navigationHistory = LocationNavigationHistory()
    private var disassemblyMode: DisassemblyMode = .mixedSourceAndAssembly
    private var disassemblySyntax: DisassemblySyntax = .intel
    private var isLoadingDisassembly: Bool = false

    private var registers: [RegisterValue] = []
    private var previousRegisters: [RegisterValue] = []
    private var changedRegisterNames: Set<String> = []
    private var flagBits: [FlagBit] = []

    // Coalescing buffer for wire/console batches
    private var pendingConsoleBatch: [ConsoleEntry] = []
    private var pendingWireBatch: [WireTraceRecord] = []
    private var flushTask: Task<Void, Never>?

    public init(registry: DriverRegistry) {
        self.registry = registry
        var cont: AsyncStream<UIAdapterEnvelope>.Continuation!
        self.events = AsyncStream<UIAdapterEnvelope> { c in cont = c }
        self.eventContinuation = cont
    }

    public func registeredProfiles() async -> [AdapterDriverProfile] {
        registry.allProfiles()
    }

    public func profile(forID id: String) async -> AdapterDriverProfile? {
        registry.descriptor(forID: id)?.profile
    }

    public func currentSnapshot() async -> UISessionSnapshot {
        let varSnap = await variableManager.currentSnapshot()
        let memSnap = await memoryManager.snapshot()
        let srcSnap = await sourceResolver.snapshot()
        let bps = await breakpointCoordinator.currentBreakpoints()
        return UISessionSnapshot(
            status: status,
            sessionInfo: sessionInfo,
            capabilities: capabilities,
            activeProfile: activeProfile,
            stopInfo: lastStopInfo,
            stopEpoch: stopEpoch,
            threads: threads,
            frames: frames,
            selectedThreadID: selectedThreadID,
            selectedFrameIndex: selectedFrameIndex,
            stackDump: stackDump,
            stackChunk: memSnap.stackChunk,
            disassembly: disassemblyItems,
            branchArrows: branchArrows,
            activeCodeLocation: activeCodeLocation,
            canNavigateBack: navigationHistory.canGoBack,
            canNavigateForward: navigationHistory.canGoForward,
            disassemblyMode: disassemblyMode,
            disassemblySyntax: disassemblySyntax,
            isLoadingDisassembly: isLoadingDisassembly,
            registers: registers,
            changedRegisterNames: changedRegisterNames,
            flagBits: flagBits,
            locals: varSnap.locals,
            watches: varSnap.watches,
            changedVariableIDs: varSnap.changedIDs,
            breakpoints: bps,
            memoryRegions: memSnap.regions,
            memoryChunk: memSnap.chunk,
            changedHexOffsets: memSnap.changedHexOffsets,
            selectedMemoryAddress: memSnap.selectedAddress,
            activeMemorySpace: memSnap.activeSpace,
            valueInspector: memSnap.inspector,
            activeSourceLocation: srcSnap.activeLocation,
            openSourceTabs: srcSnap.openTabs,
            activeSourceTabID: srcSnap.activeTabID,
            sourceFiles: srcSnap.sourceFiles,
            isLoadingSourceFiles: srcSnap.isLoadingFiles,
            sourceFilesError: srcSnap.filesError,
            searchRoots: srcSnap.searchRoots,
            hoverResult: srcSnap.hoverResult,
            consoleEntries: telemetry.currentConsole(),
            wireTraces: telemetry.currentWireTraces(),
            isHydrating: isHydrating
        )
    }

    public func testConnection(config: TargetConnectionConfig) async -> ConnectionTestResult {
        guard let driver = registry.makeDriver(id: config.backendID) else {
            return ConnectionTestResult(
                success: false,
                summary: "Unknown driver '\(config.backendID)'",
                checks: []
            )
        }
        return await driver.testConnection(config: config)
    }

    public func evaluateHover(expression: String) async -> EvalResult? {
        guard status.isPaused else { return nil }
        let snap = await sourceResolver.resolveHover(
            expression: expression,
            filePath: nil,
            line: nil,
            threadID: selectedThreadID,
            frameIndex: selectedFrameIndex,
            capabilities: capabilities,
            using: activeDriver
        )
        emitSourceChanged(snap)
        guard let hover = snap.hoverResult else { return nil }
        return EvalResult(
            expression: hover.expression,
            value: hover.value,
            typeName: hover.typeName.isEmpty ? nil : hover.typeName
        )
    }

    // MARK: - Intent Dispatch

    public func dispatch(_ intent: UIUserIntent) async {
        switch intent {
        case .connect(let driverID, let transport, let values, let override):
            let config = override ?? buildConfig(driverID: driverID, transport: transport, values: values)
            await handleConnect(config: config)

        case .testConnection:
            break

        case .disconnect(let killTarget):
            await handleDisconnect(killTarget: killTarget)

        case .setArchitecture(let arch):
            await runDriverAction("Set Architecture") { driver in
                try await driver.setArchitecture(arch)
            }
            if let existing = sessionInfo {
                sessionInfo = SessionInfo(
                    backendID: existing.backendID,
                    targetTitle: existing.targetTitle,
                    architecture: arch,
                    initialPC: existing.initialPC,
                    isRemote: existing.isRemote,
                    consolePrompt: existing.consolePrompt,
                    consoleTitle: existing.consoleTitle,
                    prefersSourceFirst: existing.prefersSourceFirst
                )
                emitSessionChanged()
            }
            await hydrateAll(stopInfo: lastStopInfo, forceFullRefresh: false)

        case .loadSymbols(let path, let textOffset):
            await runDriverAction("Load Symbols") { driver in
                try await driver.loadSymbols(path: path, textOffset: textOffset)
            }
            let dir = URL(fileURLWithPath: path).deletingLastPathComponent().path
            if !dir.isEmpty {
                let srcSnap = await sourceResolver.addSearchRoot(dir)
                emitSourceChanged(srcSnap)
            }
            await hydrateAll(stopInfo: lastStopInfo, forceFullRefresh: true)

        case .continueExecution:
            await runDriverAction("Continue") { driver in
                try await driver.continueExecution()
            }

        case .pause:
            await runDriverAction("Pause") { driver in
                try await driver.interrupt()
            }

        case .stepOver(let granularity):
            await runDriverAction("Step Over") { driver in
                try await driver.stepOver(granularity: granularity)
            }

        case .stepInto(let granularity):
            await runDriverAction("Step Into") { driver in
                try await driver.stepInto(granularity: granularity)
            }

        case .stepOut:
            await runDriverAction("Step Out") { driver in
                try await driver.stepOut()
            }

        case .runToLocation(let location):
            guard let addr = location.virtualAddress else {
                emitError(title: "Run to Address", message: "Run-to-address is not supported for abstract bytecode locations.")
                return
            }
            await runDriverAction("Run to Address") { driver in
                try await driver.runToAddress(addr)
            }

        case .setProgramCounter(let address):
            await runDriverAction("Set Program Counter") { driver in
                try await driver.setProgramCounter(address)
            }

        case .selectThread(let threadID):
            await handleSelectThread(threadID)

        case .selectFrame(let threadID, let frameIndex):
            await handleSelectFrame(threadID: threadID, frameIndex: frameIndex)

        case .setDisassemblyMode(let mode):
            disassemblyMode = mode
            if let loc = activeCodeLocation {
                await refreshDisassembly(around: loc)
            }

        case .setDisassemblySyntax(let syntax):
            disassemblySyntax = syntax
            if let loc = activeCodeLocation {
                await refreshDisassembly(around: loc)
            }

        case .navigateToLocation(let location, let recordHistory):
            if recordHistory {
                navigationHistory.push(location)
            }
            activeCodeLocation = location
            await refreshDisassembly(around: location)

        case .navigateBack:
            if let prev = navigationHistory.goBack() {
                activeCodeLocation = prev
                await refreshDisassembly(around: prev)
            }

        case .navigateForward:
            if let next = navigationHistory.goForward() {
                activeCodeLocation = next
                await refreshDisassembly(around: next)
            }

        case .openSourceFile(let path, let line):
            let snap = await sourceResolver.openSourceFile(path: path, line: line, using: activeDriver)
            emitSourceChanged(snap)

        case .selectSourceTab(let id):
            let snap = await sourceResolver.selectTab(id: id)
            emitSourceChanged(snap)

        case .closeSourceTab(let id):
            let snap = await sourceResolver.closeTab(id: id)
            emitSourceChanged(snap)

        case .addSearchRoot(let root):
            let snap = await sourceResolver.addSearchRoot(root)
            emitSourceChanged(snap)
            await refreshSourceFiles()

        case .removeSearchRoot(let root):
            let snap = await sourceResolver.removeSearchRoot(root)
            emitSourceChanged(snap)
            await refreshSourceFiles()

        case .refreshSourceFiles:
            await refreshSourceFiles()

        case .requestHover(let expression, let filePath, let line):
            let snap = await sourceResolver.resolveHover(
                expression: expression,
                filePath: filePath,
                line: line,
                threadID: selectedThreadID,
                frameIndex: selectedFrameIndex,
                capabilities: capabilities,
                using: activeDriver
            )
            emitSourceChanged(snap)

        case .clearHover:
            let snap = await sourceResolver.clearHover()
            emitSourceChanged(snap)

        case .addBreakpoint(let spec):
            await handleAddBreakpoint(spec)

        case .toggleSourceBreakpoint(let file, let line):
            guard let driver = activeDriver else { return }
            do {
                let bps = try await breakpointCoordinator.toggleSourceBreakpoint(file: file, line: line, using: driver)
                emit(.breakpointsChanged(breakpoints: bps))
            } catch {
                emitError(title: "Breakpoint", message: error.localizedDescription)
            }

        case .toggleAddressBreakpoint(let address):
            guard let driver = activeDriver else { return }
            do {
                let bps = try await breakpointCoordinator.toggleAddressBreakpoint(address, using: driver)
                emit(.breakpointsChanged(breakpoints: bps))
            } catch {
                emitError(title: "Breakpoint", message: error.localizedDescription)
            }

        case .removeBreakpoint(let id):
            guard let driver = activeDriver else { return }
            do {
                let bps = try await breakpointCoordinator.removeBreakpoint(id: id, using: driver)
                emit(.breakpointsChanged(breakpoints: bps))
            } catch {
                emitError(title: "Remove Breakpoint", message: error.localizedDescription)
            }

        case .setBreakpointEnabled(let id, let enabled):
            guard let driver = activeDriver else { return }
            do {
                let bps = try await breakpointCoordinator.setEnabled(id: id, enabled: enabled, using: driver)
                emit(.breakpointsChanged(breakpoints: bps))
            } catch {
                emitError(title: "Toggle Breakpoint", message: error.localizedDescription)
            }

        case .setBreakpointCondition(let id, let condition):
            guard let driver = activeDriver else { return }
            do {
                let bps = try await breakpointCoordinator.setCondition(id: id, condition: condition, using: driver)
                emit(.breakpointsChanged(breakpoints: bps))
            } catch {
                emitError(title: "Breakpoint Condition", message: error.localizedDescription)
            }

        case .setBreakpointHitCount(let id, let targetCount):
            guard let driver = activeDriver else { return }
            do {
                let bps = try await breakpointCoordinator.setHitCount(id: id, targetCount: targetCount, using: driver)
                emit(.breakpointsChanged(breakpoints: bps))
            } catch {
                emitError(title: "Breakpoint Hit Count", message: error.localizedDescription)
            }

        case .toggleVariableExpansion(let nodeID):
            guard let driver = activeDriver else { return }
            let snap = await variableManager.toggleExpansion(nodeID: nodeID, using: driver)
            emit(.variablesChanged(locals: snap.locals, watches: snap.watches, changedIDs: snap.changedIDs))

        case .addWatch(let expr):
            guard let driver = activeDriver else { return }
            let snap = await variableManager.addWatch(
                expression: expr,
                threadID: selectedThreadID,
                frameIndex: selectedFrameIndex,
                using: driver
            )
            emit(.variablesChanged(locals: snap.locals, watches: snap.watches, changedIDs: snap.changedIDs))

        case .removeWatch(let id):
            guard let driver = activeDriver else { return }
            let snap = await variableManager.removeWatch(id: id, using: driver)
            emit(.variablesChanged(locals: snap.locals, watches: snap.watches, changedIDs: snap.changedIDs))

        case .evaluateExpression(let expr):
            await handleEvaluateExpression(expr)

        case .writeRegister(let name, let hexValue):
            guard let driver = activeDriver else { return }
            do {
                try await driver.writeRegister(name: name, hexValue: hexValue)
                let fetchedRegs = (try? await driver.fetchRegisters(threadID: selectedThreadID, frameIndex: selectedFrameIndex)) ?? registers
                updateRegisters(fetchedRegs, arch: sessionInfo?.architecture ?? .aarch64)
                emit(.registersChanged(registers: registers, changedNames: changedRegisterNames, flagBits: flagBits))
            } catch {
                emitError(title: "Write Register", message: error.localizedDescription)
            }

        case .readMemoryWindow(let addr, let count, let space):
            guard let driver = activeDriver else { return }
            do {
                let memSnap = try await memoryManager.readWindow(
                    address: addr,
                    count: count,
                    space: space,
                    capabilities: capabilities,
                    using: driver
                )
                emitMemoryChanged(memSnap)
            } catch {
                emitError(title: "Memory Read", message: error.localizedDescription)
            }

        case .selectMemoryAddress(let addr):
            let snap = await memoryManager.selectAddress(addr)
            emitMemoryChanged(snap)

        case .setMemorySpace(let space):
            let snap = await memoryManager.setActiveSpace(space, capabilities: capabilities)
            emitMemoryChanged(snap)
            if snap.selectedAddress.rawValue != 0, let driver = activeDriver {
                if let refreshed = try? await memoryManager.readWindow(
                    address: snap.selectedAddress,
                    count: snap.chunk?.bytes.count ?? 256,
                    space: snap.activeSpace,
                    capabilities: capabilities,
                    using: driver
                ) {
                    emitMemoryChanged(refreshed)
                }
            }

        case .writeMemory(let addr, let bytes):
            guard let driver = activeDriver else { return }
            do {
                let memSnap = try await memoryManager.writeMemory(
                    address: addr,
                    bytes: bytes,
                    capabilities: capabilities,
                    using: driver
                )
                emitMemoryChanged(memSnap)
            } catch {
                emitError(title: "Memory Write", message: error.localizedDescription)
            }

        case .inspectValue(let label, let address, let bytes):
            let snap = await memoryManager.inspectValue(label: label, address: address, bytes: bytes)
            emitMemoryChanged(snap)

        case .sendConsoleCommand(let command):
            guard let driver = activeDriver else { return }
            queueConsole(stream: .debugger, text: "\(capabilities.consolePrompt) \(command)\n")
            do {
                let out = try await driver.executeConsoleCommand(command)
                if !out.isEmpty {
                    queueConsole(stream: .debugger, text: out.hasSuffix("\n") ? out : out + "\n")
                }
            } catch {
                emitError(title: "Console Command", message: error.localizedDescription)
            }

        case .sendSecondaryConsoleCommand(let command):
            guard let driver = activeDriver else { return }
            let secPrompt = capabilities.secondaryConsole?.prompt ?? "(monitor)"
            queueConsole(stream: .monitor, text: "\(secPrompt) \(command)\n")
            do {
                let out = try await driver.executeSecondaryCommand(command)
                if !out.isEmpty {
                    queueConsole(stream: .monitor, text: out.hasSuffix("\n") ? out : out + "\n")
                }
            } catch {
                emitError(title: "Secondary Console", message: error.localizedDescription)
            }

        case .triggerCustomAction(let id):
            guard let driver = activeDriver else { return }
            guard let action = capabilities.customActions.first(where: { $0.id == id }) else {
                emitError(title: "Custom Action", message: "Unknown action '\(id)'")
                return
            }
            do {
                let out = try await driver.executeCustomAction(id: action.id, command: action.command)
                if !out.isEmpty {
                    let stream: ConsoleStream = (capabilities.secondaryConsole != nil) ? .monitor : .debugger
                    queueConsole(stream: stream, text: out.hasSuffix("\n") ? out : out + "\n")
                }
            } catch {
                emitError(title: action.title, message: error.localizedDescription)
            }
        }
    }

    // MARK: - Connection Lifecycle

    private func buildConfig(
        driverID: String,
        transport: TargetConnectionConfig.TransportKind,
        values: [String: ConfigFieldValue]
    ) -> TargetConnectionConfig {
        if let desc = registry.descriptor(forID: driverID) {
            return desc.profile.buildConnectionConfig(transport: transport, values: values)
        }
        return TargetConnectionConfig(backendID: driverID, transport: transport)
    }

    private func handleConnect(config: TargetConnectionConfig) async {
        await handleDisconnect(killTarget: false)

        guard let descriptor = registry.descriptor(forID: config.backendID) else {
            status = .error("Unknown driver '\(config.backendID)'")
            emitSessionChanged()
            return
        }

        let driver = descriptor.factory()
        activeDriver = driver
        activeProfile = descriptor.profile
        status = .connecting
        capabilities = buildSessionCapabilities(from: driver.capabilities, info: nil, profile: descriptor.profile)
        disassemblySyntax = driver.capabilities.defaultDisassemblySyntax

        await sourceResolver.seedSearchRoots(from: config)
        emitSessionChanged()
        emitSourceChanged(await sourceResolver.snapshot())

        let stream = driver.events
        driverEventPumpTask = Task { [weak self] in
            for await event in stream {
                await self?.handleDriverEvent(event)
            }
        }

        do {
            let info = try await driver.connect(config: config)
            sessionInfo = info
            capabilities = buildSessionCapabilities(from: driver.capabilities, info: info, profile: descriptor.profile)
            _ = await memoryManager.initializeAnchor(from: info)

            if let initialPC = info.initialPC {
                activeCodeLocation = .virtualAddress(initialPC)
                navigationHistory.push(.virtualAddress(initialPC))
            }

            if config.stopOnEntry || info.prefersSourceFirst {
                status = .connectedPaused
            } else {
                status = .connectedRunning
            }

            emitSessionChanged()
            await hydrateAll(stopInfo: nil, forceFullRefresh: true)
        } catch {
            driverEventPumpTask?.cancel()
            driverEventPumpTask = nil
            activeDriver = nil
            status = .error(error.localizedDescription)
            emitSessionChanged()
            emitError(title: "Connection Failed", message: error.localizedDescription, recoverable: true)
        }
    }

    private func handleDisconnect(killTarget: Bool) async {
        hydrationTask?.cancel()
        hydrationTask = nil
        driverEventPumpTask?.cancel()
        driverEventPumpTask = nil

        if let driver = activeDriver {
            try? await driver.disconnect(killTarget: killTarget)
            activeDriver = nil
        }

        await flushPendingTelemetry()
        await breakpointCoordinator.reset()
        await variableManager.reset()
        await sourceResolver.reset()
        await memoryManager.reset()
        telemetry.reset()

        stopEpoch &+= 1
        isHydrating = false
        status = .disconnected
        sessionInfo = nil
        activeProfile = nil
        capabilities = .empty
        lastStopInfo = nil
        threads.removeAll()
        frames.removeAll()
        selectedThreadID = nil
        selectedFrameIndex = 0
        stackDump.removeAll()
        disassemblyItems.removeAll()
        branchArrows.removeAll()
        activeCodeLocation = nil
        navigationHistory.clear()
        registers.removeAll()
        previousRegisters.removeAll()
        changedRegisterNames.removeAll()
        flagBits.removeAll()

        emit(.fullSnapshot(await currentSnapshot()))
    }

    // MARK: - Driver Events Handling

    private func handleDriverEvent(_ event: DriverEvent) async {
        switch event {
        case .stopped(let info):
            if info.reason == .exited {
                status = .exited
                lastStopInfo = info
                emitSessionChanged()
                queueConsole(stream: .target, text: "Target exited.\n")
                await flushPendingTelemetry()
                return
            }

            if let driver = activeDriver {
                let eval = await breakpointCoordinator.evaluateStopConditionIfNeeded(stopInfo: info, using: driver)
                if let logLine = eval.logpointLine {
                    queueConsole(stream: .debugger, text: logLine)
                }
                if !eval.shouldPauseUI {
                    try? await driver.continueExecution()
                    return
                }
            }

            lastStopInfo = info
            status = .connectedPaused
            if let loc = info.codeLocation {
                activeCodeLocation = loc
                navigationHistory.push(loc)
            }
            if let tid = info.threadID {
                selectedThreadID = tid
            }
            selectedFrameIndex = 0
            emitSessionChanged()
            emit(.breakpointsChanged(breakpoints: await breakpointCoordinator.currentBreakpoints()))

            await hydrateAll(stopInfo: info, forceFullRefresh: false)

        case .running:
            hydrationTask?.cancel()
            hydrationTask = nil
            status = .connectedRunning
            isHydrating = false
            emitSessionChanged()
            emit(.activityChanged(isHydrating: false))

        case .breakpointUpdated(let update):
            let bps = await breakpointCoordinator.applyDriverUpdate(update)
            emit(.breakpointsChanged(breakpoints: bps))

        case .classPrepared(let entry):
            let srcSnap = await sourceResolver.ingestClassPrepared(entry)
            emitSourceChanged(srcSnap)
            if let driver = activeDriver {
                let bps = await breakpointCoordinator.resolvePendingForPreparedClass(entry, using: driver)
                emit(.breakpointsChanged(breakpoints: bps))
            }

        case .memoryMapChanged(let regions):
            let memSnap = await memoryManager.setRegions(regions)
            emitMemoryChanged(memSnap)

        case .modulesChanged:
            break

        case .consoleOutput(let stream, let text):
            queueConsole(stream: stream, text: text)

        case .wireTrace(let trace):
            queueWireTrace(trace)

        case .error(let notice):
            emit(.errorRaised(notice))

        case .disconnected(let reason):
            if status != .disconnected {
                status = reason == nil ? .disconnected : .error(reason!)
                emitSessionChanged()
            }
            await flushPendingTelemetry()
        }
    }

    // MARK: - Stop-Epoch Two-Tier Hydration

    private func hydrateAll(stopInfo: StopInfo?, forceFullRefresh: Bool) async {
        hydrationTask?.cancel()
        stopEpoch &+= 1
        let epoch = stopEpoch

        guard let driver = activeDriver else { return }

        isHydrating = true
        emit(.activityChanged(isHydrating: true))

        hydrationTask = Task { [weak self] in
            guard let self else { return }
            await self.performCoalescedHydration(
                epoch: epoch,
                stopInfo: stopInfo,
                forceFullRefresh: forceFullRefresh,
                driver: driver
            )
        }
    }

    private func performCoalescedHydration(
        epoch: UInt64,
        stopInfo: StopInfo?,
        forceFullRefresh: Bool,
        driver: any DebuggerDriver
    ) async {
        guard epoch == stopEpoch, !Task.isCancelled else { return }

        // TIER 1: Threads + Top Frames + Source + Disassembly
        let fetchedThreads = (try? await driver.fetchThreads()) ?? []
        guard epoch == stopEpoch, !Task.isCancelled else { return }
        threads = fetchedThreads

        if let stopTID = stopInfo?.threadID, fetchedThreads.contains(where: { $0.id == stopTID }) {
            selectedThreadID = stopTID
        } else if let cur = fetchedThreads.first(where: \.isCurrent) {
            selectedThreadID = cur.id
        } else if selectedThreadID == nil {
            selectedThreadID = fetchedThreads.first?.id
        }

        let fetchedFrames = (try? await driver.fetchStackFrames(threadID: selectedThreadID, range: 0..<32)) ?? []
        guard epoch == stopEpoch, !Task.isCancelled else { return }
        frames = fetchedFrames
        stackDump = fetchedFrames.map(\.address)

        emit(.executionChanged(
            threads: threads,
            frames: frames,
            selectedThreadID: selectedThreadID,
            selectedFrameIndex: selectedFrameIndex,
            stackDump: stackDump
        ))

        let focusedFrame = frames.first(where: { $0.level == selectedFrameIndex }) ?? frames.first
        let focusLocation = focusedFrame?.codeLocation ?? stopInfo?.codeLocation ?? activeCodeLocation
        if let focusLocation {
            activeCodeLocation = focusLocation
            navigationHistory.push(focusLocation)
        }

        if let loc = focusedFrame?.location ?? stopInfo?.location {
            let srcSnap = await sourceResolver.openSourceLocation(loc, using: driver)
            guard epoch == stopEpoch, !Task.isCancelled else { return }
            emitSourceChanged(srcSnap)
        }

        let fetchedRegs = (try? await driver.fetchRegisters(threadID: selectedThreadID, frameIndex: selectedFrameIndex)) ?? []
        guard epoch == stopEpoch, !Task.isCancelled else { return }

        if let focusLocation, capabilities.canDisassemble {
            await hydrateDisassembly(around: focusLocation, registers: fetchedRegs, epoch: epoch, driver: driver)
        }

        updateRegisters(fetchedRegs, arch: sessionInfo?.architecture ?? .aarch64)
        emit(.registersChanged(
            registers: registers,
            changedNames: changedRegisterNames,
            flagBits: flagBits
        ))

        // TIER 2: Variables, Memory, and Source Catalog
        guard epoch == stopEpoch, !Task.isCancelled else { return }
        let varSnap = await variableManager.refreshAll(
            threadID: selectedThreadID,
            frameIndex: selectedFrameIndex,
            using: driver
        )
        guard epoch == stopEpoch, !Task.isCancelled else { return }
        emit(.variablesChanged(locals: varSnap.locals, watches: varSnap.watches, changedIDs: varSnap.changedIDs))

        let arch = sessionInfo?.architecture ?? .aarch64
        let spRegName = arch.stackPointerRegister.lowercased()
        let pcRegName = arch.programCounterRegister.lowercased()
        let fallbackSP = registers.first(where: { $0.name.lowercased() == spRegName })?.numericValue.map { Address($0) }
        let fallbackPC = registers.first(where: { $0.name.lowercased() == pcRegName })?.numericValue.map { Address($0) }
            ?? focusLocation?.virtualAddress

        let memSnap = await memoryManager.refreshIfNeeded(
            using: driver,
            capabilities: capabilities,
            fallbackSP: fallbackSP,
            fallbackPC: fallbackPC,
            forceMapReload: forceFullRefresh
        )
        guard epoch == stopEpoch, !Task.isCancelled else { return }
        emitMemoryChanged(memSnap)

        let srcSnapshotNow = await sourceResolver.snapshot()
        if forceFullRefresh || (capabilities.prefersSourceFilesBrowser && (stopInfo != nil || srcSnapshotNow.sourceFiles.isEmpty)) {
            await refreshSourceFiles()
        }

        guard epoch == stopEpoch, !Task.isCancelled else { return }
        isHydrating = false
        emit(.activityChanged(isHydrating: false))
    }

    private func refreshDisassembly(around location: CodeLocation) async {
        guard let driver = activeDriver, capabilities.canDisassemble else { return }
        let epoch = stopEpoch
        await hydrateDisassembly(around: location, registers: registers, epoch: epoch, driver: driver)
    }

    private func hydrateDisassembly(
        around location: CodeLocation,
        registers: [RegisterValue],
        epoch: UInt64,
        driver: any DebuggerDriver
    ) async {
        isLoadingDisassembly = true
        emit(.disassemblyChanged(
            items: disassemblyItems,
            branchArrows: branchArrows,
            activeLocation: activeCodeLocation,
            canGoBack: navigationHistory.canGoBack,
            canGoForward: navigationHistory.canGoForward,
            isLoading: true
        ))

        let range: DisassemblyRange
        switch location {
        case .virtualAddress(let addr):
            range = .aroundAddress(addr, bytesBefore: 64, bytesAfter: 192)
        case .bytecodeOffset(let scopeID, _, _):
            range = .aroundAddress(Address(scopeID), bytesBefore: 64, bytesAfter: 192)
        }

        let arch = sessionInfo?.architecture ?? .aarch64
        let roots = await sourceResolver.currentSearchRoots()
        if let payload = try? await driver.disassembleRaw(range: range, mode: disassemblyMode, syntax: disassemblySyntax) {
            let items = await disassemblyEnricher.buildItems(
                from: payload,
                mode: disassemblyMode,
                syntax: disassemblySyntax,
                architecture: arch,
                searchRoots: roots,
                sourceCache: sourceResolver.cache,
                driver: driver
            )
            guard epoch == stopEpoch, !Task.isCancelled else { return }
            disassemblyItems = items
            branchArrows = BranchAnalyzer.analyze(
                items: items,
                architecture: arch,
                activePC: activeCodeLocation?.rawComparableAddress,
                registers: registers
            )
        }

        isLoadingDisassembly = false
        emit(.disassemblyChanged(
            items: disassemblyItems,
            branchArrows: branchArrows,
            activeLocation: activeCodeLocation,
            canGoBack: navigationHistory.canGoBack,
            canGoForward: navigationHistory.canGoForward,
            isLoading: false
        ))
    }

    private func updateRegisters(_ fresh: [RegisterValue], arch: TargetArchitecture) {
        changedRegisterNames = DiffEngine.changedRegisters(previous: previousRegisters, current: fresh)
        previousRegisters = fresh
        registers = fresh
        let flagsReg = fresh.first(where: {
            $0.group == .flags || ["cpsr", "pstate", "eflags", "rflags", "sstatus"].contains($0.name.lowercased())
        })
        if let val = flagsReg?.numericValue {
            flagBits = RegisterClassifier.decodeFlags(value: val, architecture: arch)
        } else {
            flagBits = []
        }
    }

    // MARK: - Selection & Breakpoint / Eval Handlers

    private func handleSelectThread(_ threadID: String) async {
        guard let driver = activeDriver else { return }
        do {
            try await driver.selectThread(id: threadID)
            selectedThreadID = threadID
            selectedFrameIndex = 0
            await hydrateAll(stopInfo: lastStopInfo, forceFullRefresh: false)
        } catch {
            emitError(title: "Select Thread", message: error.localizedDescription)
        }
    }

    private func handleSelectFrame(threadID: String?, frameIndex: Int) async {
        guard let driver = activeDriver else { return }
        do {
            try await driver.selectFrame(threadID: threadID ?? selectedThreadID, frameIndex: frameIndex)
            if let threadID { selectedThreadID = threadID }
            selectedFrameIndex = frameIndex

            let frame = frames.first(where: { $0.level == frameIndex })
            if let loc = frame?.codeLocation {
                activeCodeLocation = loc
                navigationHistory.push(loc)
            }
            if let srcLoc = frame?.location {
                let srcSnap = await sourceResolver.openSourceLocation(srcLoc, using: driver)
                emitSourceChanged(srcSnap)
            }
            if let loc = activeCodeLocation {
                await refreshDisassembly(around: loc)
            }
            let fetchedRegs = (try? await driver.fetchRegisters(threadID: selectedThreadID, frameIndex: frameIndex)) ?? registers
            updateRegisters(fetchedRegs, arch: sessionInfo?.architecture ?? .aarch64)
            emit(.registersChanged(registers: registers, changedNames: changedRegisterNames, flagBits: flagBits))

            let varSnap = await variableManager.refreshAll(threadID: selectedThreadID, frameIndex: frameIndex, using: driver)
            emit(.variablesChanged(locals: varSnap.locals, watches: varSnap.watches, changedIDs: varSnap.changedIDs))
        } catch {
            emitError(title: "Select Frame", message: error.localizedDescription)
        }
    }

    private func handleAddBreakpoint(_ spec: BreakpointSpec) async {
        guard let driver = activeDriver else { return }
        do {
            let bps = try await breakpointCoordinator.addBreakpoint(spec, using: driver)
            emit(.breakpointsChanged(breakpoints: bps))
        } catch {
            emitError(title: "Add Breakpoint", message: error.localizedDescription)
        }
    }

    private func handleEvaluateExpression(_ expr: String) async {
        guard let driver = activeDriver else { return }
        do {
            let res = try await driver.evaluateExpression(expr, threadID: selectedThreadID, frameIndex: selectedFrameIndex)
            let formatted = (res.typeName.map { "(\($0)) " } ?? "") + res.value
            emit(.evaluationCompleted(ExpressionEvalOutput(expression: expr, output: formatted, isError: false)))
            queueConsole(stream: .debugger, text: "\(expr) = \(formatted)\n")
        } catch {
            emit(.evaluationCompleted(ExpressionEvalOutput(expression: expr, output: error.localizedDescription, isError: true)))
        }
    }

    private func refreshSourceFiles() async {
        guard let driver = activeDriver else { return }
        let loadingSnap = await sourceResolver.beginRefreshSourceFiles().snapshot
        emitSourceChanged(loadingSnap)
        let snap = await sourceResolver.refreshSourceFiles(using: driver)
        emitSourceChanged(snap)
    }

    private func runDriverAction(_ label: String, _ work: @Sendable (any DebuggerDriver) async throws -> Void) async {
        guard let driver = activeDriver else { return }
        do {
            try await work(driver)
        } catch {
            emitError(title: label, message: error.localizedDescription)
        }
    }

    // MARK: - Capability Normalization & Event Emission

    private func buildSessionCapabilities(
        from driverCaps: DriverCapabilities,
        info: SessionInfo?,
        profile: AdapterDriverProfile
    ) -> SessionCapabilities {
        SessionCapabilities(
            canStepInstruction: driverCaps.supportsStepInstruction,
            canReadMemory: driverCaps.supportsReadMemory,
            canWriteMemory: driverCaps.supportsWriteMemory,
            canDisassemble: driverCaps.supportsDisassembly,
            canReadRegisters: driverCaps.supportsRegisters,
            supportsReverseDebugging: driverCaps.supportsReverseExecution,
            supportsHardwareBreakpoints: driverCaps.supportsHardwareBreakpoints,
            supportsWatchpoints: driverCaps.supportsWatchpoints,
            supportsConditionalBreakpoints: driverCaps.supportsNativeConditions || driverCaps.supportsLiveEvaluation,
            supportsHitCountBreakpoints: driverCaps.supportsNativeHitCount || driverCaps.breakpointModel == .bytecodeLocation,
            supportsLogpoints: true,
            supportsMemorySpaces: driverCaps.supportsPhysicalMemory,
            supportsMonitorConsole: driverCaps.secondaryConsole != nil,
            supportsLiveEvaluation: driverCaps.supportsLiveEvaluation,
            supportsRuntimeTargetReset: driverCaps.supportsRuntimeReset,
            supportsDynamicArchitectureSwitch: driverCaps.supportsDynamicArchitectureSwitch,
            supportsSymbolRelocation: driverCaps.supportsSymbolRelocation,
            supportsSetNextStatement: driverCaps.supportsSetNextStatement,
            usesVirtualAddressing: !driverCaps.usesBytecodeAddressing,
            usesBytecodeAddressing: driverCaps.usesBytecodeAddressing,
            supportsBreakpointLocations: driverCaps.supportsBreakpointLocations,
            prefersSourceFilesBrowser: info?.prefersSourceFirst ?? driverCaps.prefersSourceFilesBrowser,
            consolePrompt: info?.consolePrompt ?? driverCaps.consolePrompt,
            consoleTitle: info?.consoleTitle ?? driverCaps.consoleTitle,
            emptySourcesHint: driverCaps.emptySourcesHint,
            secondaryConsole: driverCaps.secondaryConsole,
            customActions: driverCaps.customActions
        )
    }

    private func emitSessionChanged() {
        emit(.sessionChanged(
            status: status,
            sessionInfo: sessionInfo,
            capabilities: capabilities,
            activeProfile: activeProfile,
            stopInfo: lastStopInfo,
            stopEpoch: stopEpoch
        ))
    }

    private func emitSourceChanged(_ snap: SourceResolver.Snapshot) {
        emit(.sourceChanged(
            activeLocation: snap.activeLocation,
            openTabs: snap.openTabs,
            activeTabID: snap.activeTabID,
            sourceFiles: snap.sourceFiles,
            isLoadingFiles: snap.isLoadingFiles,
            filesError: snap.filesError,
            searchRoots: snap.searchRoots,
            hoverResult: snap.hoverResult
        ))
    }

    private func emitMemoryChanged(_ snap: MemoryManager.Snapshot) {
        emit(.memoryChanged(
            regions: snap.regions,
            chunk: snap.chunk,
            changedHexOffsets: snap.changedHexOffsets,
            stackChunk: snap.stackChunk,
            selectedAddress: snap.selectedAddress,
            activeSpace: snap.activeSpace,
            inspector: snap.inspector
        ))
    }

    private func emitError(title: String, message: String, recoverable: Bool = true) {
        emit(.errorRaised(UIErrorNotice(
            severity: .error,
            title: title,
            message: message,
            recoverable: recoverable
        )))
    }

    private func emit(_ kind: UIAdapterEventKind) {
        sequence &+= 1
        eventContinuation.yield(UIAdapterEnvelope(
            sequence: sequence,
            epoch: stopEpoch,
            event: kind
        ))
    }

    // MARK: - Coalesced Telemetry Batching

    private func queueConsole(stream: ConsoleStream, text: String) {
        guard let entry = telemetry.appendConsole(stream: stream, text: text) else { return }
        pendingConsoleBatch.append(entry)
        scheduleTelemetryFlush()
    }

    private func queueWireTrace(_ trace: WireTraceRecord) {
        let recorded = telemetry.appendWireTrace(trace)
        pendingWireBatch.append(recorded)
        scheduleTelemetryFlush()
    }

    private func scheduleTelemetryFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000)
            await self?.flushPendingTelemetry()
        }
    }

    private func flushPendingTelemetry() async {
        flushTask?.cancel()
        flushTask = nil

        if !pendingConsoleBatch.isEmpty {
            let batch = pendingConsoleBatch
            pendingConsoleBatch.removeAll(keepingCapacity: true)
            emit(.consoleBatch(batch))
        }
        if !pendingWireBatch.isEmpty {
            let batch = pendingWireBatch
            pendingWireBatch.removeAll(keepingCapacity: true)
            emit(.wireTraceBatch(batch))
        }
    }
}
