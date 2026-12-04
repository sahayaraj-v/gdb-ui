import Foundation
@preconcurrency import XCTest
import DebuggerCore
import DebuggerAdapter

struct ContractExpectation {
    let config: TargetConnectionConfig
    let primaryBreakpoint: BreakpointSpec
    let expectedFunctionAtPrimary: String
    let secondaryLineBreakpoint: BreakpointSpec?
    let expectedCallerFunction: String?
    let expectedLocalNames: [String]
    let expandableVariableName: String?
    let expectedChildName: String?
    let watchExpression: String?
    let evalExpression: String?
    let evalExpectedSubstring: String?
    let supportsStepInstruction: Bool
    let architecture: TargetArchitecture
    let continueToExitAfterContract: Bool
    let runConnectionProbe: Bool

    init(
        config: TargetConnectionConfig,
        primaryBreakpoint: BreakpointSpec,
        expectedFunctionAtPrimary: String,
        secondaryLineBreakpoint: BreakpointSpec? = nil,
        expectedCallerFunction: String? = nil,
        expectedLocalNames: [String] = [],
        expandableVariableName: String? = nil,
        expectedChildName: String? = nil,
        watchExpression: String? = nil,
        evalExpression: String? = nil,
        evalExpectedSubstring: String? = nil,
        supportsStepInstruction: Bool = true,
        architecture: TargetArchitecture = .aarch64,
        continueToExitAfterContract: Bool = true,
        runConnectionProbe: Bool = true
    ) {
        self.config = config
        self.primaryBreakpoint = primaryBreakpoint
        self.expectedFunctionAtPrimary = expectedFunctionAtPrimary
        self.secondaryLineBreakpoint = secondaryLineBreakpoint
        self.expectedCallerFunction = expectedCallerFunction
        self.expectedLocalNames = expectedLocalNames
        self.expandableVariableName = expandableVariableName
        self.expectedChildName = expectedChildName
        self.watchExpression = watchExpression
        self.evalExpression = evalExpression
        self.evalExpectedSubstring = evalExpectedSubstring
        self.supportsStepInstruction = supportsStepInstruction
        self.architecture = architecture
        self.continueToExitAfterContract = continueToExitAfterContract
        self.runConnectionProbe = runConnectionProbe
    }
}

enum BackendContractSuite {

    static func runWithFailureLog<T>(
        collector: EventCollector,
        name: String,
        body: () async throws -> T
    ) async throws -> T {
        do {
            return try await body()
        } catch {
            let log = await collector.consoleSnapshot()
            if !log.isEmpty {
                let attachment = XCTAttachment(string: log)
                attachment.name = "\(name)-wire-log.txt"
                attachment.lifetime = .keepAlways
                await MainActor.run {
                    XCTContext.runActivity(named: "\(name) Failure Diagnostics") { activity in
                        activity.add(attachment)
                    }
                }
            }
            throw error
        }
    }

    @discardableResult
    static func verifyFullLifecycle(
        backend: any DebuggerDriver,
        expectation: ContractExpectation,
        timeoutSeconds: Double = 15.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> SessionInfo {
        if expectation.runConnectionProbe {
            let probe = await backend.testConnection(config: expectation.config)
            XCTAssertTrue(
                probe.success,
                "[\(backend.id)] testConnection failed: \(probe.summary)",
                file: file,
                line: line
            )
        }

        let collector = EventCollector(backend: backend)

        do {
            return try await runWithFailureLog(collector: collector, name: backend.id) {
                let session = try await backend.connect(config: expectation.config)
                XCTAssertFalse(session.targetTitle.isEmpty, file: file, line: line)

                // Drain any immediate entry stop (e.g. VM_START or stopOnEntry) after settling briefly.
                try? await Task.sleep(nanoseconds: 150_000_000)
                await collector.clearPendingStops()

                let primaryBP = try await backend.addBreakpoint(expectation.primaryBreakpoint)
                let listedBPs = try await backend.listBreakpoints()
                XCTAssertTrue(
                    listedBPs.contains(where: { $0.id == primaryBP.id }),
                    "[\(backend.id)] listBreakpoints missing added breakpoint \(primaryBP.id)",
                    file: file,
                    line: line
                )

                var secondaryBP: Breakpoint?
                if let secSpec = expectation.secondaryLineBreakpoint {
                    secondaryBP = try await backend.addBreakpoint(secSpec)
                }

                try await backend.continueExecution()
                let stopInfo = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: timeoutSeconds)
                if let fn = stopInfo.functionName, !fn.isEmpty {
                    XCTAssertTrue(
                        fn.localizedCaseInsensitiveContains(expectation.expectedFunctionAtPrimary),
                        "[\(backend.id)] Expected stop in '\(expectation.expectedFunctionAtPrimary)', got '\(fn)'",
                        file: file,
                        line: line
                    )
                }

                // Threads & stack frames
                let threads = try await backend.fetchThreads()
                XCTAssertFalse(threads.isEmpty, "[\(backend.id)] Expected at least one thread", file: file, line: line)
                let activeThreadID = threads.first(where: \.isCurrent)?.id ?? threads.first?.id

                let frames = try await backend.fetchStackFrames(threadID: activeThreadID, range: 0..<16)
                XCTAssertFalse(frames.isEmpty, "[\(backend.id)] Expected non-empty stack frames", file: file, line: line)
                XCTAssertTrue(
                    frames[0].functionName.localizedCaseInsensitiveContains(expectation.expectedFunctionAtPrimary),
                    "[\(backend.id)] Top frame '\(frames[0].functionName)' did not match '\(expectation.expectedFunctionAtPrimary)'",
                    file: file,
                    line: line
                )

                if let caller = expectation.expectedCallerFunction {
                    XCTAssertTrue(
                        frames.contains(where: { $0.functionName.localizedCaseInsensitiveContains(caller) }),
                        "[\(backend.id)] Expected caller '\(caller)' in frames \(frames.map(\.functionName))",
                        file: file,
                        line: line
                    )
                    if frames.count > 1 {
                        try await backend.selectFrame(threadID: activeThreadID, frameIndex: 1)
                        try await backend.selectFrame(threadID: activeThreadID, frameIndex: 0)
                    }
                }

                // Locals, variable expansion, watches & evaluation
                let locals = try await backend.fetchLocals(threadID: activeThreadID, frameIndex: 0)
                for expectedName in expectation.expectedLocalNames {
                    XCTAssertTrue(
                        locals.contains(where: { $0.name == expectedName }),
                        "[\(backend.id)] Missing local '\(expectedName)' in \(locals.map(\.name))",
                        file: file,
                        line: line
                    )
                }

                if let expName = expectation.expandableVariableName {
                    let targetVar = try XCTUnwrap(
                        locals.first(where: { $0.name == expName }),
                        "[\(backend.id)] Missing expandable variable '\(expName)'",
                        file: file,
                        line: line
                    )
                    XCTAssertGreaterThan(targetVar.childCount, 0, file: file, line: line)
                    let children = try await backend.expandVariable(id: targetVar.id)
                    XCTAssertFalse(children.isEmpty, "[\(backend.id)] Expanding '\(expName)' returned empty children", file: file, line: line)
                    if let expectedChild = expectation.expectedChildName {
                        XCTAssertTrue(
                            children.contains(where: { $0.name.contains(expectedChild) }),
                            "[\(backend.id)] Missing child '\(expectedChild)' in \(children.map(\.name))",
                            file: file,
                            line: line
                        )
                    }
                }

                if let watchExpr = expectation.watchExpression {
                    let createdWatch = try await backend.createWatch(expression: watchExpr, threadID: activeThreadID, frameIndex: 0)
                    let watchNode = try XCTUnwrap(
                        createdWatch,
                        "[\(backend.id)] Expected non-nil watch node for '\(watchExpr)'",
                        file: file,
                        line: line
                    )
                    XCTAssertFalse(watchNode.value.isEmpty, "[\(backend.id)] Watch '\(watchExpr)' returned empty value", file: file, line: line)
                }

                if let evalExpr = expectation.evalExpression {
                    let evalResult = try await backend.evaluateExpression(evalExpr, frameIndex: 0)
                    XCTAssertFalse(evalResult.value.isEmpty, "[\(backend.id)] Evaluate '\(evalExpr)' returned empty value", file: file, line: line)
                    if let sub = expectation.evalExpectedSubstring {
                        XCTAssertTrue(
                            evalResult.value.contains(sub),
                            "[\(backend.id)] Eval '\(evalExpr)' = '\(evalResult.value)' did not contain '\(sub)'",
                            file: file,
                            line: line
                        )
                    }
                }

                // Capability-gated registers, memory, disassembly & branch analyzer
                var registers: [RegisterValue] = []
                if backend.capabilities.supportsRegisters {
                    registers = try await backend.fetchRegisters(threadID: activeThreadID, frameIndex: 0)
                    XCTAssertFalse(registers.isEmpty, "[\(backend.id)] Expected registers when supportsRegisters capability is set", file: file, line: line)
                }

                if backend.capabilities.supportsReadMemory, frames[0].address.rawValue != 0 {
                    let chunk = try await backend.readMemory(address: frames[0].address, count: 32, space: .virtual)
                    XCTAssertEqual(chunk.bytes.count, 32, file: file, line: line)
                    _ = try await backend.fetchMemoryRegions()
                }

                if frames[0].address.rawValue != 0 || backend.capabilities.supportsDisassembly {
                    let payload = try await backend.disassembleRaw(
                        range: .aroundAddress(frames[0].address, bytesBefore: 16, bytesAfter: 64),
                        mode: .mixedSourceAndAssembly,
                        syntax: .intel
                    )
                    let items = await DisassemblyEnricher().buildItems(
                        from: payload,
                        mode: .mixedSourceAndAssembly,
                        syntax: .intel,
                        architecture: expectation.architecture,
                        searchRoots: [],
                        sourceCache: SourceFileCache(),
                        driver: backend
                    )
                    XCTAssertFalse(items.isEmpty, "[\(backend.id)] Expected disassembly items", file: file, line: line)
                    _ = BranchAnalyzer.analyze(
                        items: items,
                        architecture: expectation.architecture,
                        activePC: frames[0].address,
                        registers: registers
                    )
                }

                // Source-line and instruction stepping
                await collector.clearPendingStops()
                try await backend.stepOver(granularity: .sourceLine)
                let stepStop = try await collector.awaitStopped(timeoutSeconds: timeoutSeconds)
                XCTAssertNotEqual(stepStop.reason, .exited, file: file, line: line)

                if expectation.supportsStepInstruction {
                    await collector.clearPendingStops()
                    try await backend.stepOver(granularity: .instruction)
                    let stepInsStop = try await collector.awaitStopped(timeoutSeconds: timeoutSeconds)
                    XCTAssertNotEqual(stepInsStop.reason, .exited, file: file, line: line)
                }

                // Disable & remove breakpoints cleanly
                try await backend.setBreakpointEnabled(id: primaryBP.id, enabled: false)
                try await backend.removeBreakpoint(id: primaryBP.id)
                if let sec = secondaryBP {
                    try await backend.removeBreakpoint(id: sec.id)
                }

                if expectation.continueToExitAfterContract {
                    await collector.clearPendingStops()
                    try await backend.continueExecution()
                    _ = try await collector.awaitExited(timeoutSeconds: timeoutSeconds)
                }

                try await backend.disconnect(killTarget: false)
                await collector.stop()
                return session
            }
        } catch {
            await collector.stop()
            try? await backend.disconnect(killTarget: true)
            throw error
        }
    }
}
