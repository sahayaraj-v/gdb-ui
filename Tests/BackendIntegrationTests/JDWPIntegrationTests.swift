import XCTest
import DebuggerCore
@testable import DebuggerUI
@testable import BackendJDWP

final class JDWPIntegrationTests: XCTestCase {

    private func compileFixture(javac: String, into workspace: TemporaryWorkspace) throws -> (sourcePath: String, classesDir: String) {
        let sourcePath = try ToolchainProbe.fixturePath("java_sort/QuickSort.java")
        try TargetProcessLauncher.compileJava(
            javac: javac,
            sourcePath: sourcePath,
            outputDirectory: workspace.path
        )
        return (sourcePath, workspace.path)
    }

    func testJDWPConnectionProbeAndInvalidPort() async throws {
        guard let javaTools = ToolchainProbe.workingJavaTools() else {
            throw XCTSkip("JDK (javac/java) not available in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "jdwp-probe")
        let (_, classesDir) = try compileFixture(javac: javaTools.javac, into: workspace)
        let target = try TargetProcessLauncher.launchJDWPTarget(
            java: javaTools.java,
            classpath: classesDir,
            mainClass: "QuickSort"
        )
        defer { target.stop() }

        let backend = JDWPBackend()
        let okConfig = TargetConnectionConfig(
            backendID: "jdwp",
            transport: .remoteTCP,
            host: "127.0.0.1",
            port: target.port,
            architecture: .jvm
        )
        let okResult = await backend.testConnection(config: okConfig)
        XCTAssertTrue(okResult.success, "Expected JDWP probe to succeed: \(okResult.summary)")

        let badConfig = TargetConnectionConfig(
            backendID: "jdwp",
            transport: .remoteTCP,
            host: "127.0.0.1",
            port: 1,
            architecture: .jvm
        )
        let badResult = await backend.testConnection(config: badConfig)
        XCTAssertFalse(badResult.success, "Expected JDWP probe on closed port to fail")
    }

    func testJDWPFullContractAndInheritanceAndBytecodeStepping() async throws {
        guard let javaTools = ToolchainProbe.workingJavaTools() else {
            throw XCTSkip("JDK (javac/java) not available in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "jdwp-contract")
        let (sourcePath, classesDir) = try compileFixture(javac: javaTools.javac, into: workspace)
        let partitionLine = try ToolchainProbe.findMarkerLine("BP_PARTITION", inFile: sourcePath)

        let target = try TargetProcessLauncher.launchJDWPTarget(
            java: javaTools.java,
            classpath: classesDir,
            mainClass: "QuickSort"
        )
        defer { target.stop() }

        let config = TargetConnectionConfig(
            backendID: "jdwp",
            transport: .remoteTCP,
            host: "127.0.0.1",
            port: target.port,
            architecture: .jvm
        )

        let backend = JDWPBackend()
        // QuickSort class isn't loaded yet at VM_START, so QuickSort.java:<partitionLine>
        // exercises deferred CLASS_PREPARE breakpoint resolution as well.
        let expectation = ContractExpectation(
            config: config,
            primaryBreakpoint: BreakpointSpec(kind: .software, location: "QuickSort.java:\(partitionLine)"),
            expectedFunctionAtPrimary: "partition",
            expectedCallerFunction: "quicksort",
            expectedLocalNames: ["arr", "low", "high", "stats"],
            expandableVariableName: "stats",
            expectedChildName: "baseTag",
            watchExpression: "stats.label",
            evalExpression: "stats.baseTag",
            evalExpectedSubstring: "42",
            supportsStepInstruction: true,
            architecture: .jvm,
            continueToExitAfterContract: true,
            runConnectionProbe: false
        )

        let session = try await BackendContractSuite.verifyFullLifecycle(
            backend: backend,
            expectation: expectation,
            timeoutSeconds: 15.0
        )
        XCTAssertTrue(session.prefersSourceFirst)
        XCTAssertEqual(session.architecture, .jvm)
    }

    func testJDWPArrayExpansionAddressBreakpointClassExcludeAndConsoleSteps() async throws {
        guard let javaTools = ToolchainProbe.workingJavaTools() else {
            throw XCTSkip("JDK (javac/java) not available in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "jdwp-features")
        let (sourcePath, classesDir) = try compileFixture(javac: javaTools.javac, into: workspace)
        let beforePrintLine = try ToolchainProbe.findMarkerLine("BP_BEFORE_PRINT", inFile: sourcePath)
        let callSortLine = try ToolchainProbe.findMarkerLine("BP_CALL_QUICKSORT", inFile: sourcePath)
        let swapDoneLine = try ToolchainProbe.findMarkerLine("BP_SWAP_DONE", inFile: sourcePath)

        let target = try TargetProcessLauncher.launchJDWPTarget(
            java: javaTools.java,
            classpath: classesDir,
            mainClass: "QuickSort"
        )
        defer { target.stop() }

        let backend = JDWPBackend()
        let collector = EventCollector(backend: backend)

        do {
            try await BackendContractSuite.runWithFailureLog(collector: collector, name: "jdwp-features") {
                let config = TargetConnectionConfig(
                    backendID: "jdwp",
                    transport: .remoteTCP,
                    host: "127.0.0.1",
                    port: target.port,
                    architecture: .jvm
                )
                _ = try await backend.connect(config: config)
                await collector.clearPendingStops()

                // 1. Hit BP_BEFORE_PRINT (System.out.println), then verify Step Into skips JDK internals via ClassExclude.
                _ = try await backend.addBreakpoint(BreakpointSpec(location: "QuickSort.java:\(beforePrintLine)"))
                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 12.0)

                await collector.clearPendingStops()
                try await backend.stepInto(granularity: .sourceLine)
                _ = try await collector.awaitStopped(timeoutSeconds: 12.0)
                let postPrintFrames = try await backend.fetchStackFrames(threadID: nil, range: 0..<8)
                XCTAssertEqual(postPrintFrames.first?.functionName, "QuickSort.main")
                if let line = postPrintFrames.first?.location?.line {
                    XCTAssertEqual(line, callSortLine)
                }

                // 2. Step Into quicksort() -> partition(), verify int[] array expansion & dotted index eval.
                _ = try await backend.addBreakpoint(BreakpointSpec(location: "QuickSort.java:\(swapDoneLine)"))
                await collector.clearPendingStops()
                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 12.0)

                let locals = try await backend.fetchLocals(threadID: nil, frameIndex: 0)
                let arrNode = try XCTUnwrap(locals.first(where: { $0.name == "arr" }))
                let arrChildren = try await backend.expandVariable(id: arrNode.id)
                XCTAssertEqual(arrChildren.count, 6)
                XCTAssertEqual(arrChildren.first?.name, "[0]")

                let elem0 = try await backend.evaluateExpression("arr[0]", frameIndex: 0)
                XCTAssertFalse(elem0.value.isEmpty)

                // 3. Test console `ni` and `si` bytecode stepping commands.
                let preStepFrames = try await backend.fetchStackFrames(threadID: nil, range: 0..<4)
                let preStepPC = try XCTUnwrap(preStepFrames.first?.address)

                await collector.clearPendingStops()
                _ = try await backend.executeConsoleCommand("ni")
                let niStop = try await collector.awaitStopped(reason: .endSteppingRange, timeoutSeconds: 10.0)
                XCTAssertNotNil(niStop.address)

                await collector.clearPendingStops()
                _ = try await backend.executeConsoleCommand("si")
                let siStop = try await collector.awaitStopped(reason: .endSteppingRange, timeoutSeconds: 10.0)
                XCTAssertNotEqual(siStop.address, preStepPC)

                // 4. Test *0x... bytecode address breakpoint from disassembly items.
                let frames = try await backend.fetchStackFrames(threadID: nil, range: 0..<4)
                let currentPC = try XCTUnwrap(frames.first?.address)
                let payload = try await backend.disassembleRaw(
                    range: .aroundAddress(currentPC, bytesBefore: 0, bytesAfter: 64),
                    mode: .assemblyOnly,
                    syntax: .intel
                )
                guard case .bytecode(let scopeID, let methodName, let sourceFile, let rawBytes, let lineByBCI) = payload else {
                    return XCTFail("Expected .bytecode payload from JDWPBackend")
                }
                let decoded = JVMBytecodeDecoder.decode(
                    bytes: rawBytes,
                    scopeID: scopeID,
                    methodName: methodName,
                    sourceFile: sourceFile,
                    lineByBCI: lineByBCI
                )
                let nextBytecodeAddr = decoded.first(where: {
                    $0.address.rawValue > currentPC.rawValue
                })?.address
                if let addr = nextBytecodeAddr {
                    let addrBP = try await backend.addBreakpoint(BreakpointSpec(location: "*\(addr.shortHex)"))
                    XCTAssertEqual(addrBP.address, addr)
                    try await backend.removeBreakpoint(id: addrBP.id)
                }

                // 5. Run cleanly to VM_DEATH.
                let bps = try await backend.listBreakpoints()
                for bp in bps {
                    try await backend.removeBreakpoint(id: bp.id)
                }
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

    func testJDWPDifferentialParityWithJDBOracle() async throws {
        guard let javaTools = ToolchainProbe.workingJavaTools(),
              let jdb = javaTools.jdb
        else {
            throw XCTSkip("JDK with javac/java/jdb required for differential oracle test")
        }

        let workspace = try TemporaryWorkspace(prefix: "jdwp-oracle")
        let (sourcePath, classesDir) = try compileFixture(javac: javaTools.javac, into: workspace)
        let partitionLine = try ToolchainProbe.findMarkerLine("BP_PARTITION", inFile: sourcePath)

        // 1. Capture reference snapshot using real `jdb`.
        let oracle = try CLIOracle.runJDBSnapshot(
            jdb: jdb,
            java: javaTools.java,
            classpath: classesDir,
            mainClass: "QuickSort",
            methodName: "QuickSort.partition"
        )
        XCTAssertTrue(
            oracle.frameFunctions.contains(where: { $0.contains("QuickSort.partition") }),
            "jdb oracle frames did not include QuickSort.partition: \(oracle.rawOutput)"
        )

        // 2. Capture snapshot from JDWPBackend at QuickSort.partition entry.
        let target = try TargetProcessLauncher.launchJDWPTarget(
            java: javaTools.java,
            classpath: classesDir,
            mainClass: "QuickSort"
        )
        defer { target.stop() }

        let backend = JDWPBackend()
        let collector = EventCollector(backend: backend)

        do {
            try await BackendContractSuite.runWithFailureLog(collector: collector, name: "jdwp-oracle") {
                _ = try await backend.connect(config: TargetConnectionConfig(
                    backendID: "jdwp",
                    transport: .remoteTCP,
                    host: "127.0.0.1",
                    port: target.port,
                    architecture: .jvm
                ))
                await collector.clearPendingStops()
                _ = try await backend.addBreakpoint(BreakpointSpec(location: "QuickSort.java:\(partitionLine)"))
                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 12.0)

                let frames = try await backend.fetchStackFrames(threadID: nil, range: 0..<16)
                let locals = try await backend.fetchLocals(threadID: nil, frameIndex: 0)

                // Compare user stack frames & primitive arguments between JDWPBackend and jdb oracle.
                let backendFunctions = frames.map(\.functionName)
                for expectedFn in ["QuickSort.partition", "QuickSort.quicksort", "QuickSort.main"] {
                    XCTAssertTrue(backendFunctions.contains(expectedFn), "JDWP missing \(expectedFn) in \(backendFunctions)")
                    XCTAssertTrue(
                        oracle.frameFunctions.contains(where: { $0.contains(expectedFn) }),
                        "jdb oracle missing \(expectedFn) in \(oracle.frameFunctions)"
                    )
                }

                for key in ["low", "high"] {
                    let backendVal = locals.first(where: { $0.name == key })?.value
                    let oracleVal = oracle.locals[key]
                    XCTAssertNotNil(backendVal, "JDWP missing local '\(key)'")
                    XCTAssertEqual(backendVal, oracleVal, "Mismatch between JDWPBackend and jdb for '\(key)'")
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

    func testJDWPMultiThreadSelectAndConditionalBreakpoint() async throws {
        guard let javaTools = ToolchainProbe.workingJavaTools() else {
            throw XCTSkip("JDK (javac/java) not available in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "jdwp-mt-cond")
        let sourcePath = try ToolchainProbe.fixturePath("java_mt/MultiThreadApp.java")
        try TargetProcessLauncher.compileJava(javac: javaTools.javac, sourcePath: sourcePath, outputDirectory: workspace.path)
        let condLine = try ToolchainProbe.findMarkerLine("BP_COND_LOOP", inFile: sourcePath)

        let target = try TargetProcessLauncher.launchJDWPTarget(
            java: javaTools.java,
            classpath: workspace.path,
            mainClass: "MultiThreadApp"
        )
        defer { target.stop() }

        let backend = JDWPBackend()
        let collector = EventCollector(backend: backend)

        do {
            try await BackendContractSuite.runWithFailureLog(collector: collector, name: "jdwp-mt-cond") {
                _ = try await backend.connect(config: TargetConnectionConfig(
                    backendID: "jdwp",
                    transport: .remoteTCP,
                    host: "127.0.0.1",
                    port: target.port,
                    architecture: .jvm
                ))
                await collector.clearPendingStops()

                // Set conditional breakpoint inside workerStep loop (`iter == 4`)
                let condBP = try await backend.addBreakpoint(BreakpointSpec(location: "MultiThreadApp.java:\(condLine)"))
                try await backend.setBreakpointCondition(id: condBP.id, condition: "iter == 4")

                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 12.0)

                // Verify worker thread is active and condition filtered iterations 0..3
                let threads = try await backend.fetchThreads()
                let mainThread = try XCTUnwrap(threads.first(where: { $0.name == "main" }), "Missing main thread in \(threads.map(\.name))")
                let workerThread = try XCTUnwrap(threads.first(where: { $0.name == "worker-alpha" }), "Missing worker-alpha in \(threads.map(\.name))")

                let workerFrames = try await backend.fetchStackFrames(threadID: workerThread.id, range: 0..<8)
                XCTAssertTrue(workerFrames.first?.functionName.contains("workerStep") == true)

                let workerLocals = try await backend.fetchLocals(threadID: workerThread.id, frameIndex: 0)
                XCTAssertEqual(workerLocals.first(where: { $0.name == "iter" })?.value, "4")

                // Switch to `main` thread (which is blocked in Thread.join) and inspect its stack
                try await backend.selectThread(id: mainThread.id)
                let mainFrames = try await backend.fetchStackFrames(threadID: mainThread.id, range: 0..<12)
                XCTAssertTrue(mainFrames.contains(where: { $0.functionName.contains("MultiThreadApp.main") }))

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

    func testJDWPStepOutRunToAddressAndInterrupt() async throws {
        guard let javaTools = ToolchainProbe.workingJavaTools() else {
            throw XCTSkip("JDK (javac/java) not available in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "jdwp-stepout")
        let sourcePath = try ToolchainProbe.fixturePath("java_mt/MultiThreadApp.java")
        try TargetProcessLauncher.compileJava(javac: javaTools.javac, sourcePath: sourcePath, outputDirectory: workspace.path)
        let innerLine = try ToolchainProbe.findMarkerLine("BP_INNER_CALC", inFile: sourcePath)
        let outerStoreLine = try ToolchainProbe.findMarkerLine("BP_OUTER_STORE", inFile: sourcePath)

        let target = try TargetProcessLauncher.launchJDWPTarget(
            java: javaTools.java,
            classpath: workspace.path,
            mainClass: "MultiThreadApp"
        )
        defer { target.stop() }

        let backend = JDWPBackend()
        let collector = EventCollector(backend: backend)

        do {
            try await BackendContractSuite.runWithFailureLog(collector: collector, name: "jdwp-stepout") {
                _ = try await backend.connect(config: TargetConnectionConfig(
                    backendID: "jdwp",
                    transport: .remoteTCP,
                    host: "127.0.0.1",
                    port: target.port,
                    architecture: .jvm
                ))
                await collector.clearPendingStops()

                // 1. Hit innerCalc, then stepOut back into outerCalc
                let innerBP = try await backend.addBreakpoint(BreakpointSpec(location: "MultiThreadApp.java:\(innerLine)"))
                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 12.0)
                let innerFrames = try await backend.fetchStackFrames(threadID: nil, range: 0..<8)
                XCTAssertEqual(innerFrames.first?.functionName, "MultiThreadApp.innerCalc")

                await collector.clearPendingStops()
                try await backend.stepOut()
                _ = try await collector.awaitStopped(timeoutSeconds: 12.0)
                let outerFrames = try await backend.fetchStackFrames(threadID: nil, range: 0..<8)
                XCTAssertEqual(outerFrames.first?.functionName, "MultiThreadApp.outerCalc")

                // 2. Disassemble outerCalc and runToAddress on the BP_OUTER_STORE line bytecode
                let outerPC = try XCTUnwrap(outerFrames.first?.address)
                let payload = try await backend.disassembleRaw(
                    range: .aroundAddress(outerPC, bytesBefore: 0, bytesAfter: 64),
                    mode: .assemblyOnly,
                    syntax: .intel
                )
                guard case .bytecode(let scopeID, let methodName, let sourceFile, let rawBytes, let lineByBCI) = payload else {
                    return XCTFail("Expected .bytecode payload from JDWPBackend")
                }
                let decoded = JVMBytecodeDecoder.decode(
                    bytes: rawBytes,
                    scopeID: scopeID,
                    methodName: methodName,
                    sourceFile: sourceFile,
                    lineByBCI: lineByBCI
                )
                let storeAddr = try XCTUnwrap(
                    decoded.first(where: {
                        $0.sourceLine == outerStoreLine && $0.address.rawValue > outerPC.rawValue
                    })?.address,
                    "Missing bytecode instruction for BP_OUTER_STORE line \(outerStoreLine)"
                )

                await collector.clearPendingStops()
                try await backend.runToAddress(storeAddr)
                let runToStop = try await collector.awaitStopped(timeoutSeconds: 12.0)
                XCTAssertEqual(runToStop.address, storeAddr)

                // 3. Remove breakpoints, continue into spin window, interrupt() while running, then finish cleanly
                try await backend.removeBreakpoint(id: innerBP.id)
                await collector.clearPendingStops()
                try await backend.continueExecution()
                try await Task.sleep(nanoseconds: 250_000_000)

                try await backend.interrupt()
                let pauseStop = try await collector.awaitStopped(reason: .paused, timeoutSeconds: 10.0)
                XCTAssertEqual(pauseStop.reason, .paused)

                let pausedThreads = try await backend.fetchThreads()
                XCTAssertFalse(pausedThreads.isEmpty)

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

    func testJDWPAllClassesPopulatesSourceFiles() async throws {
        guard let javaTools = ToolchainProbe.workingJavaTools() else {
            throw XCTSkip("JDK (javac/java) not available in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "jdwp-allclasses")
        let sourcePath = try ToolchainProbe.fixturePath("java_sort/QuickSort.java")
        try TargetProcessLauncher.compileJava(javac: javaTools.javac, sourcePath: sourcePath, outputDirectory: workspace.path)
        let partitionLine = try ToolchainProbe.findMarkerLine("BP_PARTITION", inFile: sourcePath)

        let target = try TargetProcessLauncher.launchJDWPTarget(
            java: javaTools.java,
            classpath: workspace.path,
            mainClass: "QuickSort"
        )
        defer { target.stop() }

        let backend = JDWPBackend()
        let collector = EventCollector(backend: backend)

        do {
            try await BackendContractSuite.runWithFailureLog(collector: collector, name: "jdwp-allclasses") {
                _ = try await backend.connect(config: TargetConnectionConfig(
                    backendID: "jdwp",
                    transport: .remoteTCP,
                    host: "127.0.0.1",
                    port: target.port,
                    architecture: .jvm
                ))
                await collector.clearPendingStops()

                // At VM_START, QuickSort is not yet loaded; after breakpoint hit, AllClasses must populate QuickSort.java
                _ = try await backend.addBreakpoint(BreakpointSpec(location: "QuickSort.java:\(partitionLine)"))
                try await backend.continueExecution()
                _ = try await collector.awaitStopped(reason: .breakpointHit, timeoutSeconds: 12.0)

                let files = try await backend.fetchSourceFiles()
                XCTAssertTrue(
                    files.contains("QuickSort.java"),
                    "Expected VirtualMachine.AllClasses -> fetchSourceFiles() to contain QuickSort.java, got: \(files)"
                )

                let classesConsole = try await backend.executeConsoleCommand("classes QuickSort")
                XCTAssertTrue(
                    classesConsole.contains("QuickSort.java"),
                    "Expected `classes QuickSort` console command to list QuickSort.java, got: \(classesConsole)"
                )

                try await backend.disconnect(killTarget: true)
                await collector.stop()
            }
        } catch {
            await collector.stop()
            try? await backend.disconnect(killTarget: true)
            throw error
        }
    }

    @MainActor
    func testJDWPDebugStorePopulatesSourceFilesFromAllClasses() async throws {
        guard let javaTools = ToolchainProbe.workingJavaTools() else {
            throw XCTSkip("JDK (javac/java) not available in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "jdwp-store-files")
        let sourcePath = try ToolchainProbe.fixturePath("java_sort/QuickSort.java")
        try TargetProcessLauncher.compileJava(javac: javaTools.javac, sourcePath: sourcePath, outputDirectory: workspace.path)
        let partitionLine = try ToolchainProbe.findMarkerLine("BP_PARTITION", inFile: sourcePath)

        let target = try TargetProcessLauncher.launchJDWPTarget(
            java: javaTools.java,
            classpath: workspace.path,
            mainClass: "QuickSort"
        )
        defer { target.stop() }

        let registry = DriverRegistry()
        registry.register(JDWPBackend.descriptor)
        let store = DebugStore(registry: registry)
        store.sourceSearchRoots = []

        await store.connect(config: TargetConnectionConfig(
            backendID: "jdwp",
            transport: .remoteTCP,
            host: "127.0.0.1",
            port: target.port,
            architecture: .jvm
        ))
        XCTAssertTrue(store.status.isConnected)

        store.sourceSearchRoots = []
        store.addBreakpoint(BreakpointSpec(location: "QuickSort.java:\(partitionLine)"))
        try? await Task.sleep(nanoseconds: 150_000_000)
        store.continueExecution()

        let deadline = Date().addingTimeInterval(10.0)
        while Date() < deadline {
            if case .paused(let stop) = store.status, stop.reason == .breakpointHit,
               store.availableSourceFiles.contains("QuickSort.java") {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        await store.refreshAvailableSourceFiles()
        XCTAssertTrue(
            store.availableSourceFiles.contains("QuickSort.java"),
            "DebugStore.availableSourceFiles did not populate QuickSort.java from VirtualMachine.AllClasses: \(store.availableSourceFiles)"
        )

        await store.disconnect(killTarget: true)
    }

    @MainActor
    func testJDWPPackagedMultiClassAllClassesFallbackAndDebugStoreBrowser() async throws {
        guard let javaTools = ToolchainProbe.workingJavaTools() else {
            throw XCTSkip("JDK (javac/java) not available in environment")
        }

        let workspace = try TemporaryWorkspace(prefix: "jdwp-multifile")
        let fm = FileManager.default
        let vendorSrcDir = (workspace.path as NSString).appendingPathComponent("vendor-src")
        let srcDir = (workspace.path as NSString).appendingPathComponent("src")
        let classesDir = (workspace.path as NSString).appendingPathComponent("classes")

        let vendorPkgDir = (vendorSrcDir as NSString).appendingPathComponent("com/vendor/lib")
        let extraPkgDir = (srcDir as NSString).appendingPathComponent("com/acme/extra")
        let appPkgDir = (srcDir as NSString).appendingPathComponent("com/acme/app")
        try fm.createDirectory(atPath: vendorPkgDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: extraPkgDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: appPkgDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: classesDir, withIntermediateDirectories: true)

        let vendorFile = (vendorPkgDir as NSString).appendingPathComponent("VendorLib.java")
        try """
        package com.vendor.lib;

        public class VendorLib {
            public static int compute(int x) {
                return x * 2 + 1;
            }
        }
        """.write(toFile: vendorFile, atomically: true, encoding: .utf8)

        // Compile VendorLib without debug attributes (-g:none) so ReferenceType.SourceFile
        // fails with ABSENT_INFORMATION and exercises inferredSourcePath fallback.
        let vendorCompile = try ToolchainProbe.runSync(
            executable: javaTools.javac,
            arguments: ["-g:none", "-d", classesDir, vendorFile],
            timeoutSeconds: 30.0
        )
        XCTAssertEqual(vendorCompile.exitCode, 0, "Vendor javac failed: \(vendorCompile.stderr)")

        var appFiles: [String] = []
        var callSumTerms: [String] = []
        for idx in 0..<35 {
            let className = String(format: "Extra%02d", idx)
            let path = (extraPkgDir as NSString).appendingPathComponent("\(className).java")
            try """
            package com.acme.extra;

            public class \(className) {
                public static int val() { return \(idx); }
            }
            """.write(toFile: path, atomically: true, encoding: .utf8)
            appFiles.append(path)
            callSumTerms.append("\(className).val()")
        }

        let mainFile = (appPkgDir as NSString).appendingPathComponent("DemoMain.java")
        try """
        package com.acme.app;

        import com.vendor.lib.VendorLib;
        import com.acme.extra.*;

        public class DemoMain {
            public static int onReady(int total) {
                return total;
            }

            public static void main(String[] args) {
                int sum = VendorLib.compute(10);
                sum += \(callSumTerms.joined(separator: " + "));
                System.out.println(onReady(sum));
            }
        }
        """.write(toFile: mainFile, atomically: true, encoding: .utf8)
        appFiles.append(mainFile)

        let appCompile = try ToolchainProbe.runSync(
            executable: javaTools.javac,
            arguments: ["-g", "-cp", classesDir, "-d", classesDir] + appFiles,
            timeoutSeconds: 30.0
        )
        XCTAssertEqual(appCompile.exitCode, 0, "App javac failed: \(appCompile.stderr)")

        let placeholderFile = (workspace.path as NSString).appendingPathComponent("Placeholder.java")
        try "class Placeholder {}\n".write(toFile: placeholderFile, atomically: true, encoding: .utf8)

        let target = try TargetProcessLauncher.launchJDWPTarget(
            java: javaTools.java,
            classpath: classesDir,
            mainClass: "com.acme.app.DemoMain"
        )
        defer { target.stop() }

        let registry = DriverRegistry()
        registry.register(JDWPBackend.descriptor)
        let store = DebugStore(registry: registry)
        store.sourceSearchRoots = []

        await store.connect(config: TargetConnectionConfig(
            backendID: "jdwp",
            transport: .remoteTCP,
            host: "127.0.0.1",
            port: target.port,
            architecture: .jvm
        ))
        XCTAssertTrue(store.status.isConnected)

        // Open a user tab so availableSourceFiles is non-empty (count == openSourceTabs.count)
        // before user classes have loaded; JVM stop refresh must still query AllClasses.
        store.openSourceFile(path: placeholderFile)
        try? await Task.sleep(nanoseconds: 150_000_000)

        store.sourceSearchRoots = []
        store.addBreakpoint(BreakpointSpec(location: "DemoMain.java:8"))
        try? await Task.sleep(nanoseconds: 150_000_000)
        store.continueExecution()

        let deadline = Date().addingTimeInterval(15.0)
        while Date() < deadline {
            if case .paused(let stop) = store.status, stop.reason == .breakpointHit,
               !store.isRefreshingSourceFiles,
               store.availableSourceFiles.contains("com/acme/app/DemoMain.java") {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertNil(store.sourceFilesError)
        XCTAssertFalse(store.isRefreshingSourceFiles)
        XCTAssertTrue(
            store.availableSourceFiles.contains("com/acme/app/DemoMain.java"),
            "Expected com/acme/app/DemoMain.java in availableSourceFiles, got: \(store.availableSourceFiles)"
        )
        XCTAssertTrue(
            store.availableSourceFiles.contains("com/vendor/lib/VendorLib.java"),
            "Expected -g:none VendorLib fallback com/vendor/lib/VendorLib.java in availableSourceFiles, got: \(store.availableSourceFiles)"
        )
        XCTAssertTrue(
            store.availableSourceFiles.contains("com/acme/extra/Extra00.java"),
            "Expected Extra00.java in availableSourceFiles, got: \(store.availableSourceFiles)"
        )
        XCTAssertTrue(
            store.availableSourceFiles.contains("com/acme/extra/Extra34.java"),
            "Expected Extra34.java beyond SourceFile RPC cap in availableSourceFiles, got: \(store.availableSourceFiles)"
        )
        XCTAssertFalse(store.availableSourceFiles.contains("java/lang/Object.java"))

        store.addSourceSearchRoot(srcDir)
        let rootDeadline = Date().addingTimeInterval(3.0)
        while Date() < rootDeadline {
            if !store.isRefreshingSourceFiles && store.availableSourceFiles.contains(mainFile) {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(
            store.availableSourceFiles.contains(mainFile),
            "Expected addSourceSearchRoot(\(srcDir)) to add \(mainFile), got: \(store.availableSourceFiles)"
        )
        XCTAssertFalse(store.isRefreshingSourceFiles)

        await store.disconnect(killTarget: true)
    }
}
