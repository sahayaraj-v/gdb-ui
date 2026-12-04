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
}
