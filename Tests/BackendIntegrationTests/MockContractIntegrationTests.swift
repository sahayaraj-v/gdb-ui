import XCTest
import DebuggerCore
@testable import DebuggerUI
@testable import BackendMock

final class MockContractIntegrationTests: XCTestCase {

    func testMockAArch64FullContract() async throws {
        let backend = MockBackend()
        // Instruction index 4 is initial PC; instruction 6..7 is inside mmu_map_range at *0xffff800000102420.
        let targetAddr = "*0xffff800000102420"
        let config = TargetConnectionConfig(
            backendID: "mock",
            transport: .mockFixture,
            architecture: .aarch64,
            fixtureID: "aarch64-kernel-boot"
        )

        let expectation = ContractExpectation(
            config: config,
            primaryBreakpoint: BreakpointSpec(kind: .software, location: targetAddr),
            expectedFunctionAtPrimary: "mmu_map_range",
            expectedCallerFunction: "kmain",
            expectedLocalNames: ["phys_base", "page_count", "idx"],
            expandableVariableName: "l3_table",
            expectedChildName: "[0]",
            watchExpression: "page_count",
            evalExpression: "phys_base",
            evalExpectedSubstring: "0x40100000",
            supportsStepInstruction: true,
            architecture: .aarch64,
            continueToExitAfterContract: false
        )

        try await BackendContractSuite.verifyFullLifecycle(backend: backend, expectation: expectation)
    }

    func testMockExtendedMemoryRegisterAndArchSwitch() async throws {
        let backend = MockBackend()
        let collector = EventCollector(backend: backend)

        let config = TargetConnectionConfig(
            backendID: "mock",
            transport: .mockFixture,
            architecture: .aarch64,
            fixtureID: "aarch64-kernel-boot"
        )
        _ = try await backend.connect(config: config)
        _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 5.0)
        await collector.clearPendingStops()

        // Memory write + readback round-trip
        let addr = Address(0xffff8000_00208000)
        let payload = Data([0xde, 0xad, 0xbe, 0xef])
        try await backend.writeMemory(address: addr, bytes: payload)
        let chunk = try await backend.readMemory(address: addr, count: 4, space: .virtual)
        XCTAssertEqual(chunk.bytes, payload)

        // Register write + readback
        try await backend.writeRegister(name: "x1", hexValue: "0x12345678")
        let regs = try await backend.fetchRegisters(threadID: nil, frameIndex: 0)
        XCTAssertEqual(regs.first(where: { $0.name == "x1" })?.numericValue, 0x12345678)

        // Monitor command + runToAddress
        let monOut = try await backend.executeSecondaryCommand("info mem")
        XCTAssertTrue(monOut.contains("40100000"))

        await collector.clearPendingStops()
        try await backend.runToAddress(Address(0xffff8000_00102434))
        let stop = try await collector.awaitStopped(timeoutSeconds: 5.0)
        XCTAssertEqual(stop.reason, .endSteppingRange)

        // Dynamic architecture switch
        await collector.clearPendingStops()
        try await backend.setArchitecture(.x86_64)
        _ = try await collector.awaitStopped(timeoutSeconds: 5.0)
        let frames = try await backend.fetchStackFrames(threadID: nil, range: 0..<4)
        XCTAssertEqual(frames.first?.functionName, "handle_page_fault")

        try await backend.disconnect(killTarget: false)
        await collector.stop()
    }

    func testMockStepOutConditionalBreakpointThreadSwitchAndInterrupt() async throws {
        let backend = MockBackend()
        let collector = EventCollector(backend: backend)

        let config = TargetConnectionConfig(
            backendID: "mock",
            transport: .mockFixture,
            architecture: .aarch64,
            fixtureID: "aarch64-kernel-boot"
        )
        _ = try await backend.connect(config: config)
        _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 5.0)
        await collector.clearPendingStops()

        let bp = try await backend.addBreakpoint(BreakpointSpec(location: "*0xffff800000102420"))
        try await backend.setBreakpointCondition(id: bp.id, condition: "idx == 2")
        let updated = try await backend.listBreakpoints()
        XCTAssertEqual(updated.first(where: { $0.id == bp.id })?.condition, "idx == 2")

        try await backend.selectThread(id: "2")
        _ = try await collector.awaitStopped(reason: .paused, timeoutSeconds: 5.0)
        let threads = try await backend.fetchThreads()
        XCTAssertTrue(threads.first(where: { $0.id == "2" })?.isCurrent == true)

        await collector.clearPendingStops()
        try await backend.interrupt()
        let pauseStop = try await collector.awaitStopped(reason: .paused, timeoutSeconds: 5.0)
        XCTAssertEqual(pauseStop.reason, .paused)

        await collector.clearPendingStops()
        try await backend.stepOut()
        let outStop = try await collector.awaitStopped(reason: .functionFinished, timeoutSeconds: 5.0)
        XCTAssertEqual(outStop.reason, .functionFinished)

        try await backend.disconnect(killTarget: false)
        await collector.stop()
    }

    @MainActor
    func testDebugStoreSourceFileRefreshStatesAndSearchRoot() async throws {
        let stub = SourceListDelegatingBackend()
        let registry = DriverRegistry()
        registry.register(DriverDescriptor(
            profile: stub.profile,
            capabilities: stub.capabilities,
            factory: { stub }
        ))

        let store = DebugStore(registry: registry)
        store.sourceSearchRoots = []

        await store.connect(config: TargetConnectionConfig(
            backendID: "mock-source-stub",
            transport: .mockFixture,
            architecture: .aarch64,
            fixtureID: "aarch64-kernel-boot"
        ))
        XCTAssertTrue(store.status.isConnected)

        let errorDeadline = Date().addingTimeInterval(3.0)
        while Date() < errorDeadline {
            if store.sourceFilesError != nil && !store.isRefreshingSourceFiles {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotNil(store.sourceFilesError)
        XCTAssertTrue(store.sourceFilesError?.contains("Simulated source list failure") == true)
        XCTAssertFalse(store.isRefreshingSourceFiles)

        await stub.setMode(shouldFail: false, files: ["mock/kernel/main.c", "mock/kernel/mmu.c"])
        await store.refreshAvailableSourceFiles()

        XCTAssertFalse(store.isRefreshingSourceFiles)
        XCTAssertNil(store.sourceFilesError)
        XCTAssertTrue(store.availableSourceFiles.contains("mock/kernel/main.c"))
        XCTAssertTrue(store.availableSourceFiles.contains("mock/kernel/mmu.c"))

        let workspace = try TemporaryWorkspace(prefix: "store-search-root")
        let localSource = (workspace.path as NSString).appendingPathComponent("ExtraHelper.c")
        try "int extra_helper(void) { return 42; }\n".write(
            toFile: localSource,
            atomically: true,
            encoding: .utf8
        )

        store.addSourceSearchRoot(workspace.path)
        let localDeadline = Date().addingTimeInterval(3.0)
        while Date() < localDeadline {
            if !store.isRefreshingSourceFiles &&
                store.availableSourceFiles.contains(where: { $0.hasSuffix("ExtraHelper.c") }) {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(
            store.availableSourceFiles.contains(where: { $0.hasSuffix("ExtraHelper.c") }),
            "Expected addSourceSearchRoot to populate ExtraHelper.c, got: \(store.availableSourceFiles)"
        )
        XCTAssertFalse(store.isRefreshingSourceFiles)

        await store.disconnect(killTarget: false)
    }
}

private actor SourceListDelegatingBackend: DebuggerDriver {
    private let inner = MockBackend()
    private var shouldFail: Bool = true
    private var stubFiles: [String] = []

    nonisolated var id: String { "mock-source-stub" }
    nonisolated var displayName: String { inner.displayName }
    nonisolated var profile: AdapterDriverProfile {
        let base = MockBackend.descriptor.profile
        return AdapterDriverProfile(
            id: "mock-source-stub",
            displayName: base.displayName,
            subtitle: base.subtitle,
            iconSystemName: base.iconSystemName,
            supportsTestConnection: base.supportsTestConnection,
            defaultTransport: base.defaultTransport,
            supportedTransports: base.supportedTransports,
            fields: base.fields
        )
    }
    nonisolated var capabilities: DriverCapabilities { inner.capabilities }
    nonisolated var events: AsyncStream<DriverEvent> { inner.events }

    func setMode(shouldFail: Bool, files: [String]) {
        self.shouldFail = shouldFail
        self.stubFiles = files
    }

    func testConnection(config: TargetConnectionConfig) async -> ConnectionTestResult {
        await inner.testConnection(config: config)
    }

    func connect(config: TargetConnectionConfig) async throws -> SessionInfo {
        try await inner.connect(config: config)
    }

    func disconnect(killTarget: Bool) async throws {
        try await inner.disconnect(killTarget: killTarget)
    }

    func loadSymbols(path: String, textOffset: Address?) async throws {
        try await inner.loadSymbols(path: path, textOffset: textOffset)
    }

    func setArchitecture(_ arch: TargetArchitecture) async throws {
        try await inner.setArchitecture(arch)
    }

    func continueExecution() async throws { try await inner.continueExecution() }
    func interrupt() async throws { try await inner.interrupt() }
    func stepOver(granularity: StepGranularity) async throws { try await inner.stepOver(granularity: granularity) }
    func stepInto(granularity: StepGranularity) async throws { try await inner.stepInto(granularity: granularity) }
    func stepOut() async throws { try await inner.stepOut() }
    func runToAddress(_ address: Address) async throws { try await inner.runToAddress(address) }
    func setProgramCounter(_ address: Address) async throws { try await inner.setProgramCounter(address) }
    func addBreakpoint(_ spec: BreakpointSpec) async throws -> Breakpoint { try await inner.addBreakpoint(spec) }
    func removeBreakpoint(id: String) async throws { try await inner.removeBreakpoint(id: id) }
    func setBreakpointEnabled(id: String, enabled: Bool) async throws { try await inner.setBreakpointEnabled(id: id, enabled: enabled) }
    func setBreakpointCondition(id: String, condition: String?) async throws { try await inner.setBreakpointCondition(id: id, condition: condition) }
    func setBreakpointHitCount(id: String, count: Int?) async throws { try await inner.setBreakpointHitCount(id: id, count: count) }
    func listBreakpoints() async throws -> [Breakpoint] { try await inner.listBreakpoints() }
    func fetchThreads() async throws -> [ThreadInfo] { try await inner.fetchThreads() }
    func selectThread(id: String) async throws { try await inner.selectThread(id: id) }
    func selectFrame(threadID: String?, frameIndex: Int) async throws {
        try await inner.selectFrame(threadID: threadID, frameIndex: frameIndex)
    }
    func fetchStackFrames(threadID: String?, range: Range<Int>) async throws -> [StackFrame] {
        try await inner.fetchStackFrames(threadID: threadID, range: range)
    }
    func fetchRegisters(threadID: String?, frameIndex: Int) async throws -> [RegisterValue] {
        try await inner.fetchRegisters(threadID: threadID, frameIndex: frameIndex)
    }
    func writeRegister(name: String, hexValue: String) async throws {
        try await inner.writeRegister(name: name, hexValue: hexValue)
    }
    func disassembleRaw(range: DisassemblyRange, mode: DisassemblyMode, syntax: DisassemblySyntax) async throws -> DriverDisassemblyPayload {
        try await inner.disassembleRaw(range: range, mode: mode, syntax: syntax)
    }
    func fetchVirtualSource(path: String) async -> String? {
        await inner.fetchVirtualSource(path: path)
    }
    func listSourceEntries() async throws -> [SourceFileEntry] {
        if shouldFail {
            throw BackendError.commandFailed(
                command: "Mock.AllClasses",
                message: "Simulated source list failure"
            )
        }
        return stubFiles.map { path in
            SourceFileEntry(
                id: path,
                fileName: (path as NSString).lastPathComponent,
                displayPath: path,
                fullPath: nil,
                origin: .driverCache,
                isResolvedOnDisk: false
            )
        }
    }
    func readMemory(address: Address, count: Int, space: MemorySpace) async throws -> MemoryChunk {
        try await inner.readMemory(address: address, count: count, space: space)
    }
    func writeMemory(address: Address, bytes: Data) async throws {
        try await inner.writeMemory(address: address, bytes: bytes)
    }
    func fetchMemoryRegions() async throws -> [MemoryRegion] {
        try await inner.fetchMemoryRegions()
    }
    func fetchLocals(threadID: String?, frameIndex: Int) async throws -> [VariableNode] {
        try await inner.fetchLocals(threadID: threadID, frameIndex: frameIndex)
    }
    func createWatch(expression: String, threadID: String?, frameIndex: Int) async throws -> VariableNode? {
        try await inner.createWatch(expression: expression, threadID: threadID, frameIndex: frameIndex)
    }
    func expandVariable(id: String) async throws -> [VariableNode] {
        try await inner.expandVariable(id: id)
    }
    func releaseVariableHandles(_ ids: [String]) async {
        await inner.releaseVariableHandles(ids)
    }
    func evaluateExpression(_ expr: String, threadID: String?, frameIndex: Int) async throws -> EvalResult {
        try await inner.evaluateExpression(expr, threadID: threadID, frameIndex: frameIndex)
    }
    func executeConsoleCommand(_ command: String) async throws -> String {
        try await inner.executeConsoleCommand(command)
    }
    func executeSecondaryCommand(_ command: String) async throws -> String {
        try await inner.executeSecondaryCommand(command)
    }
}
