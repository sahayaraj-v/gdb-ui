import SwiftUI
import Observation
import DebuggerCore

// MARK: - Registers & Clickable Flags Panel

public struct RegistersPanel: View {
    @Bindable var store: DebugStore
    @State private var selectedGroup: RegisterGroup? = nil
    @State private var editingRegister: RegisterValue?
    @State private var editHexInput: String = ""

    public init(store: DebugStore) {
        self.store = store
    }

    private var filteredRegisters: [RegisterValue] {
        guard let group = selectedGroup else { return store.registers }
        return store.registers.filter { $0.group == group }
    }

    private var primaryFlagRegister: RegisterValue? {
        store.registers.first { $0.group == .flags }
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Filter bar
            HStack(spacing: 6) {
                Text("Registers")
                    .font(.headline)
                Spacer()
                Picker("", selection: $selectedGroup) {
                    Text("All").tag(RegisterGroup?.none)
                    Text("GPR").tag(RegisterGroup?.some(.general))
                    Text("Sys").tag(RegisterGroup?.some(.system))
                    Text("Flags").tag(RegisterGroup?.some(.flags))
                    Text("SIMD").tag(RegisterGroup?.some(.simd))
                    Text("Seg").tag(RegisterGroup?.some(.segment))
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 270)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .windowBackgroundColor))

            // Clickable Flag Bits Bar (OllyDbg/x64dbg style)
            if let flagReg = primaryFlagRegister, let rawVal = flagReg.numericValue {
                let bits = RegisterClassifier.decodeFlags(value: rawVal, architecture: store.architecture)
                if !bits.isEmpty {
                    Divider()
                    HStack(spacing: 4) {
                        if store.architecture == .aarch64 {
                            Text(RegisterClassifier.decodeAArch64ExceptionLevel(cpsr: rawVal))
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.purple.opacity(0.25))
                                .foregroundStyle(.purple)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        ForEach(bits) { bit in
                            Button {
                                store.toggleFlagBit(registerName: flagReg.name, bit: bit)
                            } label: {
                                Text("\(bit.name)=\(bit.isSet ? "1" : "0")")
                                    .font(.system(size: 10.5, weight: bit.isSet ? .bold : .regular, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(bit.isSet ? Color.orange.opacity(0.25) : Color.secondary.opacity(0.12))
                                    .foregroundStyle(bit.isSet ? Color.orange : Color.secondary)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                            .buttonStyle(.plain)
                            .help("\(bit.description) — Click to toggle")
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                }
            }

            Divider()

            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(filteredRegisters) { reg in
                        let isChanged = store.changedRegisterNames.contains(reg.name)
                        HStack(spacing: 8) {
                            Text(reg.name)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(reg.group == .system ? Color.purple : Color.cyan)
                                .frame(width: 78, alignment: .leading)

                            Text(reg.formattedValue(pointerWidthBytes: store.architecture.pointerWidthBytes))
                                .font(.system(size: 12, weight: isChanged ? .bold : .regular, design: .monospaced))
                                .foregroundStyle(isChanged ? Color.orange : Color.primary)
                                .textSelection(.enabled)

                            if let note = reg.annotation {
                                Text(note)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer()

                            if let val = reg.numericValue, val >= 0x1000 {
                                Button {
                                    store.followInHex(Address(val))
                                } label: {
                                    Image(systemName: "memorychip")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Follow \(reg.name) in Hex Dump")
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(isChanged ? Color.orange.opacity(0.14) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            store.inspectRegisterValue(reg)
                            store.highlightedToken = reg.name
                        }
                        .onTapGesture(count: 2) {
                            editingRegister = reg
                            editHexInput = reg.rawHex
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .popover(item: $editingRegister) { reg in
            VStack(alignment: .leading, spacing: 8) {
                Text("Edit Register $\(reg.name)")
                    .font(.headline)
                TextField("Hex value", text: $editHexInput)
                    .font(.system(.body, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .onSubmit {
                        store.writeRegister(name: reg.name, hexValue: editHexInput)
                        editingRegister = nil
                    }
                HStack {
                    Spacer()
                    Button("Cancel") { editingRegister = nil }
                    Button("Apply") {
                        store.writeRegister(name: reg.name, hexValue: editHexInput)
                        editingRegister = nil
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(12)
        }
    }
}

// MARK: - Locals & Watches Panel

public struct LocalsAndWatchesPanel: View {
    @Bindable var store: DebugStore
    @State private var watchInput: String = ""
    @State private var evalInput: String = ""
    @State private var evalOutput: EvalResult?
    @State private var evalFailed: Bool = false

    public init(store: DebugStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Locals & Watches")
                    .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            List {
                Section("Locals") {
                    if store.locals.isEmpty {
                        Text("No local variables in current frame")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    } else {
                        OutlineGroup(store.locals, children: \.children) { node in
                            variableRow(node, isWatch: false)
                        }
                    }
                }

                Section("Watches") {
                    OutlineGroup(store.watches, children: \.children) { node in
                        variableRow(node, isWatch: true)
                    }
                    HStack {
                        TextField("Add watch expression…", text: $watchInput)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .onSubmit {
                                store.addWatch(expression: watchInput)
                                watchInput = ""
                            }
                        Button {
                            store.addWatch(expression: watchInput)
                            watchInput = ""
                        } label: {
                            Image(systemName: "plus.circle")
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section("Evaluate Expression") {
                    HStack(spacing: 6) {
                        TextField("e.g. sizeof(void*), *(int*)$sp…", text: $evalInput)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .onSubmit(runEval)
                        Button(action: runEval) {
                            Image(systemName: "play.circle")
                        }
                        .buttonStyle(.plain)
                        .disabled(!store.status.isPaused || evalInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if let res = evalOutput {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(res.expression) = \(res.value)")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.green)
                                .textSelection(.enabled)
                            if let deref = res.dereferencedValue {
                                Text("*\(res.expression) = \(deref)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.orange)
                                    .textSelection(.enabled)
                            }
                            if let addr = res.address {
                                Text("&\(res.expression) = \(addr)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.purple)
                                    .textSelection(.enabled)
                            }
                        }
                    } else if evalFailed {
                        Text("Unable to evaluate expression in current frame")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func runEval() {
        let expr = evalInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expr.isEmpty else { return }
        evalFailed = false
        Task {
            let res = await store.evaluateHover(expression: expr)
            evalOutput = res
            evalFailed = (res == nil)
        }
    }

    @ViewBuilder
    private func variableRow(_ node: VariableNode, isWatch: Bool) -> some View {
        let isChanged = node.isChanged || store.changedVariableNames.contains(node.id) || store.changedVariableNames.contains(node.name)
        HStack(spacing: 6) {
            if node.childCount > 0 && node.children == nil {
                Button {
                    store.expandVariable(id: node.id)
                } label: {
                    Image(systemName: "chevron.right.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Expand \(node.name) (\(node.childCount) children)")
            }
            Text(node.name)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
            Text("=")
                .foregroundStyle(.secondary)
            Text(node.value)
                .font(.system(size: 12, weight: isChanged ? .bold : .regular, design: .monospaced))
                .foregroundStyle(isChanged ? Color.orange : Color.green)
                .lineLimit(1)
                .textSelection(.enabled)
            Spacer()
            Text(node.typeName)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if isWatch {
                Button {
                    store.removeWatch(id: node.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove watch")
            }
        }
        .padding(.vertical, 1)
    }
}

// MARK: - Call Stack & SMP vCPU Cores Panel

public struct CallStackAndCoresPanel: View {
    @Bindable var store: DebugStore

    public init(store: DebugStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Call Stack & vCPUs")
                    .font(.headline)
                Spacer()
                if !store.threads.isEmpty {
                    Text("\(store.threads.count) core(s)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            List {
                if !store.threads.isEmpty {
                    Section("Threads / Execution Units") {
                        ForEach(store.threads) { thread in
                            HStack {
                                Image(systemName: thread.isCurrent ? "cpu.fill" : "cpu")
                                    .foregroundStyle(thread.isCurrent ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(thread.name)
                                        .font(.system(size: 12, weight: thread.isCurrent ? .semibold : .regular))
                                    if let fn = thread.functionName, let pc = thread.pc {
                                        Text("\(fn) · \(pc.shortHex)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { store.selectThread(thread) }
                        }
                    }
                }

                Section("Call Stack") {
                    ForEach(store.stackFrames) { frame in
                        let isSelected = frame.level == store.selectedFrameIndex
                        HStack(spacing: 8) {
                            Text("#\(frame.level)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(isSelected ? Color.yellow : Color.secondary)
                                .frame(width: 24, alignment: .leading)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(frame.functionName)
                                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                HStack(spacing: 6) {
                                    Text(frame.address.shortHex)
                                    if let loc = frame.location {
                                        Text("· \(loc.displayName)")
                                    }
                                }
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                        .onTapGesture { store.selectFrame(frame) }
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }
}

// MARK: - Dynamic Stack View (SP-Anchored)

public struct StackViewPanel: View {
    @Bindable var store: DebugStore

    public init(store: DebugStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Dynamic Stack (\(store.architecture.stackPointerRegister.uppercased()))")
                    .font(.caption.bold())
                if let sp = store.stackPointerAddress {
                    Text(sp.formattedHex(width: store.architecture.hexAddressWidth))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            Divider()

            ScrollView {
                LazyVStack(spacing: 2) {
                    if let chunk = store.stackChunk {
                        let wordSize = store.architecture.pointerWidthBytes
                        let count = chunk.bytes.count / wordSize
                        ForEach(0..<count, id: \.self) { idx in
                            let offset = idx * wordSize
                            let slotAddr = chunk.address.adding(Int64(offset))
                            let wordVal = readWordLE(chunk.bytes, offset: offset, width: wordSize)
                            HStack(spacing: 12) {
                                Text(idx == 0 ? "SP→" : String(format: "+%02x", offset))
                                    .font(.system(size: 11, weight: idx == 0 ? .bold : .regular, design: .monospaced))
                                    .foregroundStyle(idx == 0 ? Color.yellow : Color.secondary)
                                    .frame(width: 34, alignment: .trailing)

                                Text(slotAddr.formattedHex(width: store.architecture.hexAddressWidth))
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.secondary)

                                Text(Address(wordVal).formattedHex(width: store.architecture.hexAddressWidth))
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.primary)

                                Spacer()

                                if wordVal >= 0x1000 {
                                    Button("Hex") { store.followInHex(Address(wordVal)) }
                                        .buttonStyle(.borderless)
                                        .font(.caption2)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 2)
                            .background(idx == 0 ? Color.yellow.opacity(0.10) : Color.clear)
                        }
                    } else {
                        Text("Stack memory unavailable")
                            .foregroundStyle(.secondary)
                            .padding(12)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func readWordLE(_ data: Data, offset: Int, width: Int) -> UInt64 {
        var result: UInt64 = 0
        for i in 0..<width where offset + i < data.count {
            result |= UInt64(data[offset + i]) << UInt64(i * 8)
        }
        return result
    }
}

// MARK: - Breakpoints & Memory Map Panels

public struct BreakpointsPanel: View {
    @Bindable var store: DebugStore
    @State private var newLocation: String = ""
    @State private var newCondition: String = ""
    @State private var newLogMessage: String = ""
    @State private var newKind: BreakpointKind = .software
    @State private var editingConditionBP: Breakpoint?
    @State private var editConditionInput: String = ""

    public init(store: DebugStore) {
        self.store = store
        let defaultKind: BreakpointKind = store.capabilities.supportsHardwareBreakpoints ? .hardware : .software
        _newKind = State(initialValue: defaultKind)
    }

    private var availableKinds: [BreakpointKind] {
        var kinds: [BreakpointKind] = [.software]
        if store.capabilities.supportsHardwareBreakpoints {
            kinds.append(.hardware)
        }
        if store.capabilities.supportsWatchpoints {
            kinds.append(contentsOf: [.watchWrite, .watchRead, .watchAccess])
        }
        if store.capabilities.supportsLogpoints {
            kinds.append(.logpoint)
        }
        return kinds
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: $newKind) {
                    ForEach(availableKinds) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .frame(width: 150)

                TextField("Location (e.g. Main.java:42, kmain, *0x1000)", text: $newLocation)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit(addBP)

                TextField("Condition (optional, e.g. i == 5)", text: $newCondition)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: 190)
                    .onSubmit(addBP)

                if newKind == .logpoint {
                    TextField("Log message…", text: $newLogMessage)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(maxWidth: 160)
                        .onSubmit(addBP)
                }

                Button("Add", action: addBP)
            }
            .padding(8)

            Divider()

            List(store.breakpoints) { bp in
                HStack(spacing: 10) {
                    Toggle("", isOn: Binding(
                        get: { bp.enabled },
                        set: { store.setBreakpointEnabled(id: bp.id, enabled: $0) }
                    ))
                    .labelsHidden()

                    Text("#\(bp.id)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(bp.kind.rawValue)
                        .font(.caption2.bold())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(bp.kind == .hardware ? Color.purple.opacity(0.2) : Color.red.opacity(0.2))
                        .clipShape(RoundedRectangle(cornerRadius: 4))

                    if bp.isPending {
                        Text("PENDING")
                            .font(.caption2.bold())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.yellow.opacity(0.22))
                            .foregroundStyle(.yellow)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .help(bp.statusReason ?? "Waiting for target class/module load")
                    }

                    Text(bp.symbol ?? bp.originalLocation)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))

                    if let addr = bp.address {
                        Text(addr.shortHex)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    if let cond = bp.condition, !cond.isEmpty {
                        Text(bp.isClientEvaluated ? "if [client] \(cond)" : "if \(cond)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.orange.opacity(0.18))
                            .foregroundStyle(.orange)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    if let logMsg = bp.logMessage, !logMsg.isEmpty {
                        Text("log: \(logMsg)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text("hits: \(bp.hitCount)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        editingConditionBP = bp
                        editConditionInput = bp.condition ?? ""
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .buttonStyle(.borderless)
                    .help("Edit Breakpoint Condition")
                    Button(role: .destructive) {
                        store.removeBreakpoint(id: bp.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .onChange(of: store.capabilities) { _, newCaps in
            if !availableKinds.contains(newKind) {
                newKind = newCaps.supportsHardwareBreakpoints ? .hardware : .software
            }
        }
        .popover(item: $editingConditionBP) { bp in
            VStack(alignment: .leading, spacing: 8) {
                Text("Condition for Breakpoint #\(bp.id)")
                    .font(.headline)
                TextField("Condition (leave empty to clear)", text: $editConditionInput)
                    .font(.system(.body, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
                    .onSubmit {
                        store.setBreakpointCondition(id: bp.id, condition: editConditionInput)
                        editingConditionBP = nil
                    }
                HStack {
                    Spacer()
                    Button("Cancel") { editingConditionBP = nil }
                    Button("Apply") {
                        store.setBreakpointCondition(id: bp.id, condition: editConditionInput)
                        editingConditionBP = nil
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(12)
        }
    }

    private func addBP() {
        let trimmed = newLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let cond = newCondition.trimmingCharacters(in: .whitespacesAndNewlines)
        let logMsg = newLogMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        store.addBreakpoint(BreakpointSpec(
            kind: newKind,
            location: trimmed,
            condition: cond.isEmpty ? nil : cond,
            logMessage: (newKind == .logpoint && !logMsg.isEmpty) ? logMsg : nil
        ))
        newLocation = ""
        newCondition = ""
        newLogMessage = ""
    }
}

public struct MemoryMapPanel: View {
    @Bindable var store: DebugStore

    public init(store: DebugStore) {
        self.store = store
    }

    public var body: some View {
        List(store.memoryRegions) { region in
            HStack(spacing: 12) {
                Text(region.permissions.badge)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(region.permissions.contains(.execute) ? Color.blue.opacity(0.22) : Color.green.opacity(0.22))
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                Text("\(region.start.shortHex) – \(region.end.shortHex)")
                    .font(.system(size: 12, design: .monospaced))

                Text(region.name)
                    .font(.system(size: 12, weight: .medium))

                if let phys = region.physicalBase {
                    Text("phys: \(phys.shortHex)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("Hex") { store.followInHex(region.start, space: .virtual) }
                    .buttonStyle(.borderless)
                if region.permissions.contains(.execute) {
                    Button("Disasm") { store.followInDisassembly(region.start) }
                        .buttonStyle(.borderless)
                }
            }
        }
    }
}

// MARK: - Console & Secondary Console Panel

public struct ConsolePanel: View {
    private enum StreamFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case debugger = "Console"
        case target = "Target"
        case logs = "Wire / Logs"

        var id: String { rawValue }
    }

    @Bindable var store: DebugStore
    @State private var input: String = ""
    @State private var isMonitorMode: Bool = false
    @State private var streamFilter: StreamFilter = .all
    @State private var prettyPrint: Bool = true

    public init(store: DebugStore) {
        self.store = store
    }

    private var consolePrompt: String {
        if isMonitorMode, let sec = store.capabilities.secondaryConsole {
            return sec.prompt
        }
        return store.capabilities.consolePrompt
    }

    private var consoleTitle: String {
        store.capabilities.consoleTitle
    }

    private var filteredLines: [ConsoleLine] {
        switch streamFilter {
        case .all:
            return store.consoleLines
        case .debugger:
            return store.consoleLines.filter { $0.stream == .debugger || $0.stream == .monitor }
        case .target:
            return store.consoleLines.filter { $0.stream == .target }
        case .logs:
            return store.consoleLines.filter { $0.stream == .log }
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let sec = store.capabilities.secondaryConsole {
                    Picker("", selection: $isMonitorMode) {
                        Text(consoleTitle).tag(false)
                        Text(sec.title).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                } else {
                    Text(consoleTitle)
                        .font(.system(size: 12, weight: .semibold))
                }

                Picker("", selection: $streamFilter) {
                    ForEach(StreamFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 260)

                if let sec = store.capabilities.secondaryConsole {
                    ForEach(sec.quickCommands, id: \.self) { cmd in
                        Button(cmd) { store.executeSecondaryConsole(cmd) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                Spacer()
                Toggle("Pretty", isOn: $prettyPrint)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .help("Pretty-print structured debugger wire logs")
                Button("Clear") { store.consoleLines.removeAll() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(filteredLines) { entry in
                            let spans = prettyPrint ? entry.prettySpans : entry.compactSpans
                            Text(attributedText(from: spans))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 2)
                                .padding(.horizontal, 6)
                                .background(rowBackground(for: entry.stream))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .id(entry.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .background(Color(nsColor: NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)))
                .onChange(of: store.consoleLines.count) { _, _ in
                    if let last = filteredLines.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                Text(consolePrompt)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(isMonitorMode ? Color.purple : Color.accentColor)
                TextField(
                    isMonitorMode ? (store.capabilities.secondaryConsole?.placeholder ?? "Enter command…") : "Enter \(consoleTitle) command…",
                    text: $input
                )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit(submit)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }

    private func submit() {
        let cmd = input
        input = ""
        if isMonitorMode {
            store.executeSecondaryConsole(cmd)
        } else {
            store.executeConsole(cmd)
        }
    }

    private func rowBackground(for stream: ConsoleStream) -> Color {
        switch stream {
        case .log:      return Color.white.opacity(0.025)
        case .monitor:  return Color.purple.opacity(0.06)
        case .target:   return Color.green.opacity(0.05)
        case .debugger: return Color.clear
        }
    }

    private func attributedText(from spans: [StyledLogSpan]) -> AttributedString {
        var result = AttributedString()
        for span in spans {
            var part = AttributedString(span.text)
            part.font = .system(size: 11.5, weight: fontWeight(for: span.kind), design: .monospaced)
            part.foregroundColor = color(for: span.kind)
            result.append(part)
        }
        return result
    }

    private func fontWeight(for kind: LogTokenKind) -> Font.Weight {
        switch kind {
        case .badgeGDB, .badgeLLDB, .badgeJDWP, .badgeMonitor, .badgeTarget, .badgeSystem,
             .directionOut, .directionIn, .directionErr, .prompt, .command,
             .statusOK, .statusWarn, .statusError:
            return .semibold
        default:
            return .regular
        }
    }

    private func color(for kind: LogTokenKind) -> Color {
        switch kind {
        case .plain:        return Color(white: 0.88)
        case .timestamp:    return Color(white: 0.48)
        case .badgeGDB:     return Color(red: 0.35, green: 0.82, blue: 0.96)
        case .badgeLLDB:    return Color(red: 0.92, green: 0.52, blue: 0.88)
        case .badgeJDWP:    return Color(red: 0.98, green: 0.64, blue: 0.28)
        case .badgeMonitor: return Color(red: 0.72, green: 0.58, blue: 0.98)
        case .badgeTarget:  return Color(red: 0.45, green: 0.86, blue: 0.52)
        case .badgeSystem:  return Color(red: 0.96, green: 0.76, blue: 0.36)
        case .directionOut: return Color(red: 0.45, green: 0.72, blue: 1.00)
        case .directionIn:  return Color(red: 0.42, green: 0.88, blue: 0.56)
        case .directionErr: return Color(red: 1.00, green: 0.42, blue: 0.42)
        case .prompt:       return Color(red: 0.38, green: 0.84, blue: 0.98)
        case .command:      return Color.white
        case .statusOK:     return Color(red: 0.38, green: 0.88, blue: 0.50)
        case .statusWarn:   return Color(red: 0.98, green: 0.75, blue: 0.30)
        case .statusError:  return Color(red: 1.00, green: 0.44, blue: 0.44)
        case .key:          return Color(red: 0.46, green: 0.82, blue: 0.94)
        case .string:       return Color(red: 0.56, green: 0.86, blue: 0.58)
        case .number:       return Color(red: 0.84, green: 0.64, blue: 0.98)
        case .address:      return Color(red: 0.98, green: 0.84, blue: 0.44)
        case .boolean:      return Color(red: 0.52, green: 0.74, blue: 1.00)
        case .nullValue:    return Color(white: 0.52)
        case .punctuation:  return Color(white: 0.50)
        case .dimmed:       return Color(white: 0.64)
        }
    }
}

// MARK: - Live Value Inspector Footer Bar

public struct ValueInspectorFooter: View {
    @Bindable var store: DebugStore

    public init(store: DebugStore) {
        self.store = store
    }

    public var body: some View {
        HStack(spacing: 14) {
            if !store.selectedInspectorBytes.isEmpty {
                let val = readUInt64LE(store.selectedInspectorBytes)
                Text(store.selectedInspectorLabel)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.yellow)
                Text("hex: \(Address(val).shortHex)")
                Text("u64: \(val)")
                Text("i64: \(Int64(bitPattern: val))")
                Text("bin: \(String(val & 0xFFFF, radix: 2))")
            } else if let pc = store.activePC {
                Text("PC: \(pc.formattedHex(width: store.architecture.hexAddressWidth))")
                    .foregroundStyle(.secondary)
            } else {
                Text("Ready — Press ⌘K for Command Palette")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let token = store.highlightedToken {
                Button("Highlight: \(token) ✕") { store.highlightedToken = nil }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.yellow)
            }
            Text(store.architecture.displayName)
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func readUInt64LE(_ data: Data) -> UInt64 {
        var v: UInt64 = 0
        for (i, b) in data.prefix(8).enumerated() {
            v |= UInt64(b) << UInt64(i * 8)
        }
        return v
    }
}
