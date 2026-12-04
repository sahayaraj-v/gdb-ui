import SwiftUI
import AppKit
import Observation
import DebuggerCore

/// Full-window startup launcher shown when disconnected so the user picks a backend & tests GDB before starting.
public struct StartupConnectionView: View {
    @Bindable var store: DebugStore
    @State private var config: TargetConnectionConfig = TargetConnectionConfig()

    public init(store: DebugStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Header
                HStack(spacing: 14) {
                    if let appIcon = NSApplication.shared.applicationIconImage {
                        Image(nsImage: appIcon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 52, height: 52)
                    } else {
                        Image(systemName: "ladybug.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(Color.accentColor)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("gdb-ui")
                            .font(.largeTitle.bold())
                        Text("Select a debugger backend, configure your connection, and test before launching.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                // Connection error banner if previous connect attempt failed
                if case .error(let message) = store.status {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(message)
                            .font(.system(size: 12.5))
                            .textSelection(.enabled)
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.red.opacity(0.14))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.4)))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                BackendConnectionForm(store: store, config: $config)

                // Action Footer
                HStack(spacing: 12) {
                    Button {
                        Task { await store.testConnection(config: config) }
                    } label: {
                        HStack(spacing: 6) {
                            if store.isTestingConnection {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "checkmark.shield")
                            }
                            Text(store.isTestingConnection ? "Testing…" : "Test Connection")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isTestingConnection || store.status == .connecting)

                    Spacer()

                    Button {
                        Task { await store.connect(config: config) }
                    } label: {
                        HStack(spacing: 6) {
                            if store.status == .connecting {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "bolt.horizontal.fill")
                            }
                            Text(store.status == .connecting ? "Connecting…" : "Connect")
                        }
                        .padding(.horizontal, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.isTestingConnection || store.status == .connecting)
                }
            }
            .padding(28)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            config = store.connectionConfig
        }
    }
}

/// Modal sheet for switching backends or reconnecting while a workspace is open (Cmd+Shift+C).
public struct ConnectionSheet: View {
    @Bindable var store: DebugStore
    @State private var config: TargetConnectionConfig = TargetConnectionConfig()

    public init(store: DebugStore) {
        self.store = store
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Backend & Connection Configuration")
                .font(.title2.bold())

            ScrollView {
                BackendConnectionForm(store: store, config: $config)
            }
            .frame(maxHeight: 460)

            HStack(spacing: 10) {
                Button {
                    Task { await store.testConnection(config: config) }
                } label: {
                    HStack(spacing: 6) {
                        if store.isTestingConnection {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.shield")
                        }
                        Text(store.isTestingConnection ? "Testing…" : "Test Connection")
                    }
                }
                .disabled(store.isTestingConnection || store.status == .connecting)

                if store.status.isConnected {
                    Button("Disconnect", role: .destructive) {
                        Task { await store.disconnect(killTarget: false) }
                        store.isConnectionSheetPresented = false
                    }
                }

                Spacer()

                Button("Cancel") {
                    store.isConnectionSheetPresented = false
                }

                Button("Connect") {
                    store.isConnectionSheetPresented = false
                    Task { await store.connect(config: config) }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(store.isTestingConnection || store.status == .connecting)
            }
        }
        .padding(20)
        .frame(width: 600)
        .onAppear {
            config = store.connectionConfig
            store.lastTestResult = nil
        }
    }
}

/// Shared form allowing selection between GDB/MI3 and Mock backends, binary browsing, and test diagnostics.
public struct BackendConnectionForm: View {
    @Bindable var store: DebugStore
    @Binding var config: TargetConnectionConfig
    @State private var detectedBinaries: [String] = []
    @State private var detectedLLDBBinaries: [String] = []

    public init(store: DebugStore, config: Binding<TargetConnectionConfig>) {
        self.store = store
        self._config = config
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // 1. Backend Picker Cards
            VStack(alignment: .leading, spacing: 8) {
                Text("1. Debugger Backend")
                    .font(.headline)

                HStack(spacing: 12) {
                    ForEach(store.registry.allDescriptors()) { desc in
                        let isSelected = config.backendID == desc.id
                        Button {
                            config.backendID = desc.id
                            if desc.id == "mock" {
                                config.transport = .mockFixture
                            } else if desc.id == "lldb-dap" {
                                config.transport = .localProcess
                            } else if desc.id == "jdwp" {
                                config.transport = .remoteTCP
                                if config.port == 1234 { config.port = 5005 }
                                config.architecture = .jvm
                            } else if config.transport == .mockFixture || config.transport == .localProcess {
                                config.transport = .remoteTCP
                            }
                            store.lastTestResult = nil
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Image(systemName: desc.iconSystemName)
                                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                    Text(desc.displayName)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                Text(desc.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(isSelected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: isSelected ? 1.5 : 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // 2. Backend-Specific Settings
            VStack(alignment: .leading, spacing: 8) {
                Text("2. Connection Configuration")
                    .font(.headline)

                Form {
                    if config.backendID == "mock" {
                        Picker("Mock Kernel Fixture", selection: $config.fixtureID) {
                            Text("QEMU AArch64 Kernel (MMU Page Table Setup)").tag("aarch64-kernel-boot")
                            Text("QEMU x86-64 Kernel (Page Fault Handler)").tag("x86_64-kernel-paging")
                        }
                        .onChange(of: config.fixtureID) { _, newValue in
                            config.architecture = (newValue == "x86_64-kernel-paging") ? .x86_64 : .aarch64
                            store.lastTestResult = nil
                        }
                    } else if config.backendID == "jdwp" {
                        HStack {
                            TextField("JVM Host", text: $config.host)
                                .font(.system(size: 12, design: .monospaced))
                            TextField("JDWP Port", value: $config.port, format: .number)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(width: 100)
                        }

                        HStack(spacing: 6) {
                            TextField("Java Source Root (e.g. /path/to/project/src)", text: $config.workingDirectory)
                                .font(.system(size: 12, design: .monospaced))
                            Button("Browse…") {
                                if let chosen = pickDirectory(title: "Select Java Source Folder") {
                                    config.workingDirectory = chosen
                                }
                            }
                        }

                        Text("Start target JVM with: java -agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=*:\(config.port) Main")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } else if config.backendID == "lldb-dap" {
                        HStack(spacing: 6) {
                            TextField("Mach-O Executable (e.g. /path/to/hello)", text: $config.executablePath)
                                .font(.system(size: 12, design: .monospaced))
                            Button("Browse…") {
                                if let chosen = pickFile(title: "Select Mach-O Executable") {
                                    config.executablePath = chosen
                                }
                            }
                        }

                        TextField("Program Arguments (optional)", text: $config.executableArgs)
                            .font(.system(size: 12, design: .monospaced))

                        HStack(spacing: 6) {
                            TextField("Working Directory (optional)", text: $config.workingDirectory)
                                .font(.system(size: 12, design: .monospaced))
                            Button("Browse…") {
                                if let chosen = pickDirectory(title: "Select Working Directory") {
                                    config.workingDirectory = chosen
                                }
                            }
                        }

                        HStack(spacing: 6) {
                            TextField("lldb-dap Binary Path", text: $config.lldbBinaryPath)
                                .font(.system(size: 12, design: .monospaced))
                            if !detectedLLDBBinaries.isEmpty {
                                Menu("Detected") {
                                    ForEach(detectedLLDBBinaries, id: \.self) { path in
                                        Button(path) { config.lldbBinaryPath = path }
                                    }
                                }
                                .frame(width: 96)
                            }
                            Button("Browse…") {
                                if let chosen = pickFile(title: "Select lldb-dap Executable") {
                                    config.lldbBinaryPath = chosen
                                }
                            }
                        }

                        Toggle("Stop on entry (pause before running)", isOn: $config.stopOnEntry)
                    } else {
                        Picker("Transport", selection: $config.transport) {
                            Text("Remote TCP (QEMU / gdbserver)").tag(TargetConnectionConfig.TransportKind.remoteTCP)
                            Text("SSH Remote GDB").tag(TargetConnectionConfig.TransportKind.sshRemote)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                TextField("GDB Binary Path", text: $config.gdbBinaryPath)
                                    .font(.system(size: 12, design: .monospaced))
                                if !detectedBinaries.isEmpty {
                                    Menu("Detected") {
                                        ForEach(detectedBinaries, id: \.self) { path in
                                            Button(path) { config.gdbBinaryPath = path }
                                        }
                                    }
                                    .frame(width: 96)
                                }
                                Button("Browse…") {
                                    if let chosen = pickFile(title: "Select GDB Executable") {
                                        config.gdbBinaryPath = chosen
                                    }
                                }
                            }
                        }

                        if config.transport == .sshRemote {
                            TextField("SSH Target (e.g. user@linux-vm)", text: $config.sshTarget)
                                .font(.system(size: 12, design: .monospaced))
                        }

                        HStack {
                            TextField("Remote Host", text: $config.host)
                                .font(.system(size: 12, design: .monospaced))
                            TextField("Port", value: $config.port, format: .number)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(width: 100)
                        }

                        HStack(spacing: 6) {
                            TextField("ELF Symbol File (optional)", text: $config.symbolFilePath)
                                .font(.system(size: 12, design: .monospaced))
                            Button("Browse…") {
                                if let chosen = pickFile(title: "Select ELF Symbol File") {
                                    config.symbolFilePath = chosen
                                }
                            }
                        }

                        Picker("Target Architecture", selection: $config.architecture) {
                            ForEach([TargetArchitecture.aarch64, .x86_64, .x86_32, .x86_16, .riscv64, .arm32, .unknown]) { arch in
                                Text(arch.displayName).tag(arch)
                            }
                        }

                        if config.architecture == .x86_64 || config.architecture == .x86_32 || config.architecture == .x86_16 {
                            Picker("Disassembly Syntax", selection: $config.disassemblySyntax) {
                                ForEach(DisassemblySyntax.allCases) { syn in
                                    Text(syn.displayName).tag(syn)
                                }
                            }
                            .pickerStyle(.segmented)
                        }

                        Toggle("Use extended-remote protocol", isOn: $config.useExtendedRemote)
                    }
                }
                .formStyle(.grouped)
            }

            // 3. Test Connection Diagnostic Card
            if let result = store.lastTestResult {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(result.success ? .green : .red)
                        Text(result.summary)
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                    }

                    ForEach(result.checks) { check in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: check.passed ? "checkmark" : "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(check.passed ? .green : .red)
                                .frame(width: 14)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(check.label)
                                    .font(.system(size: 11.5, weight: .semibold))
                                Text(check.detail)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .padding(12)
                .background((result.success ? Color.green : Color.red).opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke((result.success ? Color.green : Color.red).opacity(0.35))
                )
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .onAppear {
            detectedBinaries = GDBPathDetector.discoverInstalledBinaries()
            detectedLLDBBinaries = LLDBPathDetector.discoverInstalledBinaries()
        }
    }

    private func pickFile(title: String) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private func pickDirectory(title: String) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}
