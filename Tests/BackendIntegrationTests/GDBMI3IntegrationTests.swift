import XCTest
import DebuggerCore
@testable import BackendGDBMI3

final class GDBMI3IntegrationTests: XCTestCase {

    private var hostArchitecture: TargetArchitecture {
        #if arch(arm64)
        return .aarch64
        #else
        return .x86_64
        #endif
    }

    func testGDBMI3FullContractWithLocalProgram() async throws {
        guard let tools = ToolchainProbe.workingGDBTools() else {
            throw XCTSkip("gdb not installed in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "gdb-local-contract")
        let sourcePath = try ToolchainProbe.fixturePath("c_sort/sort_demo.c")
        let binPath = (workspace.path as NSString).appendingPathComponent("sort_demo")
        try TargetProcessLauncher.compileC(compiler: tools.clang, sourcePath: sourcePath, outputPath: binPath)

        let loopLine = try ToolchainProbe.findMarkerLine("BP_LOOP", inFile: sourcePath)

        let config = TargetConnectionConfig(
            backendID: "gdb-mi3",
            transport: .localProcess,
            gdbBinaryPath: tools.gdb,
            executablePath: binPath,
            stopOnEntry: true,
            symbolFilePath: binPath,
            workingDirectory: workspace.path,
            architecture: hostArchitecture
        )

        let backend = GDBMI3Backend()
        let expectation = ContractExpectation(
            config: config,
            primaryBreakpoint: BreakpointSpec(kind: .software, location: "\(sourcePath):\(loopLine)"),
            expectedFunctionAtPrimary: "partition",
            expectedCallerFunction: "quicksort",
            expectedLocalNames: ["arr", "low", "high", "stats", "pivot"],
            expandableVariableName: "stats",
            expectedChildName: "swaps",
            watchExpression: "high",
            evalExpression: "stats->partitions",
            evalExpectedSubstring: "1",
            supportsStepInstruction: true,
            architecture: hostArchitecture,
            continueToExitAfterContract: true
        )

        try await BackendContractSuite.verifyFullLifecycle(
            backend: backend,
            expectation: expectation,
            timeoutSeconds: 15.0
        )
    }

    func testGDBMI3FullContractWithGDBServer() async throws {
        guard let tools = ToolchainProbe.workingGDBTools(),
              let gdbserver = tools.gdbserver
        else {
            throw XCTSkip("gdb and/or gdbserver not installed in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "gdb-server-contract")
        let sourcePath = try ToolchainProbe.fixturePath("c_sort/sort_demo.c")
        let binPath = (workspace.path as NSString).appendingPathComponent("sort_demo")
        try TargetProcessLauncher.compileC(compiler: tools.clang, sourcePath: sourcePath, outputPath: binPath)

        let loopLine = try ToolchainProbe.findMarkerLine("BP_LOOP", inFile: sourcePath)
        let server = try TargetProcessLauncher.launchGDBServer(gdbserver: gdbserver, binaryPath: binPath)
        defer { server.stop() }

        let config = TargetConnectionConfig(
            backendID: "gdb-mi3",
            transport: .remoteTCP,
            gdbBinaryPath: tools.gdb,
            host: "127.0.0.1",
            port: server.port,
            symbolFilePath: binPath,
            architecture: hostArchitecture
        )

        let backend = GDBMI3Backend()
        let expectation = ContractExpectation(
            config: config,
            primaryBreakpoint: BreakpointSpec(kind: .software, location: "\(sourcePath):\(loopLine)"),
            expectedFunctionAtPrimary: "partition",
            expectedCallerFunction: "quicksort",
            expectedLocalNames: ["arr", "low", "high", "stats", "pivot"],
            expandableVariableName: "stats",
            expectedChildName: "swaps",
            watchExpression: "high",
            evalExpression: "stats->partitions",
            evalExpectedSubstring: "1",
            supportsStepInstruction: true,
            architecture: hostArchitecture,
            continueToExitAfterContract: true
        )

        try await BackendContractSuite.verifyFullLifecycle(
            backend: backend,
            expectation: expectation,
            timeoutSeconds: 15.0
        )
    }

    func testGDBMI3DifferentialParityWithGDBCLI() async throws {
        guard let tools = ToolchainProbe.workingGDBTools() else {
            throw XCTSkip("gdb not installed in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "gdb-oracle")
        let sourcePath = try ToolchainProbe.fixturePath("c_sort/sort_demo.c")
        let binPath = (workspace.path as NSString).appendingPathComponent("sort_demo")
        try TargetProcessLauncher.compileC(compiler: tools.clang, sourcePath: sourcePath, outputPath: binPath)

        let loopLine = try ToolchainProbe.findMarkerLine("BP_LOOP", inFile: sourcePath)

        // 1. Capture reference snapshot via `gdb --batch`.
        let cliRaw = try CLIOracle.runGDBBatch(
            gdb: tools.gdb,
            executable: binPath,
            commands: [
                "break sort_demo.c:\(loopLine)",
                "run",
                "bt",
                "info args",
                "info locals"
            ]
        )
        let oracle = CLIOracle.parseGDBBacktraceAndLocals(cliRaw)
        XCTAssertTrue(
            oracle.frameFunctions.contains(where: { $0.contains("partition") }),
            "gdb CLI backtrace missing partition:\n\(cliRaw)"
        )

        // 2. Capture snapshot via GDBMI3Backend driving the local compiled program directly (no QEMU).
        let backend = GDBMI3Backend()
        let collector = EventCollector(backend: backend)

        do {
            try await BackendContractSuite.runWithFailureLog(collector: collector, name: "gdb-oracle") {
                _ = try await backend.connect(config: TargetConnectionConfig(
                    backendID: "gdb-mi3",
                    transport: .localProcess,
                    gdbBinaryPath: tools.gdb,
                    executablePath: binPath,
                    stopOnEntry: true,
                    symbolFilePath: binPath,
                    workingDirectory: workspace.path,
                    architecture: hostArchitecture
                ))
                try? await Task.sleep(nanoseconds: 150_000_000)
                await collector.clearPendingStops()

                _ = try await backend.addBreakpoint(BreakpointSpec(location: "\(sourcePath):\(loopLine)"))
                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 15.0)

                let frames = try await backend.fetchStackFrames(threadID: nil, range: 0..<16)
                let locals = try await backend.fetchLocals(threadID: nil, frameIndex: 0)

                for expectedFn in ["partition", "quicksort", "main"] {
                    XCTAssertTrue(frames.contains(where: { $0.functionName.contains(expectedFn) }))
                    XCTAssertTrue(oracle.frameFunctions.contains(where: { $0.contains(expectedFn) }))
                }
                for key in ["low", "high", "pivot"] {
                    let backendVal = locals.first(where: { $0.name == key })?.value
                    let oracleVal = oracle.locals[key]
                    XCTAssertNotNil(backendVal, "GDBMI3Backend missing local '\(key)'")
                    XCTAssertEqual(backendVal, oracleVal, "Mismatch between GDBMI3Backend and gdb CLI for '\(key)'")
                }

                try await backend.disconnect(killTarget: true)
                await collector.stop()
            }
        } catch {
            await collector.stop()
            try? await backend.disconnect(killTarget: true)
            throw error
        }
    }

    func testGDBMI3Phase2StepOutWatchpointConditionMemoryAndThreads() async throws {
        guard let tools = ToolchainProbe.workingGDBTools() else {
            throw XCTSkip("gdb not installed in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "gdb-phase2")
        let sourcePath = try ToolchainProbe.fixturePath("c_mt/mt_debug.c")
        let binPath = (workspace.path as NSString).appendingPathComponent("mt_debug")
        try TargetProcessLauncher.compileC(
            compiler: tools.clang,
            sourcePath: sourcePath,
            outputPath: binPath,
            extraFlags: ["-pthread"]
        )

        let innerLine = try ToolchainProbe.findMarkerLine("BP_INNER_CALC", inFile: sourcePath)
        let mutateLine = try ToolchainProbe.findMarkerLine("BP_MUTATE_WATCHED", inFile: sourcePath)
        let condLine = try ToolchainProbe.findMarkerLine("BP_COND_LOOP", inFile: sourcePath)

        let backend = GDBMI3Backend()
        let collector = EventCollector(backend: backend)

        do {
            try await BackendContractSuite.runWithFailureLog(collector: collector, name: "gdb-phase2") {
                _ = try await backend.connect(config: TargetConnectionConfig(
                    backendID: "gdb-mi3",
                    transport: .localProcess,
                    gdbBinaryPath: tools.gdb,
                    executablePath: binPath,
                    stopOnEntry: true,
                    symbolFilePath: binPath,
                    workingDirectory: workspace.path,
                    architecture: hostArchitecture
                ))
                try? await Task.sleep(nanoseconds: 150_000_000)
                await collector.clearPendingStops()

                // 1. Hit inner_calc -> stepOut -> outer_calc
                let innerBP = try await backend.addBreakpoint(BreakpointSpec(location: "\(sourcePath):\(innerLine)"))
                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 12.0)

                let innerFrames = try await backend.fetchStackFrames(threadID: nil, range: 0..<8)
                XCTAssertTrue(innerFrames.first?.functionName.contains("inner_calc") == true)

                await collector.clearPendingStops()
                try await backend.stepOut()
                _ = try await collector.awaitStopped(timeoutSeconds: 12.0)

                let outerFrames = try await backend.fetchStackFrames(threadID: nil, range: 0..<8)
                XCTAssertTrue(outerFrames.first?.functionName.contains("outer_calc") == true)

                // 2. Live writeMemory + readMemory round-trip on &g_memory_target
                let addrEval = try await backend.evaluateExpression("&g_memory_target", frameIndex: 0)
                let firstToken = addrEval.value.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? addrEval.value
                let targetAddr = try XCTUnwrap(Address(hexString: firstToken), "Failed to parse &g_memory_target address from '\(addrEval.value)'")
                let patched = Data([0xbe, 0xba, 0xfe, 0xca])
                try await backend.writeMemory(address: targetAddr, bytes: patched)
                let readBack = try await backend.readMemory(address: targetAddr, count: 4, space: .virtual)
                XCTAssertEqual(readBack.bytes, patched)

                // 3. Watchpoint + runToAddress ahead to BP_MUTATE_WATCHED
                try await backend.removeBreakpoint(id: innerBP.id)
                let watchBP = try await backend.addBreakpoint(BreakpointSpec(kind: .watchWrite, location: "g_watched_counter"))
                let outerPC = try XCTUnwrap(outerFrames.first?.address)
                let disasm = try await backend.disassemble(
                    range: .aroundAddress(outerPC, bytesBefore: 0, bytesAfter: 128),
                    mode: .assemblyOnly
                )
                if let mutateIns = disasm.compactMap({ item -> Address? in
                    if case .instruction(let ins) = item.kind,
                       ins.sourceLine == mutateLine,
                       ins.address.rawValue > outerPC.rawValue {
                        return ins.address
                    }
                    return nil
                }).first {
                    await collector.clearPendingStops()
                    try await backend.runToAddress(mutateIns)
                    _ = try await collector.awaitStopped(timeoutSeconds: 12.0)
                } else {
                    await collector.clearPendingStops()
                    try await backend.continueExecution()
                    _ = try await collector.awaitStopped(reason: .watchpointTrigger, timeoutSeconds: 12.0)
                }
                try await backend.removeBreakpoint(id: watchBP.id)

                // 4. Multi-thread & conditional breakpoint (`iter == 4`)
                let condBP = try await backend.addBreakpoint(BreakpointSpec(location: "\(sourcePath):\(condLine)"))
                try await backend.setBreakpointCondition(id: condBP.id, condition: "iter == 4")
                await collector.clearPendingStops()
                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 12.0)

                let locals = try await backend.fetchLocals(threadID: nil, frameIndex: 0)
                XCTAssertEqual(locals.first(where: { $0.name == "iter" })?.value, "4")

                let threads = try await backend.fetchThreads()
                XCTAssertGreaterThanOrEqual(threads.count, 2)
                if let other = threads.first(where: { !$0.isCurrent }) {
                    try await backend.selectThread(id: other.id)
                    let otherFrames = try await backend.fetchStackFrames(threadID: other.id, range: 0..<8)
                    XCTAssertFalse(otherFrames.isEmpty)
                }

                // 5. Remove breakpoints, let worker spin, interrupt(), then exit cleanly
                try await backend.removeBreakpoint(id: condBP.id)
                await collector.clearPendingStops()
                try await backend.continueExecution()
                try await Task.sleep(nanoseconds: 250_000_000)

                try await backend.interrupt()
                _ = try await collector.awaitStopped(timeoutSeconds: 10.0)

                await collector.clearPendingStops()
                try await backend.continueExecution()
                _ = try await collector.awaitExited(timeoutSeconds: 12.0)

                try await backend.disconnect(killTarget: false)
                await collector.stop()
            }
        } catch {
            await collector.stop()
            try? await backend.disconnect(killTarget: true)
            throw error
        }
    }
}
