import XCTest
import DebuggerCore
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
        let monOut = try await backend.executeMonitorCommand("info mem")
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
}
