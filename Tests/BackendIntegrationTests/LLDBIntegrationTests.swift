import XCTest
import DebuggerCore
@testable import BackendLLDB

final class LLDBIntegrationTests: XCTestCase {

    private var hostArchitecture: TargetArchitecture {
        #if arch(arm64)
        return .aarch64
        #else
        return .x86_64
        #endif
    }

    func testLLDBFullContractWithCompiledCProgram() async throws {
        guard let tools = ToolchainProbe.workingLLDBTools() else {
            throw XCTSkip("clang / lldb-dap not available in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "lldb-contract")
        let sourcePath = try ToolchainProbe.fixturePath("c_sort/sort_demo.c")
        let binPath = (workspace.path as NSString).appendingPathComponent("sort_demo")
        try TargetProcessLauncher.compileC(compiler: tools.clang, sourcePath: sourcePath, outputPath: binPath)

        let loopLine = try ToolchainProbe.findMarkerLine("BP_LOOP", inFile: sourcePath)

        let config = TargetConnectionConfig(
            backendID: "lldb-dap",
            transport: .localProcess,
            lldbBinaryPath: tools.lldbDAP,
            executablePath: binPath,
            stopOnEntry: true,
            symbolFilePath: binPath,
            workingDirectory: workspace.path,
            architecture: hostArchitecture
        )

        let backend = LLDBBackend()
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

    func testLLDBDifferentialParityWithLLDBCLI() async throws {
        guard let tools = ToolchainProbe.workingLLDBTools(),
              let lldbCLI = tools.lldb
        else {
            throw XCTSkip("clang / lldb-dap / lldb CLI required for differential oracle test")
        }

        let workspace = try TemporaryWorkspace(prefix: "lldb-oracle")
        let sourcePath = try ToolchainProbe.fixturePath("c_sort/sort_demo.c")
        let binPath = (workspace.path as NSString).appendingPathComponent("sort_demo")
        try TargetProcessLauncher.compileC(compiler: tools.clang, sourcePath: sourcePath, outputPath: binPath)

        let loopLine = try ToolchainProbe.findMarkerLine("BP_LOOP", inFile: sourcePath)

        // 1. Capture reference snapshot via `lldb --batch`.
        let cliRaw = try CLIOracle.runLLDBBatch(
            lldb: lldbCLI,
            executable: binPath,
            commands: [
                "breakpoint set --file sort_demo.c --line \(loopLine)",
                "run",
                "bt",
                "frame variable"
            ]
        )
        let oracle = CLIOracle.parseLLDBBacktraceAndLocals(cliRaw)
        XCTAssertTrue(
            oracle.frameFunctions.contains(where: { $0.contains("partition") }),
            "lldb CLI backtrace missing partition:\n\(cliRaw)"
        )

        // 2. Capture snapshot from LLDBBackend at the exact same line.
        let config = TargetConnectionConfig(
            backendID: "lldb-dap",
            transport: .localProcess,
            lldbBinaryPath: tools.lldbDAP,
            executablePath: binPath,
            stopOnEntry: true,
            symbolFilePath: binPath,
            workingDirectory: workspace.path,
            architecture: hostArchitecture
        )

        let backend = LLDBBackend()
        let collector = EventCollector(backend: backend)

        do {
            try await BackendContractSuite.runWithFailureLog(collector: collector, name: "lldb-oracle") {
                _ = try await backend.connect(config: config)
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
                    XCTAssertNotNil(backendVal, "LLDBBackend missing local '\(key)'")
                    XCTAssertEqual(backendVal, oracleVal, "Mismatch between LLDBBackend and lldb CLI for '\(key)'")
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

    func testLLDBMultiThreadStepOutRunToAddressAndInterrupt() async throws {
        guard let tools = ToolchainProbe.workingLLDBTools() else {
            throw XCTSkip("clang / lldb-dap not available in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "lldb-mt-step")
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

        let config = TargetConnectionConfig(
            backendID: "lldb-dap",
            transport: .localProcess,
            lldbBinaryPath: tools.lldbDAP,
            executablePath: binPath,
            stopOnEntry: true,
            symbolFilePath: binPath,
            workingDirectory: workspace.path,
            architecture: hostArchitecture
        )

        let backend = LLDBBackend()
        let collector = EventCollector(backend: backend)

        do {
            try await BackendContractSuite.runWithFailureLog(collector: collector, name: "lldb-mt-step") {
                _ = try await backend.connect(config: config)
                try? await Task.sleep(nanoseconds: 150_000_000)
                await collector.clearPendingStops()

                // 1. Hit inner_calc, then stepOut back into outer_calc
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

                // 2. Disassemble outer_calc and runToAddress ahead to BP_MUTATE_WATCHED
                let outerPC = try XCTUnwrap(outerFrames.first?.address)
                let disasm = try await backend.disassemble(
                    range: .aroundAddress(outerPC, bytesBefore: 0, bytesAfter: 128),
                    mode: .assemblyOnly
                )
                if let targetIns = disasm.compactMap({ item -> Address? in
                    if case .instruction(let ins) = item.kind,
                       ins.sourceLine == mutateLine,
                       ins.address.rawValue > outerPC.rawValue {
                        return ins.address
                    }
                    return nil
                }).first {
                    await collector.clearPendingStops()
                    try await backend.runToAddress(targetIns)
                    _ = try await collector.awaitStopped(timeoutSeconds: 12.0)
                    let landedFrames = try await backend.fetchStackFrames(threadID: nil, range: 0..<4)
                    XCTAssertTrue(landedFrames.first?.functionName.contains("outer_calc") == true)
                }

                // 3. Multi-thread stop & thread switching inside worker_step
                try await backend.removeBreakpoint(id: innerBP.id)
                let workerBP = try await backend.addBreakpoint(BreakpointSpec(location: "\(sourcePath):\(condLine)"))
                await collector.clearPendingStops()
                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 12.0)

                let threads = try await backend.fetchThreads()
                XCTAssertGreaterThanOrEqual(threads.count, 2, "Expected main + pthread worker in \(threads)")
                if let other = threads.first(where: { !$0.isCurrent }) {
                    try await backend.selectThread(id: other.id)
                    let otherFrames = try await backend.fetchStackFrames(threadID: other.id, range: 0..<8)
                    XCTAssertFalse(otherFrames.isEmpty)
                }

                // 4. Remove breakpoints, let worker enter spin window, interrupt(), then continue to exit
                try await backend.removeBreakpoint(id: workerBP.id)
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

    func testLLDBConditionalBreakpointWatchpointAndMemoryWrite() async throws {
        guard let tools = ToolchainProbe.workingLLDBTools() else {
            throw XCTSkip("clang / lldb-dap not available in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "lldb-watch-cond")
        let sourcePath = try ToolchainProbe.fixturePath("c_mt/mt_debug.c")
        let binPath = (workspace.path as NSString).appendingPathComponent("mt_debug")
        try TargetProcessLauncher.compileC(
            compiler: tools.clang,
            sourcePath: sourcePath,
            outputPath: binPath,
            extraFlags: ["-pthread"]
        )

        let outerCallLine = try ToolchainProbe.findMarkerLine("BP_OUTER_CALL", inFile: sourcePath)
        let condLine = try ToolchainProbe.findMarkerLine("BP_COND_LOOP", inFile: sourcePath)

        let config = TargetConnectionConfig(
            backendID: "lldb-dap",
            transport: .localProcess,
            lldbBinaryPath: tools.lldbDAP,
            executablePath: binPath,
            stopOnEntry: true,
            symbolFilePath: binPath,
            workingDirectory: workspace.path,
            architecture: hostArchitecture
        )

        let backend = LLDBBackend()
        let collector = EventCollector(backend: backend)

        do {
            try await BackendContractSuite.runWithFailureLog(collector: collector, name: "lldb-watch-cond") {
                _ = try await backend.connect(config: config)
                try? await Task.sleep(nanoseconds: 150_000_000)
                await collector.clearPendingStops()

                let entryBP = try await backend.addBreakpoint(BreakpointSpec(location: "\(sourcePath):\(outerCallLine)"))
                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 12.0)

                // 1. Live writeMemory + readMemory round-trip against g_memory_target
                let addrEval = try await backend.evaluateExpression("&g_memory_target", frameIndex: 0)
                let firstToken = addrEval.value.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? addrEval.value
                let targetAddr = try XCTUnwrap(Address(hexString: firstToken), "Failed to parse &g_memory_target address from '\(addrEval.value)'")
                let patched = Data([0xbe, 0xba, 0xfe, 0xca])
                try await backend.writeMemory(address: targetAddr, bytes: patched)
                let readBack = try await backend.readMemory(address: targetAddr, count: 4, space: .virtual)
                XCTAssertEqual(readBack.bytes, patched)

                // 2. Watchpoint on &g_watched_counter
                try await backend.removeBreakpoint(id: entryBP.id)
                let watchBP = try await backend.addBreakpoint(BreakpointSpec(kind: .watchWrite, location: "&g_watched_counter"))
                await collector.clearPendingStops()
                try await backend.continueExecution()
                let watchStop = try await collector.awaitStopped(reason: .watchpointTrigger, timeoutSeconds: 12.0)
                XCTAssertEqual(watchStop.reason, .watchpointTrigger)
                try await backend.removeBreakpoint(id: watchBP.id)

                // 3. Conditional breakpoint inside worker_step loop (`iter == 4`)
                let condBP = try await backend.addBreakpoint(BreakpointSpec(location: "\(sourcePath):\(condLine)"))
                try await backend.setBreakpointCondition(id: condBP.id, condition: "iter == 4")
                await collector.clearPendingStops()
                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 12.0)

                let locals = try await backend.fetchLocals(threadID: nil, frameIndex: 0)
                XCTAssertEqual(locals.first(where: { $0.name == "iter" })?.value, "4")

                try await backend.removeBreakpoint(id: condBP.id)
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
