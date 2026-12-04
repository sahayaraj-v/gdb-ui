import SwiftUI
import AppKit
import Observation
import DebuggerCore

public struct MainWindowView: View {
    @Bindable var store: DebugStore
    @State private var hexAddressInput: String = ""
    @State private var isColumnsPopoverPresented: Bool = false
    @State private var isSymbolsPopoverPresented: Bool = false
    @State private var symbolPathInput: String = ""
    @State private var symbolOffsetInput: String = ""
    @State private var isPatchMemoryPopoverPresented: Bool = false
    @State private var patchAddressInput: String = ""
    @State private var patchHexBytesInput: String = ""
    @State private var isSourceFilesPopoverPresented: Bool = false
    @State private var sourceFileSearchQuery: String = ""

    public init(store: DebugStore) {
        self.store = store
    }

    public var body: some View {
        ZStack {
            if store.status.isConnected {
                VStack(spacing: 0) {
                    workspaceContent
                    Divider()
                    ValueInspectorFooter(store: store)
                }
            } else {
                StartupConnectionView(store: store)
            }

            if store.isCommandPalettePresented {
                CommandPaletteOverlay(store: store)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { store.isConnectionSheetPresented = true } label: {
                    Label("Connect", systemImage: store.status.isConnected ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle")
                }
                .help("Connect / Load Another App (⌘⇧C)")

                Button { store.navigateBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!store.navigationHistory.canGoBack)
                    .help("Navigate Back (⌘[)")
                Button { store.navigateForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!store.navigationHistory.canGoForward)
                    .help("Navigate Forward (⌘])")
            }

            ToolbarItemGroup(placement: .principal) {
                HStack(spacing: 6) {
                    if store.status == .running {
                        Button { store.interrupt() } label: {
                            Image(systemName: "pause.fill")
                        }
                        .help("Pause Execution")
                    } else {
                        Button { store.continueExecution() } label: {
                            Image(systemName: store.status.isExited ? "arrow.clockwise" : "play.fill")
                                .foregroundStyle(.green)
                        }
                        .disabled(!store.status.isConnected)
                        .help(store.status.isExited ? "Restart Target (F9)" : "Continue (F9)")
                    }

                    Button {
                        Task { await store.disconnect(killTarget: true) }
                    } label: {
                        Image(systemName: "stop.fill")
                            .foregroundStyle(store.status.isConnected || store.status == .connecting ? Color.red : Color.secondary)
                    }
                    .disabled(!store.status.isConnected && store.status != .connecting)
                    .help("Stop Debugging & Return to Connection Page")

                    Divider().frame(height: 16)

                    Button { store.stepOver(granularity: .sourceLine) } label: {
                        Image(systemName: "arrow.uturn.right")
                    }
                    .disabled(!store.status.isPaused)
                    .help("Step Over Source Line (F8)")

                    Button { store.stepInto(granularity: .sourceLine) } label: {
                        Image(systemName: "arrow.down.to.line")
                    }
                    .disabled(!store.status.isPaused)
                    .help("Step Into Source Line (F7)")

                    Button { store.stepOut() } label: {
                        Image(systemName: "arrow.up.to.line")
                    }
                    .disabled(!store.status.isPaused)
                    .help("Step Out (⇧F8)")

                    Divider().frame(height: 16)

                    Button("ni") { store.stepOver(granularity: .instruction) }
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .disabled(!store.status.isPaused)
                        .help("Step Over Instruction (⌥F8)")

                    Button("si") { store.stepInto(granularity: .instruction) }
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .disabled(!store.status.isPaused)
                        .help("Step Into Instruction (⌥F7)")
                }

                statusBadge
                activityIndicator
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if store.capabilities.contains(.dynamicArchSwitch) {
                    Menu {
                        ForEach([TargetArchitecture.aarch64, .x86_64, .x86_32, .x86_16, .riscv64]) { arch in
                            Button(arch.displayName) { store.setArchitecture(arch) }
                        }
                    } label: {
                        Label(store.architecture.displayName, systemImage: "cpu")
                    }
                    .help("Switch Target Architecture / CPU Mode")
                }

                if store.capabilities.contains(.symbolRelocation) {
                    Button {
                        isSymbolsPopoverPresented.toggle()
                    } label: {
                        Label("Symbols", systemImage: "doc.badge.gearshape")
                    }
                    .help("Load or Relocate Symbol File (add-symbol-file)")
                    .popover(isPresented: $isSymbolsPopoverPresented, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Load / Relocate Symbols")
                                .font(.headline)
                            HStack(spacing: 6) {
                                TextField("ELF / Symbol file path…", text: $symbolPathInput)
                                    .font(.system(size: 12, design: .monospaced))
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 240)
                                Button("Browse…") {
                                    let panel = NSOpenPanel()
                                    panel.title = "Select Symbol File"
                                    panel.canChooseFiles = true
                                    panel.canChooseDirectories = false
                                    if panel.runModal() == .OK, let url = panel.url {
                                        symbolPathInput = url.path
                                    }
                                }
                            }
                            TextField("Optional .text offset (e.g. 0xffffffff80000000)", text: $symbolOffsetInput)
                                .font(.system(size: 12, design: .monospaced))
                                .textFieldStyle(.roundedBorder)
                            HStack {
                                Spacer()
                                Button("Cancel") { isSymbolsPopoverPresented = false }
                                Button("Load") {
                                    let offset = Address(hexString: symbolOffsetInput)
                                    store.loadSymbols(path: symbolPathInput, textOffset: offset)
                                    isSymbolsPopoverPresented = false
                                }
                                .keyboardShortcut(.defaultAction)
                                .disabled(symbolPathInput.trimmingCharacters(in: .whitespaces).isEmpty)
                            }
                        }
                        .padding(12)
                    }
                }

                Picker("Perspective", selection: $store.perspective) {
                    ForEach(WorkspacePerspective.allCases) { p in
                        Text(p.title).tag(p)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
                .help("Switch Workspace Perspective (⌘1 / ⌘2 / ⌘3)")

                Button { store.isCommandPalettePresented.toggle() } label: {
                    Image(systemName: "magnifyingglass")
                }
                .help("Command Palette (⌘K)")
            }
        }
        .sheet(isPresented: $store.isConnectionSheetPresented) {
            ConnectionSheet(store: store)
        }
        .frame(minWidth: 1100, minHeight: 720)
    }

    @ViewBuilder
    private var statusBadge: some View {
        let color: Color = {
            switch store.status {
            case .paused(let stop):
                return stop.reason == .signalReceived ? .red : .orange
            case .running: return .green
            case .error: return .red
            default: return .secondary
            }
        }()

        let detailLabel: String = {
            if case .paused(let stop) = store.status, let sig = stop.signalName, !sig.isEmpty {
                if let meaning = stop.signalMeaning, !meaning.isEmpty {
                    return "\(sig) (\(meaning))"
                }
                return sig
            }
            return store.status.label
        }()

        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(store.sessionInfo?.targetTitle ?? "No Target")
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Text("· \(detailLabel)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(width: 215, height: 22, alignment: .leading)
        .background(color.opacity(0.14))
        .clipShape(Capsule())
        .help("\(store.sessionInfo?.targetTitle ?? "No Target") · \(detailLabel)")
    }

    @ViewBuilder
    private var activityIndicator: some View {
        HStack(spacing: 6) {
            // Wire TX / RX LEDs (request sent / response received)
            HStack(spacing: 3) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(store.wireTxActive ? Color.cyan : Color.secondary.opacity(0.35))
                Image(systemName: "arrow.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(store.wireRxActive ? Color.green : Color.secondary.opacity(0.35))
            }
            .help("Debugger wire traffic: ↑ request sent, ↓ response received")

            Group {
                if store.isLoadingContent {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(store.activeLoadingLabel ?? "Loading…")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else if store.showLoadCompleteFlash {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.green)
                        Text("Loaded")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.green)
                            .lineLimit(1)
                    }
                } else {
                    Text("Idle")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary.opacity(0.55))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(width: 132, height: 22, alignment: .leading)
        .background(Color.secondary.opacity(0.10))
        .clipShape(Capsule())
        .animation(.easeOut(duration: 0.15), value: store.wireTxActive)
        .animation(.easeOut(duration: 0.15), value: store.wireRxActive)
        .animation(.easeOut(duration: 0.15), value: store.isLoadingContent)
        .animation(.easeOut(duration: 0.2), value: store.showLoadCompleteFlash)
    }

    @ViewBuilder
    private var workspaceContent: some View {
        switch store.perspective {
        case .sourceFirst:
            VSplitView {
                HSplitView {
                    sourcePane
                        .frame(minWidth: 520)
                    VSplitView {
                        LocalsAndWatchesPanel(store: store)
                        CallStackAndCoresPanel(store: store)
                    }
                    .frame(minWidth: 280, idealWidth: 340, maxWidth: 460)
                }
                bottomDrawer
                    .frame(minHeight: 180, idealHeight: 230)
            }

        case .hybrid:
            VSplitView {
                HSplitView {
                    sourcePane
                        .frame(minWidth: 340)
                    disassemblyPane
                        .frame(minWidth: 400)
                    VSplitView {
                        if store.capabilities.contains(.registers) {
                            RegistersPanel(store: store)
                            LocalsAndWatchesPanel(store: store)
                        } else {
                            LocalsAndWatchesPanel(store: store)
                            CallStackAndCoresPanel(store: store)
                        }
                    }
                    .frame(minWidth: 280, idealWidth: 340, maxWidth: 460)
                }
                bottomDrawer
                    .frame(minHeight: 180, idealHeight: 230)
            }

        case .reversing:
            VSplitView {
                HSplitView {
                    disassemblyPane
                        .frame(minWidth: 520)
                    if store.capabilities.contains(.registers) {
                        RegistersPanel(store: store)
                            .frame(minWidth: 320, idealWidth: 380)
                    } else {
                        LocalsAndWatchesPanel(store: store)
                            .frame(minWidth: 320, idealWidth: 380)
                    }
                }
                HSplitView {
                    if store.capabilities.contains(.memoryRead) {
                        hexPane
                            .frame(minWidth: 480)
                        VSplitView {
                            StackViewPanel(store: store)
                            CallStackAndCoresPanel(store: store)
                        }
                        .frame(minWidth: 320, idealWidth: 380)
                    } else {
                        ConsolePanel(store: store)
                            .frame(minWidth: 480)
                        CallStackAndCoresPanel(store: store)
                            .frame(minWidth: 320, idealWidth: 380)
                    }
                }
                .frame(minHeight: 220, idealHeight: 280)
            }
        }
    }

    // MARK: - Sub-Panes

    private var sourcePane: some View {
        let isViewingPCFile = (store.activeSourceFile != nil && store.activeSourceFile == store.pcSourceFile)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    isSourceFilesPopoverPresented.toggle()
                } label: {
                    Label("Files", systemImage: "folder")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("List and open project / debuggee source files")
                .popover(isPresented: $isSourceFilesPopoverPresented, arrowEdge: .bottom) {
                    SourceFilesBrowserPopover(
                        store: store,
                        isPresented: $isSourceFilesPopoverPresented,
                        searchQuery: $sourceFileSearchQuery
                    )
                }

                Image(systemName: "doc.text")
                    .foregroundStyle(.secondary)
                Text(store.activeSourceFile ?? "No Source Loaded")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if isViewingPCFile, let line = store.activeSourceLine {
                    Text("Line \(line)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(nsColor: .windowBackgroundColor))

            // Open Source File Tabs Bar
            if !store.openSourceTabs.isEmpty {
                Divider()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(store.openSourceTabs) { tab in
                            let isActive = (tab.path == store.activeSourceFile)
                            let isPC = (tab.path == store.pcSourceFile)
                            let hasBP = store.breakpoints.contains { $0.location?.matches(filePath: tab.path) == true }
                            HStack(spacing: 5) {
                                if isPC {
                                    Circle()
                                        .fill(Color.yellow)
                                        .frame(width: 6, height: 6)
                                } else if hasBP {
                                    Circle()
                                        .fill(Color.red)
                                        .frame(width: 6, height: 6)
                                }
                                Text(tab.displayName)
                                    .font(.system(size: 11.5, weight: isActive ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(isActive ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                                Button {
                                    store.closeSourceTab(path: tab.path)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Close \(tab.displayName)")
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(isActive ? Color.accentColor.opacity(0.22) : Color(nsColor: .controlBackgroundColor).opacity(0.5))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .stroke(isActive ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.18), lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                store.selectSourceTab(path: tab.path)
                            }
                            .help(tab.path)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .background(Color(nsColor: NSColor(calibratedRed: 0.12, green: 0.13, blue: 0.15, alpha: 1.0)))
            }

            Divider()

            let bpLines: Set<Int> = {
                guard let activeFile = store.activeSourceFile else { return [] }
                var lines = Set<Int>()
                for bp in store.breakpoints {
                    if let loc = bp.location, loc.matches(filePath: activeFile) {
                        lines.insert(loc.line)
                    } else if let addr = bp.address {
                        for item in store.disassemblyItems {
                            if case .instruction(let ins) = item.kind,
                               ins.address == addr,
                               let line = ins.sourceLine,
                               let insFile = ins.sourceFile,
                               SourceLocation(file: insFile, line: line).matches(filePath: activeFile) {
                                lines.insert(line)
                            }
                        }
                    }
                }
                return lines
            }()
            let inlineMap: [Int: String] = {
                guard isViewingPCFile, let activeLine = store.activeSourceLine, !store.locals.isEmpty else { return [:] }
                let summary = store.locals.prefix(3).map { "\($0.name)=\($0.value)" }.joined(separator: ", ")
                return [activeLine: summary]
            }()

            if store.activeSourceLines.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "doc.questionmark")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    if let missing = store.activeSourceMissingPath {
                        Text("Source file not found locally")
                            .font(.headline)
                        Text(missing)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Button("Locate Source Folder…") {
                            let panel = NSOpenPanel()
                            panel.title = "Select Project / Kernel Source Folder"
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK, let url = panel.url {
                                store.addSourceSearchRoot(url.path)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Text("No Source File Open")
                            .font(.headline)
                        Text("Click Files above to open any source file, or step into code with debug symbols (-g).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.13, alpha: 1.0)))
            } else {
                let hoverKey = "\(store.activePC?.rawValue ?? 0):\(store.selectedFrameIndex):\(store.currentThreadID ?? ""):\(store.activeSourceFile ?? ""):\(store.locals.hashValue)"
                SourceCanvasView(
                    filePath: store.activeSourceFile ?? "",
                    lines: store.activeSourceLines,
                    activeLine: isViewingPCFile ? store.activeSourceLine : nil,
                    highlightedLine: store.highlightedSourceLine,
                    breakpointLines: bpLines,
                    inlineValues: inlineMap,
                    isHoverEnabled: store.status.isPaused,
                    hoverContextKey: hoverKey,
                    onToggleBreakpoint: { line in
                        if let file = store.activeSourceFile {
                            store.toggleSourceBreakpoint(file: file, line: line)
                        }
                    },
                    onSelectLine: { line in
                        store.selectSourceLine(line)
                    },
                    onEvaluateHover: { expr in
                        await store.evaluateHover(expression: expr)
                    },
                    onAddWatch: { expr in
                        store.addWatch(expression: expr)
                    }
                )
            }
        }
    }

    private struct SourceFilesBrowserPopover: View {
        @Bindable var store: DebugStore
        @Binding var isPresented: Bool
        @Binding var searchQuery: String

        var body: some View {
            let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let filtered = query.isEmpty
                ? store.availableSourceFiles
                : store.availableSourceFiles.filter { $0.localizedCaseInsensitiveContains(query) }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("Source Files (\(filtered.count))")
                        .font(.headline)
                    if store.isRefreshingSourceFiles {
                        ProgressView()
                            .controlSize(.small)
                            .help("Loading source files from debugger…")
                    }
                    Spacer()
                    Button("Add Folder…") {
                        let panel = NSOpenPanel()
                        panel.title = "Add Source Search Folder"
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.allowsMultipleSelection = true
                        if panel.runModal() == .OK {
                            var addedNew = false
                            for url in panel.urls {
                                if !store.sourceSearchRoots.contains(url.path) {
                                    addedNew = true
                                }
                                store.addSourceSearchRoot(url.path)
                            }
                            if !addedNew {
                                Task { await store.refreshAvailableSourceFiles() }
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Add a local folder containing project source files")

                    Button("Open File…") {
                        let panel = NSOpenPanel()
                        panel.title = "Open Source File"
                        panel.canChooseFiles = true
                        panel.canChooseDirectories = false
                        panel.allowsMultipleSelection = true
                        if panel.runModal() == .OK {
                            for url in panel.urls {
                                store.openSourceFile(path: url.path)
                            }
                            isPresented = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        Task { await store.refreshAvailableSourceFiles() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .disabled(store.isRefreshingSourceFiles)
                    .help("Refresh source file list")
                }

                TextField("Filter files…", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))

                if let errorMessage = store.sourceFilesError {
                    Text(errorMessage)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }

                Divider()

                if filtered.isEmpty {
                    emptyStateView(hasQuery: !query.isEmpty)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(filtered, id: \.self) { path in
                                let isOpen = store.openSourceTabs.contains { $0.path == path }
                                Button {
                                    store.openSourceFile(path: path)
                                    isPresented = false
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: isOpen ? "doc.text.fill" : "doc.text")
                                            .font(.system(size: 11))
                                            .foregroundStyle(isOpen ? Color.accentColor : Color.secondary)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text((path as NSString).lastPathComponent)
                                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                                .foregroundStyle(.primary)
                                            Text(path)
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.head)
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 300)
                }
            }
            .padding(12)
            .frame(width: 440)
            .task {
                await store.refreshAvailableSourceFiles()
            }
        }

        @ViewBuilder
        private func emptyStateView(hasQuery: Bool) -> some View {
            if store.isRefreshingSourceFiles {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Querying loaded source files…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 12)
            } else if hasQuery {
                Text("No files match \"\(searchQuery)\".")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else if store.architecture == .jvm && store.stackFrames.isEmpty && store.sourceFilesError == nil {
                Text("No user classes loaded yet (JVM may still be at startup). Continue to a breakpoint or click Add Folder… / Open File…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                Text("No source files found. Click Add Folder… or Open File…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            }
        }
    }

    private var disassemblyPane: some View {
        let activeFunctionName: String? = {
            if let pc = store.activePC {
                for item in store.disassemblyItems {
                    if case .instruction(let ins) = item.kind, ins.address == pc, let fn = ins.functionName, !fn.isEmpty {
                        return fn
                    }
                }
            }
            return store.stackFrames.first?.functionName
        }()

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .foregroundStyle(.secondary)
                Text("Disassembly")
                    .font(.system(size: 12, weight: .semibold))
                if let fn = activeFunctionName, !fn.isEmpty, fn != "??" {
                    Text(fn)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.secondary.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .lineLimit(1)
                }
                Spacer()

                Button {
                    store.toggleRelatedDisassembly()
                } label: {
                    Label("Context", systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .tint(store.includeRelatedDisassembly ? .accentColor : .secondary)
                .controlSize(.small)
                .help("Load all branch and call related instructions in current context")

                if let pc = store.activePC {
                    Button {
                        store.followInDisassembly(pc)
                    } label: {
                        Label("PC", systemImage: "scope")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Jump back to active Program Counter (\(pc.shortHex))")
                }

                if store.architecture == .x86_64 || store.architecture == .x86_32 || store.architecture == .x86_16 {
                    Picker("", selection: Binding(
                        get: { store.disassemblySyntax },
                        set: { store.setDisassemblySyntax($0) }
                    )) {
                        ForEach(DisassemblySyntax.allCases) { syn in
                            Text(syn.displayName).tag(syn)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 110)
                    .help("Switch x86 Disassembly Syntax (Intel / AT&T)")
                }

                Picker("", selection: Binding(
                    get: { store.disassemblyMode },
                    set: { store.setDisassemblyMode($0) }
                )) {
                    ForEach(DisassemblyMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 150)

                Button {
                    isColumnsPopoverPresented.toggle()
                } label: {
                    Label("Columns", systemImage: "tablecells")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Configure visible disassembly columns")
                .popover(isPresented: $isColumnsPopoverPresented, arrowEdge: .bottom) {
                    DisassemblyColumnsPopover(store: store)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            let bpAddrs = Set(store.breakpoints.compactMap(\.address))
            DisassemblyCanvasView(
                items: store.disassemblyItems,
                branchArrows: store.branchArrows,
                activePC: store.activePC,
                selectedAddress: store.selectedDisasmAddress,
                highlightedSourceLine: store.highlightedSourceLine,
                highlightedToken: store.highlightedToken,
                breakpointAddresses: bpAddrs,
                registers: store.registers,
                visibleColumns: store.visibleDisassemblyColumns,
                architecture: store.architecture,
                disassemblySyntax: store.disassemblySyntax,
                addressWidth: store.architecture.hexAddressWidth,
                onSelectInstruction: { store.selectDisassemblyInstruction($0) },
                onToggleBreakpoint: { store.toggleAddressBreakpoint(address: $0) },
                onHighlightToken: { store.highlightedToken = $0 },
                onFollowAddress: { store.followInDisassembly($0) },
                onRunToAddress: { store.runToAddress($0) },
                onSetProgramCounter: store.capabilities.contains(.setNextStatement) ? { store.setProgramCounter($0) } : nil,
                onFollowInHex: store.capabilities.contains(.memoryRead) ? { store.followInHex($0) } : nil,
                onToggleColumn: { store.toggleDisassemblyColumn($0) },
                onResetColumns: { store.resetDisassemblyColumns() }
            )
        }
    }

    private var hexPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("Address or expr (e.g. 0xffff800000208000 or x0)", text: $hexAddressInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
                    .frame(maxWidth: 280)
                    .onSubmit {
                        if let addr = Address(hexString: hexAddressInput) {
                            store.followInHex(addr)
                        } else {
                            store.hexLockExpression = hexAddressInput
                            Task { await store.refreshHexMemory() }
                        }
                    }

                if store.capabilities.contains(.physicalMemoryRead) {
                    Picker("", selection: $store.hexMemorySpace) {
                        ForEach(MemorySpace.allCases) { sp in
                            Text(sp.rawValue).tag(sp)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 140)
                    .onChange(of: store.hexMemorySpace) { _, _ in
                        Task { await store.refreshHexMemory() }
                    }
                }

                if store.capabilities.contains(.memoryWrite) {
                    Button {
                        patchAddressInput = store.selectedInspectorLabel.hasPrefix("0x")
                            ? store.selectedInspectorLabel
                            : store.hexBaseAddress.shortHex
                        isPatchMemoryPopoverPresented.toggle()
                    } label: {
                        Label("Write", systemImage: "pencil")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!store.status.isPaused)
                    .help("Patch target memory bytes (-data-write-memory-bytes)")
                    .popover(isPresented: $isPatchMemoryPopoverPresented, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Patch Memory Bytes")
                                .font(.headline)
                            TextField("Address (e.g. 0x100004000)", text: $patchAddressInput)
                                .font(.system(size: 12, design: .monospaced))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 240)
                            TextField("Hex bytes (e.g. 90 90 90 90)", text: $patchHexBytesInput)
                                .font(.system(size: 12, design: .monospaced))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 240)
                            HStack {
                                Spacer()
                                Button("Cancel") { isPatchMemoryPopoverPresented = false }
                                Button("Write") {
                                    if let addr = Address(hexString: patchAddressInput),
                                       let bytes = Self.parseHexBytes(patchHexBytesInput) {
                                        store.writeMemory(address: addr, bytes: bytes)
                                        patchHexBytesInput = ""
                                        isPatchMemoryPopoverPresented = false
                                    }
                                }
                                .keyboardShortcut(.defaultAction)
                                .disabled(Address(hexString: patchAddressInput) == nil || Self.parseHexBytes(patchHexBytesInput) == nil)
                            }
                        }
                        .padding(12)
                    }
                }

                Spacer()
                Text(store.hexBaseAddress.shortHex)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)

            Divider()

            HexGridView(
                chunk: store.hexChunk,
                changedOffsets: store.changedHexOffsets,
                addressWidth: store.architecture.hexAddressWidth,
                onSelectBytes: { bytes, label in
                    store.selectedInspectorBytes = bytes
                    store.selectedInspectorLabel = label
                }
            )
        }
    }

    private var visibleBottomTabs: [BottomDrawerTab] {
        if store.capabilities.contains(.memoryRead) {
            return BottomDrawerTab.allCases
        }
        return [.console, .breakpoints]
    }

    private var bottomDrawer: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(visibleBottomTabs) { tab in
                    Button {
                        store.activeBottomTab = tab
                    } label: {
                        Text(tab.rawValue)
                            .font(.system(size: 11.5, weight: store.activeBottomTab == tab ? .semibold : .regular))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(store.activeBottomTab == tab ? Color.accentColor.opacity(0.22) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            switch store.activeBottomTab {
            case .hex:
                hexPane
            case .stack:
                StackViewPanel(store: store)
            case .console:
                ConsolePanel(store: store)
            case .breakpoints:
                BreakpointsPanel(store: store)
            case .memoryMap:
                MemoryMapPanel(store: store)
            }
        }
    }

    private static func parseHexBytes(_ input: String) -> Data? {
        let cleaned = input
            .replacingOccurrences(of: "0x", with: "")
            .replacingOccurrences(of: "0X", with: "")
            .filter { !$0.isWhitespace && $0 != "," }
        guard !cleaned.isEmpty, cleaned.count % 2 == 0 else { return nil }
        var bytes = Data()
        bytes.reserveCapacity(cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let byte = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        return bytes
    }
}

// MARK: - Command Palette Overlay (Cmd+K)

public struct CommandPaletteOverlay: View {
    @Bindable var store: DebugStore
    @State private var query: String = ""

    public init(store: DebugStore) {
        self.store = store
    }

    private struct PaletteAction: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String
        let perform: () -> Void
    }

    private var actions: [PaletteAction] {
        let insnUnit = (store.architecture == .jvm) ? "bytecode instruction" : "machine instruction"
        var list: [PaletteAction] = [
            PaletteAction(title: "Switch to Source Perspective (⌘1)", subtitle: "Calm source-first layout") { store.perspective = .sourceFirst },
            PaletteAction(title: "Switch to Hybrid Perspective (⌘2)", subtitle: "Synced Source + Disassembly + Registers") { store.perspective = .hybrid },
            PaletteAction(title: "Switch to Low-Level Perspective (⌘3)", subtitle: "Low-level multi-pane workspace") { store.perspective = .reversing },
            PaletteAction(title: "Step Over Instruction (ni)", subtitle: "Execute next \(insnUnit)") { store.stepOver(granularity: .instruction) },
            PaletteAction(title: "Step Into Instruction (si)", subtitle: "Step into next \(insnUnit)") { store.stepInto(granularity: .instruction) },
            PaletteAction(title: "Toggle Mixed Source/Disassembly", subtitle: "Interleave source lines inside disassembly") {
                store.setDisassemblyMode(store.disassemblyMode == .mixedSourceAndAssembly ? .assemblyOnly : .mixedSourceAndAssembly)
            },
            PaletteAction(title: "Toggle Documentation Column", subtitle: "Show or hide instruction syntax & description in Disassembly") {
                store.toggleDisassemblyColumn(.documentation)
            },
            PaletteAction(title: "Toggle Bytes Column", subtitle: "Show or hide raw instruction opcodes in Disassembly") {
                store.toggleDisassemblyColumn(.opcodes)
            },
            PaletteAction(title: "Reset Disassembly Columns", subtitle: "Restore all default Disassembly columns") {
                store.resetDisassemblyColumns()
            },
            PaletteAction(title: "Connect / Switch Backend (⌘⇧C)", subtitle: "Open backend connection dialog") {
                store.isConnectionSheetPresented = true
            }
        ]
        if store.capabilities.contains(.monitorCommands) {
            list.insert(contentsOf: [
                PaletteAction(title: "QEMU Monitor: info mem", subtitle: "Dump live MMU page table mappings") {
                    store.activeBottomTab = .console
                    store.executeMonitor("info mem")
                },
                PaletteAction(title: "QEMU Monitor: system_reset", subtitle: "Reset QEMU virtual machine") {
                    store.executeMonitor("system_reset")
                }
            ], at: list.count - 1)
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let addr = Address(hexString: trimmed) {
            list.insert(PaletteAction(title: "Jump Disassembly to \(addr.shortHex)", subtitle: "Follow address in Disassembly") {
                store.followInDisassembly(addr)
            }, at: 0)
            list.insert(PaletteAction(title: "Inspect Hex at \(addr.shortHex)", subtitle: "Open address in Hex Dump") {
                store.followInHex(addr)
            }, at: 1)
        }

        if trimmed.isEmpty { return list }
        return list.filter {
            $0.title.localizedCaseInsensitiveContains(trimmed) || $0.subtitle.localizedCaseInsensitiveContains(trimmed)
        }
    }

    public var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { store.isCommandPalettePresented = false }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Type a command or hex address (0x…)…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .onSubmit {
                            if let first = actions.first {
                                first.perform()
                                store.isCommandPalettePresented = false
                            }
                        }
                }
                .padding(12)

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(actions) { action in
                            Button {
                                action.perform()
                                store.isCommandPalettePresented = false
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(action.title)
                                        .font(.system(size: 13, weight: .medium))
                                    Text(action.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 320)
            }
            .frame(width: 520)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 20)
            .padding(.top, 70)
        }
        .onExitCommand { store.isCommandPalettePresented = false }
    }
}

// MARK: - Disassembly Column Chooser Popover

private struct DisassemblyColumnsPopover: View {
    @Bindable var store: DebugStore

    var body: some View {
        let activeCount = DisassemblyColumn.orderedVisible(from: store.visibleDisassemblyColumns).count

        VStack(alignment: .leading, spacing: 8) {
            Text("Disassembly Columns")
                .font(.system(size: 12, weight: .semibold))

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                ForEach(DisassemblyColumn.allCases) { col in
                    let isOn = store.isDisassemblyColumnVisible(col)
                    Toggle(
                        col.title,
                        isOn: Binding(
                            get: { store.isDisassemblyColumnVisible(col) },
                            set: { store.setDisassemblyColumn(col, visible: $0) }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .disabled(isOn && activeCount <= 1)
                }
            }

            Divider()

            HStack(spacing: 8) {
                Button("Show All") {
                    store.showAllDisassemblyColumns()
                }
                .buttonStyle(.link)
                .font(.caption)

                Spacer()

                Button("Reset") {
                    store.resetDisassemblyColumns()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
        .padding(12)
        .frame(width: 195)
    }
}
