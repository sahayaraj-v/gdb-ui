import SwiftUI
import AppKit
import DebuggerCore
import DebuggerUI
import BackendMock
import BackendGDBMI3
import BackendLLDB
import BackendJDWP

final class GDBUIAppDelegate: NSObject, NSApplicationDelegate {
    private var windowObserver: NSObjectProtocol?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        for window in NSApplication.shared.windows {
            window.tabbingMode = .disallowed
        }
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { note in
            MainActor.assumeIsolated {
                (note.object as? NSWindow)?.tabbingMode = .disallowed
            }
        }
    }
}

@main
struct GDBUI: App {
    @NSApplicationDelegateAdaptor(GDBUIAppDelegate.self) private var appDelegate
    @State private var store: DebugStore
    @State private var didAutoConnect: Bool = false
    private let autoConnectConfig: TargetConnectionConfig?

    init() {
        NSWindow.allowsAutomaticWindowTabbing = false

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
        Window("gdb-ui", id: "main") {
            MainWindowView(store: store)
                .preferredColorScheme(.dark)
                .task {
                    // Ensure native foreground activation when launched via `swift run GDBUI`
                    NSWindow.allowsAutomaticWindowTabbing = false
                    NSApplication.shared.setActivationPolicy(.regular)
                    NSApplication.shared.activate(ignoringOtherApps: true)

                    if !didAutoConnect, let config = autoConnectConfig {
                        didAutoConnect = true
                        await store.connect(config: config)
                    }
                }
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About gdb-ui") {
                    showAboutPanel()
                }
            }

            CommandGroup(replacing: .newItem) {}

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

    @MainActor
    private func showAboutPanel() {
        let info = Bundle.main.infoDictionary
        let shortVersion = (info?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
        let buildVersion = (info?["CFBundleVersion"] as? String) ?? shortVersion

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 3

        let creditsText = """
        Native macOS Source-First & Low-Level Debugger Frontend

        Backends: GDB/MI3 · LLDB DAP · JDWP · Mock Kernel
        Architectures: AArch64 · x86-64 · x86 · RISC-V · ARM32 · JVM Bytecode

        https://github.com/sahayaraj-v/gdb-ui
        """
        let credits = NSAttributedString(
            string: creditsText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph
            ]
        )

        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "gdb-ui",
            .applicationVersion: shortVersion,
            .version: buildVersion,
            .credits: credits
        ]
        if let icon = NSApplication.shared.applicationIconImage {
            options[.applicationIcon] = icon
        }

        NSApplication.shared.activate(ignoringOtherApps: true)
        NSApplication.shared.orderFrontStandardAboutPanel(options: options)
    }
}
