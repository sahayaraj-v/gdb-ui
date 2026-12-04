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

    func testGDBMI3FullContractWithGDBServer() async throws {
        guard let tools = ToolchainProbe.workingGDBTools() else {
            throw XCTSkip("gdb and/or gdbserver not installed in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "gdb-contract")
        let sourcePath = try ToolchainProbe.fixturePath("c_sort/sort_demo.c")
        let binPath = (workspace.path as NSString).appendingPathComponent("sort_demo")
        try TargetProcessLauncher.compileC(compiler: tools.clang, sourcePath: sourcePath, outputPath: binPath)

        let loopLine = try ToolchainProbe.findMarkerLine("BP_LOOP", inFile: sourcePath)
        let server = try TargetProcessLauncher.launchGDBServer(gdbserver: tools.gdbserver, binaryPath: binPath)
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
            throw XCTSkip("gdb and/or gdbserver not installed in environment")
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

        // 2. Capture snapshot via GDBMI3Backend + gdbserver.
        let server = try TargetProcessLauncher.launchGDBServer(gdbserver: tools.gdbserver, binaryPath: binPath)
        defer { server.stop() }

        let backend = GDBMI3Backend()
        let collector = EventCollector(backend: backend)

        do {
            try await BackendContractSuite.runWithFailureLog(collector: collector, name: "gdb-oracle") {
                _ = try await backend.connect(config: TargetConnectionConfig(
                    backendID: "gdb-mi3",
                    transport: .remoteTCP,
                    gdbBinaryPath: tools.gdb,
                    host: "127.0.0.1",
                    port: server.port,
                    symbolFilePath: binPath,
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
}
