import XCTest
import DebuggerCore
@testable import DebuggerAdapter
@testable import BackendMock

final class DebuggerAdapterTests: XCTestCase {

    // MARK: - 1. Codable Envelope & Intent Contract

    func testJSONAdapterCodecEnvelopeAndIntentRoundTrip() throws {
        let connectIntent = UIUserIntent.connect(
            driverID: "gdb-mi3",
            transport: .remoteTCP,
            values: [
                AdapterDriverProfile.FieldKey.host: .string("127.0.0.1"),
                AdapterDriverProfile.FieldKey.port: .int(1234),
                AdapterDriverProfile.FieldKey.useExtendedRemote: .bool(true)
            ],
            configOverride: nil
        )
        let intentData = try JSONAdapterCodec.encodeIntent(connectIntent)
        let decodedIntent = try JSONAdapterCodec.decodeIntent(intentData)
        XCTAssertEqual(decodedIntent, connectIntent)

        let trace = WireTraceRecord(
            wireProtocol: .lldbDAP,
            direction: .outbound,
            summary: "stackTrace",
            rawPayload: #"{"command":"stackTrace","seq":1,"type":"request"}"#
        )
        let envelope = UIAdapterEnvelope(
            sequence: 42,
            epoch: 3,
            event: .wireTraceBatch([trace])
        )
        let envData = try JSONAdapterCodec.encodeEnvelope(envelope)
        let decodedEnv = try JSONAdapterCodec.decodeEnvelope(envData)
        XCTAssertEqual(decodedEnv.sequence, 42)
        XCTAssertEqual(decodedEnv.epoch, 3)
        XCTAssertEqual(decodedEnv.version, UIAdapterEnvelope.currentVersion)
        // ISO-8601 wire dates carry whole-second precision, so compare fields rather than raw `Date` equality.
        guard case .wireTraceBatch(let decodedTraces) = decodedEnv.event, let decodedTrace = decodedTraces.first else {
            return XCTFail("Expected wireTraceBatch envelope, got \(decodedEnv.event)")
        }
        XCTAssertEqual(decodedTraces.count, 1)
        XCTAssertEqual(decodedTrace.id, trace.id)
        XCTAssertEqual(decodedTrace.wireProtocol, trace.wireProtocol)
        XCTAssertEqual(decodedTrace.direction, trace.direction)
        XCTAssertEqual(decodedTrace.summary, trace.summary)
        XCTAssertEqual(decodedTrace.rawPayload, trace.rawPayload)
        XCTAssertEqual(decodedTrace.timestamp.timeIntervalSince1970, trace.timestamp.timeIntervalSince1970, accuracy: 1.0)
    }

    // MARK: - 2. CodeLocation & LocationNavigationHistory

    func testCodeLocationAndNavigationHistoryPreservesDistinctBytecodeScopes() {
        let locA = CodeLocation.bytecodeOffset(scopeID: 101, bci: 4, methodName: "Sort.partition")
        let locB = CodeLocation.bytecodeOffset(scopeID: 202, bci: 4, methodName: "Sort.swap")
        let locNative = CodeLocation.virtualAddress(Address(0x0000_0000_0000_0004))

        XCTAssertNotEqual(locA, locB)
        XCTAssertNotEqual(locA, locNative)
        XCTAssertNotEqual(locA.instructionItemID, locB.instructionItemID)
        XCTAssertTrue(locA.isBytecodeOffset)
        XCTAssertTrue(locNative.isVirtualAddress)

        var history = LocationNavigationHistory()
        history.push(locA)
        history.push(locB)
        history.push(locNative)
        XCTAssertTrue(history.canGoBack)
        XCTAssertFalse(history.canGoForward)

        XCTAssertEqual(history.goBack(), locB)
        XCTAssertEqual(history.goBack(), locA)
        XCTAssertFalse(history.canGoBack)
        XCTAssertEqual(history.goForward(), locB)
    }

    // MARK: - 3. BreakpointCoordinator Declarative, Pending & Client Evaluation

    func testBreakpointCoordinatorDeclarativeBucketsAndClientHitConditions() async throws {
        let driver = StubAdapterTestDriver(
            capabilities: DriverCapabilities(
                supportsLiveEvaluation: true,
                breakpointModel: .declarativeBuckets
            )
        )
        let coordinator = BreakpointCoordinator()

        let list1 = try await coordinator.addBreakpoint(
            BreakpointSpec(kind: .software, location: "/tmp/app.c:10"),
            using: driver
        )
        XCTAssertEqual(list1.count, 1)

        let list2 = try await coordinator.toggleSourceBreakpoint(
            file: "/tmp/app.c",
            line: 20,
            using: driver
        )
        XCTAssertEqual(list2.count, 2)

        let buckets = await driver.syncedSourceBuckets
        XCTAssertEqual(buckets["/tmp/app.c"]?.count, 2)

        // Toggle off line 10 -> bucket replaces declaratively with just line 20
        let list3 = try await coordinator.toggleSourceBreakpoint(
            file: "/tmp/app.c",
            line: 10,
            using: driver
        )
        XCTAssertEqual(list3.count, 1)
        XCTAssertEqual(list3.first?.location?.line, 20)

        // Client-side hit count & condition when native support is disabled
        let bpID = try XCTUnwrap(list3.first?.id)
        _ = try await coordinator.setHitCount(id: bpID, targetCount: 2, using: driver)
        _ = try await coordinator.setCondition(id: bpID, condition: "i == 5", using: driver)

        let stopInfo = StopInfo(reason: .breakpointHit, breakpointID: bpID)
        await driver.setEvalResponses(["i == 5": EvalResult(expression: "i == 5", value: "true")])

        // 1st hit < hitTarget(2) -> should not pause UI
        let firstEval = await coordinator.evaluateStopConditionIfNeeded(stopInfo: stopInfo, using: driver)
        XCTAssertFalse(firstEval.shouldPauseUI)

        // 2nd hit >= hitTarget(2) && condition true -> pauses UI
        let secondEval = await coordinator.evaluateStopConditionIfNeeded(stopInfo: stopInfo, using: driver)
        XCTAssertTrue(secondEval.shouldPauseUI)
    }

    func testBreakpointCoordinatorBytecodePendingAndClassPreparePromotion() async throws {
        let driver = StubAdapterTestDriver(
            capabilities: DriverCapabilities(
                supportsClassPrepareEvents: true,
                prefersSourceFilesBrowser: true,
                usesBytecodeAddressing: true,
                breakpointModel: .bytecodeLocation
            )
        )
        await driver.setThrowOnAddBreakpoint(true)

        let coordinator = BreakpointCoordinator()
        let pendingList = try await coordinator.addBreakpoint(
            BreakpointSpec(kind: .software, location: "DemoMain.java:18", logMessage: "reached loop"),
            using: driver
        )
        XCTAssertEqual(pendingList.count, 1)
        XCTAssertTrue(pendingList[0].isPending)
        XCTAssertFalse(pendingList[0].isResolved)

        await driver.setThrowOnAddBreakpoint(false)
        let entry = SourceFileEntry(
            displayPath: "com/acme/DemoMain.java",
            packageName: "com.acme",
            origin: .symbolDebugInfo
        )
        let promoted = await coordinator.resolvePendingForPreparedClass(entry, using: driver)
        XCTAssertEqual(promoted.count, 1)
        XCTAssertFalse(promoted[0].isPending)
        XCTAssertTrue(promoted[0].isResolved)
        XCTAssertEqual(promoted[0].logMessage, "reached loop")

        // Logpoint hits emit log line and continue automatically without pausing UI
        let stop = StopInfo(reason: .breakpointHit, breakpointID: promoted[0].id)
        let res = await coordinator.evaluateStopConditionIfNeeded(stopInfo: stop, using: driver)
        XCTAssertFalse(res.shouldPauseUI)
        XCTAssertNotNil(res.logpointLine)
    }

    // MARK: - 4. VariableManager Namespace Diff Isolation & Handle Cleanup

    func testVariableManagerNamespacesExpandedTreesAndHandleCleanup() async throws {
        let driver = StubAdapterTestDriver(capabilities: DriverCapabilities(supportsLiveEvaluation: true))
        await driver.setLocals([
            VariableNode(id: "var_idx", name: "idx", typeName: "int", value: "1", childCount: 0),
            VariableNode(id: "var_node", name: "node", typeName: "Node", value: "{...}", childCount: 1)
        ])
        await driver.setChildrenByID([
            "var_node": [VariableNode(id: "var_node.val", name: "val", typeName: "int", value: "10")]
        ])

        let manager = VariableManager()
        _ = await manager.refreshAll(threadID: "1", frameIndex: 0, using: driver)
        await driver.setWatchCreator { expr in
            VariableNode(id: "watch_idx", name: expr, expression: expr, typeName: "int", value: "100")
        }
        let withWatch = await manager.addWatch(expression: "idx", threadID: "1", frameIndex: 0, using: driver)
        XCTAssertEqual(withWatch.watches.count, 1)

        // Expand `node`
        let expanded = await manager.toggleExpansion(nodeID: "var_node", using: driver)
        XCTAssertTrue(expanded.locals.first(where: { $0.id == "var_node" })?.isExpanded == true)
        XCTAssertEqual(expanded.locals.first(where: { $0.id == "var_node" })?.children?.first?.value, "10")

        // Next stop: local `idx` changes (1 -> 2), child `val` changes (10 -> 20), watch `idx` stays 100
        await driver.setLocals([
            VariableNode(id: "var_idx", name: "idx", typeName: "int", value: "2", childCount: 0),
            VariableNode(id: "var_node", name: "node", typeName: "Node", value: "{...}", childCount: 1)
        ])
        await driver.setChildrenByID([
            "var_node": [VariableNode(id: "var_node.val", name: "val", typeName: "int", value: "20")]
        ])

        let step2 = await manager.refreshAll(threadID: "1", frameIndex: 0, using: driver)
        XCTAssertTrue(step2.changedIDs.contains("var_idx"))
        XCTAssertTrue(step2.changedIDs.contains("var_node.val"))
        XCTAssertFalse(step2.changedIDs.contains("watch_idx"))
        XCTAssertTrue(step2.locals.first(where: { $0.id == "var_node" })?.isExpanded == true)

        // Removing watch releases its driver handle cleanly
        _ = await manager.removeWatch(id: "watch_idx", using: driver)
        let released = await driver.releasedHandles
        XCTAssertTrue(released.contains("watch_idx"))
    }

    // MARK: - 5. DisassemblyEnricher Bytecode & Native Tokenization

    func testDisassemblyEnricherBytecodeAndNativeCanonicalTokens() async throws {
        let enricher = DisassemblyEnricher()

        // 0: iconst_0, 1: istore_1, 2: ireturn
        let payload = DriverDisassemblyPayload.bytecode(
            scopeID: 77,
            methodName: "Calc.zero",
            sourceFile: nil,
            rawBytes: [0x03, 0x3c, 0xac],
            lineByBCI: [0: 12]
        )
        let items = await enricher.buildItems(
            from: payload,
            mode: .mixedSourceAndAssembly,
            syntax: .intel,
            architecture: .jvm,
            searchRoots: [],
            sourceCache: SourceFileCache(),
            driver: nil
        )
        let insns = items.compactMap { item -> DisassemblyInstruction? in
            if case .instruction(let ins) = item.kind { return ins }
            return nil
        }
        XCTAssertEqual(insns.count, 3)
        XCTAssertEqual(insns[0].mnemonic, "iconst_0")
        XCTAssertEqual(insns[0].location.bytecodeScopeID, 77)
        XCTAssertEqual(insns[0].location.bytecodeOffsetValue, 0)

        // Canonical AArch64 operand tokens: w0 -> x0
        let rawNative = DisassemblyInstruction(
            address: Address(0x4000),
            opcodes: "00 00 00 8b",
            fullText: "add w0, x1, #0x10",
            functionName: "kmain",
            functionOffset: 0
        )
        let nativeItems = await enricher.buildItems(
            from: .native([rawNative]),
            mode: .assemblyOnly,
            syntax: .intel,
            architecture: .aarch64,
            searchRoots: [],
            sourceCache: SourceFileCache(),
            driver: nil
        )
        guard case .instruction(let enriched) = nativeItems.first?.kind else {
            return XCTFail("Expected enriched instruction")
        }
        let w0Token = enriched.semanticOperandTokens.first(where: { $0.text == "w0" })
        XCTAssertEqual(w0Token?.kind, .register)
        XCTAssertEqual(w0Token?.canonicalRegister, "x0")
        let immToken = enriched.semanticOperandTokens.first(where: { $0.text == "#0x10" })
        XCTAssertEqual(immToken?.kind, .immediate)
    }

    // MARK: - 6. SourceResolver Error Recovery & Language-Gated Hover

    func testSourceResolverErrorRecoveryAndLanguageGatedHover() async throws {
        let driver = StubAdapterTestDriver(capabilities: DriverCapabilities(supportsLiveEvaluation: true))
        await driver.setListSourcesShouldFail(true)

        let resolver = SourceResolver()
        let failSnap = await resolver.refreshSourceFiles(using: driver)
        XCTAssertNotNil(failSnap.filesError)
        XCTAssertFalse(failSnap.isLoadingFiles)

        await driver.setListSourcesShouldFail(false)
        await driver.setSourceEntries([
            SourceFileEntry(displayPath: "com/acme/App.java", packageName: "com.acme", origin: .symbolDebugInfo),
            SourceFileEntry(displayPath: "com/acme/App.java", packageName: "com.acme", origin: .symbolDebugInfo)
        ])
        let okSnap = await resolver.refreshSourceFiles(using: driver)
        XCTAssertNil(okSnap.filesError)
        XCTAssertEqual(okSnap.sourceFiles.count, 1) // deduplicated

        // Hover on .java must NOT retry with `&expr`, while .c MAY try `&expr`
        let caps = SessionCapabilities(supportsLiveEvaluation: true)
        await driver.setEvalResponses([
            "&(myVar)": EvalResult(expression: "&(myVar)", value: "0x7fff0010", typeName: "int *")
        ])

        let javaHover = await resolver.resolveHover(
            expression: "myVar",
            filePath: "com/acme/App.java",
            line: 10,
            threadID: "1",
            frameIndex: 0,
            capabilities: caps,
            using: driver
        )
        XCTAssertNil(javaHover.hoverResult)

        let cHover = await resolver.resolveHover(
            expression: "myVar",
            filePath: "/tmp/kernel.c",
            line: 10,
            threadID: "1",
            frameIndex: 0,
            capabilities: caps,
            using: driver
        )
        XCTAssertEqual(cHover.hoverResult?.value, "0x7fff0010")
    }

    // MARK: - 7. MemoryManager Dynamic Anchor & Region Cache

    func testMemoryManagerDynamicAnchorAndCachedRegions() async throws {
        let driver = StubAdapterTestDriver(
            capabilities: DriverCapabilities(supportsReadMemory: true, supportsWriteMemory: true)
        )
        await driver.setRegions([
            MemoryRegion(start: Address(0x2000_0000), end: Address(0x2000_1000), permissions: [.read, .execute], name: ".text")
        ])
        await driver.setMemoryHandler { addr, count in
            MemoryChunk(address: addr, space: .virtual, bytes: Data(repeating: 0xAA, count: count))
        }

        let manager = MemoryManager()
        let info = SessionInfo(
            backendID: "stub",
            targetTitle: "Test",
            architecture: .aarch64,
            initialPC: Address(0x2000_0040),
            isRemote: false
        )
        let anchorSnap = await manager.initializeAnchor(from: info)
        XCTAssertEqual(anchorSnap.selectedAddress, Address(0x2000_0040))

        let caps = SessionCapabilities(canReadMemory: true, canWriteMemory: true)
        _ = await manager.refreshIfNeeded(using: driver, capabilities: caps, fallbackSP: Address(0x2000_0F00), fallbackPC: nil)
        _ = await manager.refreshIfNeeded(using: driver, capabilities: caps, fallbackSP: Address(0x2000_0F00), fallbackPC: nil)

        // Regions fetched once and cached until forced reload
        let fetchCount1 = await driver.regionFetchCount
        XCTAssertEqual(fetchCount1, 1)

        let snapForce = await manager.refreshIfNeeded(
            using: driver,
            capabilities: caps,
            fallbackSP: Address(0x2000_0F00),
            fallbackPC: nil,
            forceMapReload: true
        )
        let fetchCount2 = await driver.regionFetchCount
        XCTAssertEqual(fetchCount2, 2)
        XCTAssertNotNil(snapForce.chunk)
        XCTAssertNotNil(snapForce.stackChunk)
    }

    // MARK: - 8. TelemetryPipeline Isolation

    func testTelemetryPipelineKeepsConsoleAndWireStreamsIsolated() {
        let pipeline = TelemetryPipeline()
        pipeline.appendConsole(stream: .target, text: ">>> hello target stdout\n")
        let trace = WireTraceRecord(
            wireProtocol: .gdbMI3,
            direction: .outbound,
            summary: "-exec-continue",
            rawPayload: "5-exec-continue\n"
        )
        pipeline.appendWireTrace(trace)

        XCTAssertEqual(pipeline.currentConsole().count, 1)
        XCTAssertEqual(pipeline.currentWireTraces().count, 1)
        XCTAssertEqual(pipeline.currentConsole().first?.stream, .target)
        XCTAssertEqual(pipeline.currentWireTraces().first?.wireProtocol, .gdbMI3)
    }

    // MARK: - 9. End-to-End DebuggerSessionAdapter with MockBackend

    func testSessionAdapterEndToEndWithMockBackend() async throws {
        let registry = DriverRegistry()
        registry.register(MockBackend.descriptor)
        let adapter = DebuggerSessionAdapter(registry: registry)

        await adapter.dispatch(.connect(
            driverID: "mock",
            transport: .mockFixture,
            values: [:],
            configOverride: TargetConnectionConfig(
                backendID: "mock",
                transport: .mockFixture,
                architecture: .aarch64,
                fixtureID: "aarch64-kernel-boot"
            )
        ))

        // Wait for initial hydration to complete
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            let snap = await adapter.currentSnapshot()
            if snap.status == .connectedPaused && !snap.isHydrating && !snap.disassembly.isEmpty {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let snap = await adapter.currentSnapshot()
        XCTAssertEqual(snap.status, .connectedPaused)
        XCTAssertTrue(snap.capabilities.canReadMemory)
        XCTAssertTrue(snap.capabilities.supportsMonitorConsole)
        XCTAssertFalse(snap.disassembly.isEmpty)
        XCTAssertFalse(snap.registers.isEmpty)
        XCTAssertFalse(snap.memoryRegions.isEmpty)
        XCTAssertNotNil(snap.memoryChunk)
        XCTAssertNotEqual(snap.selectedMemoryAddress.rawValue, 0)

        await adapter.dispatch(.stepOver(.instruction))
        let stepDeadline = Date().addingTimeInterval(3.0)
        var afterStep = await adapter.currentSnapshot()
        while Date() < stepDeadline {
            afterStep = await adapter.currentSnapshot()
            if afterStep.changedRegisterNames.contains("pc") && !afterStep.isHydrating {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(afterStep.changedRegisterNames.contains("pc"))

        await adapter.dispatch(.disconnect(killTarget: false))
        let finalSnap = await adapter.currentSnapshot()
        XCTAssertEqual(finalSnap.status, .disconnected)
    }
}

// MARK: - Configurable Stub Driver for Adapter Unit Tests

private actor StubAdapterTestDriver: DebuggerDriver {
    nonisolated let id: String = "stub"
    nonisolated let displayName: String = "Stub Driver"
    nonisolated let profile: AdapterDriverProfile = AdapterDriverProfile(
        id: "stub",
        displayName: "Stub Driver",
        subtitle: "Unit Test Driver",
        iconSystemName: "wrench",
        defaultTransport: .mockFixture,
        supportedTransports: [TransportPreset(transport: .mockFixture, label: "Stub")],
        fields: []
    )
    nonisolated let capabilities: DriverCapabilities
    nonisolated let events: AsyncStream<DriverEvent>
    private let eventContinuation: AsyncStream<DriverEvent>.Continuation

    private(set) var syncedSourceBuckets: [String: [BreakpointSpec]] = [:]
    private var nextBPID = 1
    private var evalResponses: [String: EvalResult] = [:]
    private var throwOnAddBP = false

    private var localsList: [VariableNode] = []
    private var childrenByID: [String: [VariableNode]] = [:]
    private var watchCreator: (@Sendable (String) -> VariableNode)?
    private(set) var releasedHandles: [String] = []

    private var listSourcesShouldFail = false
    private var sourceEntriesList: [SourceFileEntry] = []

    private var mockRegions: [MemoryRegion] = []
    private(set) var regionFetchCount = 0
    private var memoryHandler: (@Sendable (Address, Int) -> MemoryChunk)?

    init(capabilities: DriverCapabilities = DriverCapabilities()) {
        self.capabilities = capabilities
        var cont: AsyncStream<DriverEvent>.Continuation!
        self.events = AsyncStream<DriverEvent> { c in cont = c }
        self.eventContinuation = cont
    }

    func setEvalResponses(_ map: [String: EvalResult]) { evalResponses = map }
    func setThrowOnAddBreakpoint(_ flag: Bool) { throwOnAddBP = flag }
    func setLocals(_ list: [VariableNode]) { localsList = list }
    func setChildrenByID(_ map: [String: [VariableNode]]) { childrenByID = map }
    func setWatchCreator(_ block: @escaping @Sendable (String) -> VariableNode) { watchCreator = block }
    func setListSourcesShouldFail(_ flag: Bool) { listSourcesShouldFail = flag }
    func setSourceEntries(_ list: [SourceFileEntry]) { sourceEntriesList = list }
    func setRegions(_ list: [MemoryRegion]) { mockRegions = list }
    func setMemoryHandler(_ block: @escaping @Sendable (Address, Int) -> MemoryChunk) { memoryHandler = block }

    func testConnection(config: TargetConnectionConfig) async -> ConnectionTestResult {
        ConnectionTestResult(success: true, summary: "OK", checks: [])
    }

    func connect(config: TargetConnectionConfig) async throws -> SessionInfo {
        SessionInfo(
            backendID: id,
            targetTitle: "Stub",
            architecture: config.architecture,
            initialPC: nil,
            isRemote: false
        )
    }

    func disconnect(killTarget: Bool) async throws {
        eventContinuation.yield(.disconnected(reason: nil))
    }

    func continueExecution() async throws {}
    func interrupt() async throws {}
    func stepOver(granularity: StepGranularity) async throws {}
    func stepInto(granularity: StepGranularity) async throws {}
    func stepOut() async throws {}
    func runToAddress(_ address: Address) async throws {}
    func setProgramCounter(_ address: Address) async throws {}
    func fetchThreads() async throws -> [ThreadInfo] { [] }
    func fetchStackFrames(threadID: String?, range: Range<Int>) async throws -> [StackFrame] { [] }
    func selectThread(id: String) async throws {}
    func selectFrame(threadID: String?, frameIndex: Int) async throws {}
    func fetchRegisters(threadID: String?, frameIndex: Int) async throws -> [RegisterValue] { [] }
    func writeRegister(name: String, hexValue: String) async throws {}

    func readMemory(address: Address, count: Int, space: MemorySpace) async throws -> MemoryChunk {
        if let memoryHandler { return memoryHandler(address, count) }
        return MemoryChunk(address: address, space: space, bytes: Data(repeating: 0, count: count))
    }

    func writeMemory(address: Address, bytes: Data) async throws {}

    func fetchMemoryRegions() async throws -> [MemoryRegion] {
        regionFetchCount += 1
        return mockRegions
    }

    func disassembleRaw(range: DisassemblyRange, mode: DisassemblyMode, syntax: DisassemblySyntax) async throws -> DriverDisassemblyPayload {
        .native([])
    }

    func fetchLocals(threadID: String?, frameIndex: Int) async throws -> [VariableNode] {
        localsList
    }

    func expandVariable(id: String) async throws -> [VariableNode] {
        childrenByID[id] ?? []
    }

    func createWatch(expression: String, threadID: String?, frameIndex: Int) async throws -> VariableNode? {
        watchCreator?(expression)
    }

    func releaseVariableHandles(_ ids: [String]) async {
        releasedHandles.append(contentsOf: ids)
    }

    func evaluateExpression(_ expr: String, threadID: String?, frameIndex: Int) async throws -> EvalResult {
        if let hit = evalResponses[expr] { return hit }
        throw BackendError.commandFailed(command: expr, message: "No eval response")
    }

    func addBreakpoint(_ spec: BreakpointSpec) async throws -> Breakpoint {
        if throwOnAddBP {
            throw BackendError.commandFailed(command: "bp", message: "Class not yet loaded")
        }
        let bpID = "\(nextBPID)"
        nextBPID += 1
        return Breakpoint(
            id: bpID,
            kind: spec.kind,
            address: Address(0x1000),
            originalLocation: spec.location,
            condition: spec.condition,
            logMessage: spec.logMessage,
            isResolved: true
        )
    }

    func removeBreakpoint(id: String) async throws {}
    func setBreakpointEnabled(id: String, enabled: Bool) async throws {}
    func setBreakpointCondition(id: String, condition: String?) async throws {}
    func setBreakpointHitCount(id: String, count: Int?) async throws {}
    func listBreakpoints() async throws -> [Breakpoint] { [] }

    func syncSourceBreakpoints(file: String, specs: [BreakpointSpec]) async throws -> [Breakpoint] {
        syncedSourceBuckets[file] = specs
        return specs.enumerated().map { idx, spec in
            let parts = spec.location.split(separator: ":")
            let lineNum = parts.last.flatMap { Int($0) } ?? 1
            return Breakpoint(
                id: "src-\(lineNum)-\(idx)",
                kind: spec.kind,
                address: Address(0x1000 + UInt64(idx * 4)),
                location: SourceLocation(file: file, line: lineNum),
                originalLocation: spec.location,
                condition: spec.condition,
                isResolved: true
            )
        }
    }

    func syncFunctionBreakpoints(specs: [BreakpointSpec]) async throws -> [Breakpoint] { [] }
    func syncInstructionBreakpoints(addresses: [Address]) async throws -> [Breakpoint] { [] }
    func loadSymbols(path: String, textOffset: Address?) async throws {}
    func setArchitecture(_ arch: TargetArchitecture) async throws {}
    func fetchModules() async throws -> [SymbolModule] { [] }

    func listSourceEntries() async throws -> [SourceFileEntry] {
        if listSourcesShouldFail {
            throw BackendError.commandFailed(command: "listSources", message: "RPC timeout")
        }
        return sourceEntriesList
    }

    func fetchVirtualSource(path: String) async -> String? { nil }
    func executeConsoleCommand(_ command: String) async throws -> String { "" }
    func executeSecondaryCommand(_ command: String) async throws -> String { "" }
    func executeCustomAction(id: String, command: String) async throws -> String { "" }
}
