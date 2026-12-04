import SwiftUI
import AppKit
import DebuggerCore

/// Full-window welcome & connection hub shown at launch before an active target is connected.
public struct StartupConnectionView: View {
    @Bindable var store: DebugStore
    @State private var config: TargetConnectionConfig = TargetConnectionConfig()

    public init(store: DebugStore) {
        self.store = store
    }

    public var body: some View {
        ZStack {
            Color(NSColor.windowBackgroundColor)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Header
                HStack(spacing: 14) {
                    Image(systemName: "ant.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(Color.accentColor)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("gdb-ui")
                            .font(.title2.weight(.semibold))
                        Text("Multi-Architecture & Polyglot Debugger Workbench")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if store.status == .connecting {
                        ProgressView()
                            .controlSize(.small)
                        Text("Connecting…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.6))

                Divider()

                BackendConnectionForm(store: store, config: $config)

                Divider()

                // Footer Bar
                HStack(spacing: 12) {
                    if let testResult = store.lastTestResult {
                        HStack(spacing: 6) {
                            Image(systemName: testResult.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(testResult.success ? .green : .orange)
                            Text(testResult.summary)
                                .font(.caption)
                                .lineLimit(1)
                        }
                    } else if case .error(let err) = store.status {
                        HStack(spacing: 6) {
                            Image(systemName: "xmark.octagon.fill")
                                .foregroundStyle(.red)
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineLimit(1)
                        }
                    }

                    Spacer()

                    if selectedProfile?.supportsTestConnection ?? true {
                        Button("Test Connection") {
                            store.testConnection(config: config)
                        }
                        .disabled(store.isTestingConnection || store.status == .connecting)
                    }

                    Button("Connect") {
                        store.connect(with: config)
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(store.status == .connecting)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
            }
            .frame(maxWidth: 820, maxHeight: 620)
            .background(Color(NSColor.windowBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.25), radius: 20, y: 8)
            .padding(28)
        }
        .onAppear {
            self.config = store.connectionConfig
        }
    }

    private var selectedProfile: AdapterDriverProfile? {
        store.profiles.first { $0.id == config.backendID } ?? store.profiles.first
    }
}

/// Modal Connection & Configuration Sheet accessible from toolbar / menu.
public struct ConnectionSheet: View {
    @Bindable var store: DebugStore
    @Environment(\.dismiss) private var dismiss
    @State private var config: TargetConnectionConfig = TargetConnectionConfig()

    public init(store: DebugStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "cable.connector")
                    .foregroundStyle(Color.accentColor)
                Text("Driver & Connection Configuration")
                    .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            Divider()

            BackendConnectionForm(store: store, config: $config)
                .frame(minWidth: 740, minHeight: 460)

            Divider()

            HStack(spacing: 12) {
                if let test = store.lastTestResult {
                    HStack(spacing: 6) {
                        Image(systemName: test.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(test.success ? .green : .orange)
                        Text(test.summary)
                            .font(.caption)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if selectedProfile?.supportsTestConnection ?? true {
                    Button("Test Connection") {
                        store.testConnection(config: config)
                    }
                    .disabled(store.isTestingConnection)
                }
                Button("Cancel") { dismiss() }
                Button("Connect") {
                    store.connect(with: config)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .onAppear {
            self.config = store.connectionConfig
        }
    }

    private var selectedProfile: AdapterDriverProfile? {
        store.profiles.first { $0.id == config.backendID } ?? store.profiles.first
    }
}

/// Declarative, schema-driven connection form rendered solely from `AdapterDriverProfile` descriptors.
public struct BackendConnectionForm: View {
    @Bindable var store: DebugStore
    @Binding var config: TargetConnectionConfig

    public init(store: DebugStore, config: Binding<TargetConnectionConfig>) {
        self.store = store
        self._config = config
    }

    private var profiles: [AdapterDriverProfile] {
        store.profiles
    }

    private var activeProfile: AdapterDriverProfile? {
        profiles.first { $0.id == config.backendID } ?? profiles.first
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 1. Driver Selector Strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(profiles) { profile in
                        Button {
                            config = store.savedConfig(forBackendID: profile.id)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: profile.iconSystemName)
                                    .font(.title3)
                                    .foregroundStyle(config.backendID == profile.id ? Color.accentColor : .secondary)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.displayName)
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(profile.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(config.backendID == profile.id ? Color.accentColor.opacity(0.14) : Color(NSColor.controlBackgroundColor))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(config.backendID == profile.id ? Color.accentColor : Color.secondary.opacity(0.2), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(14)
            }
            .background(Color(NSColor.controlBackgroundColor).opacity(0.35))

            Divider()

            // 2. Schema-Driven Form Body
            ScrollView {
                if let profile = activeProfile {
                    VStack(alignment: .leading, spacing: 14) {
                        if profile.supportedTransports.count > 1 {
                            GroupBox("Transport Mode") {
                                Picker("Transport", selection: transportBinding(for: profile)) {
                                    ForEach(profile.supportedTransports) { preset in
                                        Text(preset.label).tag(preset.transport)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .padding(4)
                            }
                        } else if let only = profile.supportedTransports.first, let help = only.helpText {
                            Text(help)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                        }

                        ForEach(groupedSections(for: profile), id: \.section) { group in
                            GroupBox(group.section) {
                                VStack(alignment: .leading, spacing: 10) {
                                    ForEach(group.fields) { field in
                                        SchemaFieldRow(
                                            field: field,
                                            value: binding(for: field, in: profile),
                                            onPickFile: { pickPath(isDirectory: false) },
                                            onPickDirectory: { pickPath(isDirectory: true) }
                                        )
                                    }
                                }
                                .padding(6)
                            }
                        }

                        if let test = store.lastTestResult {
                            GroupBox("Preflight Diagnostics") {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(test.checks) { check in
                                        HStack(spacing: 8) {
                                            Image(systemName: check.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                                .foregroundStyle(check.passed ? .green : .red)
                                            Text(check.label)
                                                .font(.caption.weight(.semibold))
                                            Spacer()
                                            Text(check.detail)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .textSelection(.enabled)
                                        }
                                    }
                                }
                                .padding(6)
                            }
                        }
                    }
                    .padding(16)
                } else {
                    Text("No debugger drivers registered.")
                        .foregroundStyle(.secondary)
                        .padding(24)
                }
            }
        }
    }

    // MARK: - Declarative Schema Bindings

    private func transportBinding(for profile: AdapterDriverProfile) -> Binding<TargetConnectionConfig.TransportKind> {
        Binding(
            get: { config.transport },
            set: { newTransport in
                var values = profile.fieldValues(from: config)
                values[AdapterDriverProfile.FieldKey.architecture] = .string(config.architecture.rawValue)
                config = profile.buildConnectionConfig(transport: newTransport, values: values)
            }
        )
    }

    private func binding(for field: ConfigFieldDescriptor, in profile: AdapterDriverProfile) -> Binding<ConfigFieldValue> {
        Binding(
            get: {
                profile.fieldValues(from: config)[field.id] ?? field.defaultValue
            },
            set: { newValue in
                var values = profile.fieldValues(from: config)
                values[field.id] = newValue
                config = profile.buildConnectionConfig(transport: config.transport, values: values)
            }
        )
    }

    private struct SectionGroup {
        let section: String
        let fields: [ConfigFieldDescriptor]
    }

    private func groupedSections(for profile: AdapterDriverProfile) -> [SectionGroup] {
        let visible = profile.fields.filter { field in
            field.visibleWhen?.matches(transport: config.transport) ?? true
        }
        var order: [String] = []
        var grouped: [String: [ConfigFieldDescriptor]] = [:]
        for field in visible {
            if grouped[field.section] == nil {
                order.append(field.section)
                grouped[field.section] = []
            }
            grouped[field.section]?.append(field)
        }
        return order.compactMap { name in
            grouped[name].map { SectionGroup(section: name, fields: $0) }
        }
    }

    private func pickPath(isDirectory: Bool) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !isDirectory
        panel.canChooseDirectories = isDirectory
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK else { return nil }
        return panel.url?.path
    }
}

private struct SchemaFieldRow: View {
    let field: ConfigFieldDescriptor
    @Binding var value: ConfigFieldValue
    let onPickFile: () -> String?
    let onPickDirectory: () -> String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch field.kind {
            case .toggle:
                Toggle(field.label, isOn: Binding(
                    get: { value.boolValue },
                    set: { value = .bool($0) }
                ))
                .font(.caption)

            case .picker:
                HStack(spacing: 8) {
                    Text(field.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 150, alignment: .trailing)
                    Picker("", selection: Binding(
                        get: { value.stringValue },
                        set: { value = .string($0) }
                    )) {
                        ForEach(field.options) { opt in
                            Text(opt.label).tag(opt.value)
                        }
                    }
                    .labelsHidden()
                }

            case .integer:
                HStack(spacing: 8) {
                    Text(field.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 150, alignment: .trailing)
                    TextField(field.placeholder, text: Binding(
                        get: { value.intValue.map(String.init) ?? value.stringValue },
                        set: { raw in
                            if let parsed = Int(raw.trimmingCharacters(in: .whitespaces)) {
                                value = .int(parsed)
                            } else if raw.isEmpty {
                                value = .int(0)
                            }
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: 140)
                    Spacer()
                }

            case .text:
                HStack(spacing: 8) {
                    Text(field.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 150, alignment: .trailing)
                    TextField(field.placeholder, text: Binding(
                        get: { value.stringValue },
                        set: { value = .string($0) }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                }

            case .filePath, .executablePath, .directoryPath:
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(field.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 150, alignment: .trailing)
                        TextField(field.placeholder, text: Binding(
                            get: { value.stringValue },
                            set: { value = .string($0) }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        Button("Browse…") {
                            let picked = (field.kind == .directoryPath) ? onPickDirectory() : onPickFile()
                            if let picked {
                                value = .string(picked)
                            }
                        }
                        .controlSize(.small)
                    }

                    if !field.detectedCandidates.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                Spacer().frame(width: 150)
                                ForEach(field.detectedCandidates, id: \.self) { cand in
                                    Button((cand as NSString).lastPathComponent) {
                                        value = .string(cand)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .help(cand)
                                }
                            }
                        }
                    }
                }
            }

            if let help = field.helpText, !help.isEmpty {
                Text(help)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 158)
            }
        }
    }
}
