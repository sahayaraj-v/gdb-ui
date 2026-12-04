import Foundation
import DebuggerCore

/// Deterministic in-memory DebuggerDriver for instant UI ergonomics iteration and unit tests.
public actor MockBackend: DebuggerDriver {
    public nonisolated let id: String = "mock"
    public nonisolated let displayName: String = "Mock Kernel Debugger (Built-In)"

    public nonisolated let profile: AdapterDriverProfile = AdapterDriverProfile(
        id: "mock",
        displayName: "Mock Kernel Debugger",
        subtitle: "Built-in QEMU AArch64 & x86-64 kernel fixtures (instant UI sandbox)",
        iconSystemName: "cpu",
        supportsTestConnection: true,
        defaultTransport: .mockFixture,
        supportedTransports: [
            TransportPreset(transport: .mockFixture, label: "Built-In Kernel Fixture")
        ],
        fields: [
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.fixtureID,
                label: "Kernel Fixture",
                kind: .picker,
                section: "Simulation Preset",
                defaultValue: .string("aarch64-kernel-boot"),
                options: [
                    ConfigFieldOption(value: "aarch64-kernel-boot", label: "QEMU AArch64 Kernel (MMU Page Table Setup)"),
                    ConfigFieldOption(value: "x86_64-kernel-paging", label: "QEMU x86-64 Kernel (Page Fault Handler)")
                ]
            ),
            ConfigFieldDescriptor(
                id: AdapterDriverProfile.FieldKey.architecture,
                label: "Target Architecture",
                kind: .picker,
                section: "Simulation Preset",
                defaultValue: .string(TargetArchitecture.aarch64.rawValue),
                options: [
                    ConfigFieldOption(value: TargetArchitecture.aarch64.rawValue, label: TargetArchitecture.aarch64.displayName),
                    ConfigFieldOption(value: TargetArchitecture.x86_64.rawValue, label: TargetArchitecture.x86_64.displayName)
                ]
            )
        ]
    )

    public nonisolated let capabilities: DriverCapabilities = DriverCapabilities(
        supportsStepInstruction: true,
        supportsReadMemory: true,
        supportsWriteMemory: true,
        supportsPhysicalMemory: true,
        supportsHardwareBreakpoints: true,
        supportsWatchpoints: true,
        supportsNativeConditions: false,
        supportsNativeHitCount: false,
        supportsDisassembly: true,
        supportsRegisters: true,
        supportsReverseExecution: true,
        supportsLiveEvaluation: true,
        supportsRuntimeReset: true,
        supportsDynamicArchitectureSwitch: true,
        supportsSymbolRelocation: true,
        supportsSetNextStatement: true,
        supportsClassPrepareEvents: false,
        prefersSourceFilesBrowser: false,
        usesBytecodeAddressing: false,
        supportsBreakpointLocations: true,
        breakpointModel: .imperative,
        defaultDisassemblySyntax: .intel,
        consolePrompt: "(gdb)",
        consoleTitle: "Mock Kernel Console",
        secondaryConsole: SecondaryConsoleSpec(
            id: "monitor",
            title: "QEMU Monitor",
            prompt: "(qemu)",
            placeholder: "Enter QEMU monitor command…",
            quickCommands: ["info mem", "info registers", "system_reset"]
        ),
        customActions: [
            CustomActionDescriptor(
                id: "qemu-info-mem",
                title: "QEMU Monitor: info mem",
                subtitle: "Dump live MMU page table mappings",
                iconSystemName: "memorychip",
                command: "info mem"
            ),
            CustomActionDescriptor(
                id: "qemu-system-reset",
                title: "QEMU Monitor: system_reset",
                subtitle: "Reset QEMU virtual machine",
                iconSystemName: "arrow.counterclockwise",
                command: "system_reset"
            )
        ]
    )

    public nonisolated let events: AsyncStream<DriverEvent>
    private let eventContinuation: AsyncStream<DriverEvent>.Continuation

    private var fixture: MockFixture = MockKernelFixtures.aarch64KernelBoot
    private var pcIndex: Int = 4
    private var loopIteration: UInt64 = 0
    private var registers: [RegisterValue] = []
    private var memory: [UInt64: UInt8] = [:]
    private var breakpoints: [Breakpoint] = []
    private var nextBPID: Int = 1
    private var currentThreadID: String = "1"
    private var watches: [VariableNode] = []

    public static var descriptor: DriverDescriptor {
        let sample = MockBackend()
        return DriverDescriptor(
            profile: sample.profile,
            capabilities: sample.capabilities
        ) {
            MockBackend()
        }
    }

    public init() {
        var cont: AsyncStream<DriverEvent>.Continuation!
        self.events = AsyncStream<DriverEvent> { continuation in
            cont = continuation
        }
        self.eventContinuation = cont
    }

    public func testConnection(config: TargetConnectionConfig) async -> ConnectionTestResult {
        let selected = MockKernelFixtures.fixture(id: config.fixtureID)
        return ConnectionTestResult(
            success: true,
            summary: "Mock backend ready (\(selected.title))",
            checks: [
                ConnectionTestCheck(label: "Mock Driver", passed: true, detail: "In-process deterministic sandbox"),
                ConnectionTestCheck(label: "Fixture", passed: true, detail: "\(selected.title) · \(selected.architecture.displayName) (\(selected.instructions.count) instructions)")
            ]
        )
    }

    public func connect(config: TargetConnectionConfig) async throws -> SessionInfo {
        fixture = MockKernelFixtures.fixture(id: config.fixtureID)
        registers = fixture.initialRegisters
        pcIndex = min(4, max(0, fixture.instructions.count - 1))
        loopIteration = 0
        currentThreadID = "1"
        seedMemory()

        let pc = currentInstruction.address
        updateRegisterValue(name: fixture.architecture.programCounterRegister, value: pc.rawValue)

        let bp = Breakpoint(
            id: "\(nextBPID)",
            kind: .hardware,
            address: pc,
            location: currentInstruction.sourceLine.map { SourceLocation(file: fixture.sourcePath, line: $0) },
            symbol: currentInstruction.functionName,
            originalLocation: currentInstruction.functionName ?? pc.shortHex,
            enabled: true,
            hitCount: 1
        )
        nextBPID += 1
        breakpoints = [bp]

        let info = SessionInfo(
            backendID: id,
            targetTitle: fixture.title,
            architecture: fixture.architecture,
            initialPC: pc,
            isRemote: true,
            consolePrompt: "(gdb)",
            consoleTitle: "Mock Kernel Console"
        )
        eventContinuation.yield(.consoleOutput(.debugger, "Connected to \(fixture.title)\n"))
        eventContinuation.yield(.consoleOutput(.debugger, "Symbols loaded from \(fixture.sourcePath) (DWARF v5)\n"))
        emitStop(reason: .breakpointHit, bpID: bp.id)
        return info
    }

    public func disconnect(killTarget: Bool) async throws {
        eventContinuation.yield(.disconnected(reason: "Mock session disconnected"))
    }

    public func loadSymbols(path: String, textOffset: Address?) async throws {
        let name = (path as NSString).lastPathComponent
        eventContinuation.yield(.modulesChanged([SymbolModule(name: name, path: path, baseAddress: textOffset, hasDebugSymbols: true)]))
        eventContinuation.yield(.consoleOutput(.debugger, "Loaded symbol table: \(path)\n"))
    }

    public func setArchitecture(_ arch: TargetArchitecture) async throws {
        let targetFixture = (arch == .x86_64 || arch == .x86_32 || arch == .x86_16) ? "x86_64-kernel-paging" : "aarch64-kernel-boot"
        fixture = MockKernelFixtures.fixture(id: targetFixture)
        registers = fixture.initialRegisters
        pcIndex = min(4, max(0, fixture.instructions.count - 1))
        seedMemory()
        emitStop(reason: .paused)
    }

    public func continueExecution() async throws {
        eventContinuation.yield(.running)
        try? await Task.sleep(nanoseconds: 60_000_000)
        // Advance until hitting an enabled breakpoint or stepping a few instructions
        for _ in 0..<4 {
            advanceOneInstruction()
            if let hit = breakpoints.first(where: { $0.enabled && $0.address == currentInstruction.address }) {
                if let idx = breakpoints.firstIndex(where: { $0.id == hit.id }) {
                    breakpoints[idx].hitCount += 1
                    eventContinuation.yield(.breakpointUpdated(DriverBreakpointUpdate(id: hit.id, isResolved: true, hitCount: breakpoints[idx].hitCount)))
                }
                emitStop(reason: .breakpointHit, bpID: hit.id)
                return
            }
        }
        emitStop(reason: .endSteppingRange)
    }

    public func interrupt() async throws {
        emitStop(reason: .paused)
    }

    public func stepOver(granularity: StepGranularity) async throws {
        let startLine = currentInstruction.sourceLine
        if granularity == .instruction {
            advanceOneInstruction()
        } else {
            repeat {
                advanceOneInstruction()
            } while currentInstruction.sourceLine == startLine && pcIndex < fixture.instructions.count - 1
        }
        emitStop(reason: .endSteppingRange)
    }

    public func stepInto(granularity: StepGranularity) async throws {
        try await stepOver(granularity: granularity)
    }

    public func stepOut() async throws {
        pcIndex = max(0, fixture.instructions.count - 1)
        updateRegisterValue(name: fixture.architecture.programCounterRegister, value: currentInstruction.address.rawValue)
        emitStop(reason: .functionFinished)
    }

    public func runToAddress(_ address: Address) async throws {
        if let idx = fixture.instructions.firstIndex(where: { $0.address == address }) {
            pcIndex = idx
            updateRegisterValue(name: fixture.architecture.programCounterRegister, value: currentInstruction.address.rawValue)
        }
        emitStop(reason: .endSteppingRange)
    }

    public func setProgramCounter(_ address: Address) async throws {
        if let idx = fixture.instructions.firstIndex(where: { $0.address == address }) {
            pcIndex = idx
        }
        updateRegisterValue(name: fixture.architecture.programCounterRegister, value: address.rawValue)
        emitStop(reason: .paused)
    }

    public func addBreakpoint(_ spec: BreakpointSpec) async throws -> Breakpoint {
        var resolvedAddr: Address? = nil
        var resolvedLoc: SourceLocation? = nil

        if spec.location.hasPrefix("*0x"), let addr = Address(hexString: String(spec.location.dropFirst())) {
            resolvedAddr = addr
            if let ins = fixture.instructions.first(where: { $0.address == addr }), let line = ins.sourceLine {
                resolvedLoc = SourceLocation(file: fixture.sourcePath, line: line)
            }
        } else if let colon = spec.location.lastIndex(of: ":"),
                  let line = Int(spec.location[spec.location.index(after: colon)...]) {
            let file = String(spec.location[..<colon])
            resolvedLoc = SourceLocation(file: file, line: line)
            resolvedAddr = fixture.instructions.first(where: { $0.sourceLine == line })?.address
        }

        let bp = Breakpoint(
            id: "\(nextBPID)",
            kind: spec.kind,
            address: resolvedAddr,
            location: resolvedLoc,
            symbol: fixture.instructions.first(where: { $0.address == resolvedAddr })?.functionName,
            originalLocation: spec.location,
            enabled: true,
            condition: spec.condition,
            hitCount: 0,
            logMessage: spec.logMessage
        )
        nextBPID += 1
        breakpoints.append(bp)
        return bp
    }

    public func removeBreakpoint(id: String) async throws {
        breakpoints.removeAll { $0.id == id }
    }

    public func setBreakpointEnabled(id: String, enabled: Bool) async throws {
        if let idx = breakpoints.firstIndex(where: { $0.id == id }) {
            breakpoints[idx].enabled = enabled
        }
    }

    public func setBreakpointCondition(id: String, condition: String?) async throws {
        if let idx = breakpoints.firstIndex(where: { $0.id == id }) {
            breakpoints[idx].condition = condition
        }
    }

    public func listBreakpoints() async throws -> [Breakpoint] {
        breakpoints
    }

    public func fetchThreads() async throws -> [ThreadInfo] {
        [
            ThreadInfo(
                id: "1",
                name: "CPU 0 (BSP)",
                targetID: "Thread 1 (CPU#0)",
                state: "stopped",
                core: "0",
                pc: currentInstruction.address,
                functionName: currentInstruction.functionName,
                isCurrent: currentThreadID == "1"
            ),
            ThreadInfo(
                id: "2",
                name: "CPU 1 (AP — WFI Idle)",
                targetID: "Thread 2 (CPU#1)",
                state: "stopped",
                core: "1",
                pc: Address(fixture.instructions[0].address.rawValue &- 0x200),
                functionName: "secondary_cpu_idle",
                isCurrent: currentThreadID == "2"
            )
        ]
    }

    public func selectThread(id: String) async throws {
        currentThreadID = id
        emitStop(reason: .paused)
    }

    public func fetchStackFrames(threadID: String?, range: Range<Int>) async throws -> [StackFrame] {
        let cur = currentInstruction
        let frames: [StackFrame] = [
            StackFrame(
                level: 0,
                address: cur.address,
                functionName: cur.functionName ?? "mmu_map_range",
                location: cur.sourceLine.map { SourceLocation(file: fixture.sourcePath, line: $0) },
                architecture: fixture.architecture
            ),
            StackFrame(
                level: 1,
                address: Address(cur.address.rawValue &- 0x13c8),
                functionName: "kmain",
                location: SourceLocation(file: "kernel/main.c", line: 64),
                architecture: fixture.architecture
            ),
            StackFrame(
                level: 2,
                address: Address(cur.address.rawValue &- 0x2000),
                functionName: "_start",
                location: SourceLocation(file: "kernel/boot.S", line: 28),
                architecture: fixture.architecture
            )
        ]
        return Array(frames.prefix(range.upperBound))
    }

    public func fetchRegisters(threadID: String?, frameIndex: Int) async throws -> [RegisterValue] {
        registers
    }

    public func writeRegister(name: String, hexValue: String) async throws {
        if let addr = Address(hexString: hexValue) {
            updateRegisterValue(name: name, value: addr.rawValue)
            eventContinuation.yield(.consoleOutput(.debugger, "Set $\(name) = \(addr.shortHex)\n"))
        }
    }

    public func disassembleRaw(
        range: DisassemblyRange,
        mode: DisassemblyMode,
        syntax: DisassemblySyntax
    ) async throws -> DriverDisassemblyPayload {
        .native(fixture.instructions)
    }

    public func fetchVirtualSource(path: String) async -> String? {
        if path == fixture.sourcePath {
            return fixture.sourceCode
        }
        return nil
    }

    public func listSourceEntries() async throws -> [SourceFileEntry] {
        [SourceFileEntry(
            id: fixture.sourcePath,
            fileName: URL(fileURLWithPath: fixture.sourcePath).lastPathComponent,
            displayPath: fixture.sourcePath,
            origin: .driverCache,
            isResolvedOnDisk: false
        )]
    }

    public func readMemory(address: Address, count: Int, space: MemorySpace) async throws -> MemoryChunk {
        var data = Data(capacity: count)
        let baseOffset: UInt64 = (space == .physical) ? 0x10 : 0
        for i in 0..<count {
            let addr = address.rawValue &+ UInt64(i)
            if let stored = memory[addr] {
                data.append(stored)
            } else {
                let deterministic = UInt8((addr &+ baseOffset) & 0xFF)
                data.append(deterministic)
            }
        }
        return MemoryChunk(address: address, space: space, bytes: data)
    }

    public func writeMemory(address: Address, bytes: Data) async throws {
        for (idx, b) in bytes.enumerated() {
            memory[address.rawValue &+ UInt64(idx)] = b
        }
    }

    public func fetchMemoryRegions() async throws -> [MemoryRegion] {
        fixture.regions
    }

    public func fetchLocals(threadID: String?, frameIndex: Int) async throws -> [VariableNode] {
        if fixture.architecture == .aarch64 {
            let phys = 0x4010_0000 &+ (loopIteration * 0x1000)
            let pte = phys | 0x403
            return [
                VariableNode(id: "loc_l3", name: "l3_table", typeName: "uint64_t *", value: "0xffff800000208000", childCount: 4, children: [
                    VariableNode(id: "loc_l3_0", name: "[0]", typeName: "uint64_t", value: "0x40100403"),
                    VariableNode(id: "loc_l3_1", name: "[1]", typeName: "uint64_t", value: String(format: "0x%llx", pte))
                ]),
                VariableNode(id: "loc_phys_base", name: "phys_base", typeName: "uint64_t", value: "0x40100000"),
                VariableNode(id: "loc_count", name: "page_count", typeName: "uint64_t", value: "4"),
                VariableNode(id: "loc_idx", name: "idx", typeName: "uint64_t", value: "\(loopIteration)"),
                VariableNode(id: "loc_phys", name: "phys", typeName: "uint64_t", value: String(format: "0x%llx", phys)),
                VariableNode(id: "loc_flags", name: "flags", typeName: "uint64_t", value: "0x403 (VALID|TABLE|AF)")
            ]
        } else {
            return [
                VariableNode(id: "loc_fa", name: "fault_addr", typeName: "uint64_t", value: "0xffffffff80345000"),
                VariableNode(id: "loc_ec", name: "err_code", typeName: "uint64_t", value: "0x2 (Write, Not-Present)"),
                VariableNode(id: "loc_pte", name: "pte_idx", typeName: "uint64_t", value: "0x145")
            ]
        }
    }

    public func createWatch(expression: String, threadID: String?, frameIndex: Int) async throws -> VariableNode? {
        let eval = try await evaluateExpression(expression, threadID: threadID, frameIndex: frameIndex)
        let node = VariableNode(id: "watch_\(watches.count + 1)", name: expression, expression: expression, typeName: eval.typeName ?? "uint64_t", value: eval.value)
        watches.append(node)
        return node
    }

    public func expandVariable(id: String) async throws -> [VariableNode] {
        let locals = try await fetchLocals(threadID: currentThreadID, frameIndex: 0)
        return locals.first(where: { $0.id == id })?.children ?? []
    }

    public func releaseVariableHandles(_ ids: [String]) async {
        let idSet = Set(ids)
        watches.removeAll { idSet.contains($0.id) }
    }

    public func evaluateExpression(_ expr: String, threadID: String?, frameIndex: Int) async throws -> EvalResult {
        let clean = expr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stripped = clean.hasPrefix("$") ? String(clean.dropFirst()) : clean
        if let reg = registers.first(where: { $0.name.lowercased() == stripped }) {
            return EvalResult(expression: expr, value: reg.rawHex, typeName: "register")
        }
        let locals = try await fetchLocals(threadID: currentThreadID, frameIndex: frameIndex)
        if let loc = locals.first(where: { $0.name.lowercased() == clean }) {
            return EvalResult(expression: expr, value: loc.value, typeName: loc.typeName)
        }
        throw BackendError.commandFailed(command: "evaluate", message: "No symbol \"\(expr)\" in current context.")
    }

    public func executeConsoleCommand(_ command: String) async throws -> String {
        let out = "(gdb) \(command)\n[mock] Executed: \(command)\n"
        eventContinuation.yield(.consoleOutput(.debugger, out))
        return out
    }

    public func executeSecondaryCommand(_ command: String) async throws -> String {
        let lower = command.trimmingCharacters(in: .whitespaces).lowercased()
        let out: String
        if lower.contains("info mem") {
            out = """
            ffff800000100000-ffff800000120000 0000000000020000 r-x  (phys 40100000)
            ffff8000001f0000-ffff800000200000 0000000000010000 rw-  (phys 401f0000)
            ffff800000208000-ffff800000210000 0000000000008000 rw-  (phys 40208000)
            """
        } else if lower.contains("system_reset") {
            pcIndex = 0
            loopIteration = 0
            registers = fixture.initialRegisters
            out = "[QEMU Monitor] System reset complete. PC reset to entry.\n"
            emitStop(reason: .paused)
        } else {
            out = "[QEMU Monitor] \(command): OK\n"
        }
        eventContinuation.yield(.consoleOutput(.monitor, out + "\n"))
        return out
    }

    // MARK: - Private Stepping Simulation

    private var currentInstruction: DisassemblyInstruction {
        fixture.instructions[max(0, min(pcIndex, fixture.instructions.count - 1))]
    }

    private func advanceOneInstruction() {
        let ins = currentInstruction

        // Simulate realistic loop & memory write on AArch64 fixture
        if fixture.architecture == .aarch64 {
            if ins.mnemonic == "str" {
                let addr = fixture.initialMemoryBase.rawValue &+ (loopIteration * 8)
                let pte = (0x4010_0000 &+ loopIteration * 0x1000) | 0x403
                writeUInt64LE(pte, at: addr)
            } else if ins.mnemonic == "add", ins.operands.hasPrefix("x3, x3") {
                loopIteration += 1
                updateRegisterValue(name: "x3", value: loopIteration)
                let phys = 0x4010_0000 &+ loopIteration * 0x1000
                updateRegisterValue(name: "x5", value: phys)
                updateRegisterValue(name: "x6", value: phys | 0x403)
            } else if ins.mnemonic == "cmp" {
                // Set CPSR Z/C flags based on idx vs page_count (4)
                let cpsr: UInt64 = (loopIteration >= 4) ? 0x6000_03c5 : 0x8000_03c5
                updateRegisterValue(name: "cpsr", value: cpsr)
            } else if ins.mnemonic == "b.lo", loopIteration < 4 {
                pcIndex = 6 // jump back to loop body!
                updateRegisterValue(name: "pc", value: currentInstruction.address.rawValue)
                return
            }
        } else {
            // x86_64 simulation
            if ins.mnemonic == "cmp" {
                updateRegisterValue(name: "eflags", value: 0x0000_0206) // CF=0, ZF=0 (not below)
            } else if ins.mnemonic == "test" {
                updateRegisterValue(name: "eflags", value: 0x0000_0246) // ZF=1 (not present)
            } else if ins.mnemonic == "shr" {
                updateRegisterValue(name: "rax", value: 0xffffffff80345)
            } else if ins.mnemonic == "and", ins.operands.contains("0x1ff") {
                updateRegisterValue(name: "rax", value: 0x145)
            }
        }

        pcIndex = (pcIndex + 1) % fixture.instructions.count
        if pcIndex == 0 {
            loopIteration = 0
            updateRegisterValue(name: "x3", value: 0)
        }
        updateRegisterValue(name: fixture.architecture.programCounterRegister, value: currentInstruction.address.rawValue)
    }

    private func updateRegisterValue(name: String, value: UInt64) {
        if let idx = registers.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) {
            let old = registers[idx]
            registers[idx] = RegisterValue(
                number: old.number,
                name: old.name,
                rawHex: Address(value).formattedHex(width: fixture.architecture.hexAddressWidth),
                numericValue: value,
                group: old.group,
                annotation: old.annotation
            )
        }
    }

    private func seedMemory() {
        memory.removeAll()
        // Populate L3 page table / stack with realistic 64-bit entries + an ASCII kernel banner
        writeUInt64LE(0x0000_0000_4010_0403, at: fixture.initialMemoryBase.rawValue)
        writeUInt64LE(0x0000_0000_4010_1403, at: fixture.initialMemoryBase.rawValue &+ 8)
        let banner = Array("KERNEL_MMU_OK\0\0\0".utf8)
        for (i, b) in banner.enumerated() {
            memory[fixture.initialMemoryBase.rawValue &+ 32 &+ UInt64(i)] = b
        }
        // Populate kernel stack with saved FP/LR return address
        writeUInt64LE(fixture.initialStackPointer.rawValue &+ 0x20, at: fixture.initialStackPointer.rawValue)
        writeUInt64LE(fixture.instructions[0].address.rawValue &- 0x13c8, at: fixture.initialStackPointer.rawValue &+ 8)
    }

    private func writeUInt64LE(_ val: UInt64, at addr: UInt64) {
        var v = val.littleEndian
        withUnsafeBytes(of: &v) { raw in
            for i in 0..<8 {
                memory[addr &+ UInt64(i)] = raw[i]
            }
        }
    }

    private func emitStop(reason: StopReason, bpID: String? = nil) {
        let ins = currentInstruction
        let loc = ins.sourceLine.map { SourceLocation(file: fixture.sourcePath, line: $0) }
        eventContinuation.yield(.stopped(StopInfo(
            reason: reason,
            address: ins.address,
            threadID: currentThreadID,
            location: loc,
            functionName: ins.functionName,
            breakpointID: bpID
        )))
    }
}
