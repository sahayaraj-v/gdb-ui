import SwiftUI
import AppKit
import DebuggerCore
import DebuggerUI
import BackendMock
import BackendGDBMI3
import BackendLLDB
import BackendJDWP

@main
struct GDBUIApp: App {
    @State private var store: DebugStore
    @State private var didAutoConnect: Bool = false
    private let autoConnectConfig: TargetConnectionConfig?

    init() {
        let cli = LaunchArguments.parse(CommandLine.arguments)
        if cli.showHelp {
            print(LaunchArguments.usage)
            Foundation.exit(0)
        }

        if let iconURL = Bundle.module.url(forResource: "AppIcon", withExtension: "png"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = icon
        }

        let registry = BackendRegistry()
        registry.register(GDBMI3Backend.descriptor)
        registry.register(LLDBBackend.descriptor)
        registry.register(JDWPBackend.descriptor)
        registry.register(MockBackend.descriptor)

        let debugStore = DebugStore(registry: registry)
        let mergedConfig = cli.apply(to: debugStore.connectionConfig)
        debugStore.connectionConfig = mergedConfig

        if cli.backendID != nil {
            self.autoConnectConfig = mergedConfig
        } else {
            self.autoConnectConfig = nil
        }

        _store = State(initialValue: debugStore)
    }

    var body: some Scene {
        WindowGroup("gdb-ui") {
            MainWindowView(store: store)
                .preferredColorScheme(.dark)
                .task {
                    // Ensure native foreground activation when launched via `swift run GDBUIApp`
                    NSApplication.shared.setActivationPolicy(.regular)
                    NSApplication.shared.activate(ignoringOtherApps: true)

                    if !didAutoConnect, let config = autoConnectConfig {
                        didAutoConnect = true
                        await store.connect(config: config)
                    }
                }
        }
        .commands {
            CommandMenu("Debug") {
                Button("Connect / Switch Backend…") { store.isConnectionSheetPresented = true }
                    .keyboardShortcut("c", modifiers: [.command, .shift])

                Divider()

                Button("Continue") { store.continueExecution() }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(!store.status.isConnected)

                Button("Pause") { store.interrupt() }
                    .keyboardShortcut(".", modifiers: [.command])
                    .disabled(store.status != .running)

                Divider()

                Button("Step Over (Source)") { store.stepOver(granularity: .sourceLine) }
                    .keyboardShortcut("'", modifiers: [.command])
                    .disabled(!store.status.isPaused)

                Button("Step Into (Source)") { store.stepInto(granularity: .sourceLine) }
                    .keyboardShortcut(";", modifiers: [.command])
                    .disabled(!store.status.isPaused)

                Button("Step Over Instruction (ni)") { store.stepOver(granularity: .instruction) }
                    .keyboardShortcut("'", modifiers: [.command, .option])
                    .disabled(!store.status.isPaused)

                Button("Step Into Instruction (si)") { store.stepInto(granularity: .instruction) }
                    .keyboardShortcut(";", modifiers: [.command, .option])
                    .disabled(!store.status.isPaused)
            }

            CommandMenu("View") {
                Button("Command Palette…") { store.isCommandPalettePresented.toggle() }
                    .keyboardShortcut("k", modifiers: [.command])

                Divider()

                Button("Source-First Perspective") { store.perspective = .sourceFirst }
                    .keyboardShortcut("1", modifiers: [.command])
                Button("Hybrid Source + Disassembly") { store.perspective = .hybrid }
                    .keyboardShortcut("2", modifiers: [.command])
                Button("Low-Level 4-Pane Perspective") { store.perspective = .reversing }
                    .keyboardShortcut("3", modifiers: [.command])

                Divider()

                Menu("Disassembly Columns") {
                    let activeCount = DisassemblyColumn.orderedVisible(from: store.visibleDisassemblyColumns).count
                    ForEach(DisassemblyColumn.allCases) { col in
                        let isOn = store.isDisassemblyColumnVisible(col)
                        Toggle(
                            col.title,
                            isOn: Binding(
                                get: { store.isDisassemblyColumnVisible(col) },
                                set: { store.setDisassemblyColumn(col, visible: $0) }
                            )
                        )
                        .disabled(isOn && activeCount <= 1)
                    }

                    Divider()

                    Button("Show All Columns") { store.showAllDisassemblyColumns() }
                    Button("Reset Default Columns") { store.resetDisassemblyColumns() }
                }

                Divider()

                Button("Navigate Back") { store.navigateBack() }
                    .keyboardShortcut("[", modifiers: [.command])
                    .disabled(!store.navigationHistory.canGoBack)
                Button("Navigate Forward") { store.navigateForward() }
                    .keyboardShortcut("]", modifiers: [.command])
                    .disabled(!store.navigationHistory.canGoForward)
            }
        }
    }
}
