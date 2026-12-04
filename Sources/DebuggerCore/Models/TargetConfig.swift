import Foundation

/// Configuration used to initialize a session on any pluggable DebuggerBackend.
public struct TargetConnectionConfig: Codable, Sendable, Equatable {
    public enum TransportKind: String, Codable, Sendable, CaseIterable, Identifiable {
        case remoteTCP = "Remote TCP (QEMU / gdbserver)"
        case sshRemote = "SSH Remote GDB"
        case localProcess = "Local Executable"
        case mockFixture = "Mock Kernel Fixture"

        public var id: String { rawValue }
    }

    public var backendID: String
    public var transport: TransportKind
    public var gdbBinaryPath: String
    public var lldbBinaryPath: String
    public var executablePath: String
    public var executableArgs: String
    public var stopOnEntry: Bool
    public var host: String
    public var port: Int
    public var sshTarget: String
    public var symbolFilePath: String
    public var symbolTextOffset: Address?
    public var workingDirectory: String
    public var architecture: TargetArchitecture
    public var disassemblySyntax: DisassemblySyntax
    public var fixtureID: String
    public var useExtendedRemote: Bool

    public init(
        backendID: String = "gdb-mi3",
        transport: TransportKind = .remoteTCP,
        gdbBinaryPath: String = GDBPathDetector.defaultPath(),
        lldbBinaryPath: String = LLDBPathDetector.defaultPath(),
        executablePath: String = "",
        executableArgs: String = "",
        stopOnEntry: Bool = true,
        host: String = "127.0.0.1",
        port: Int = 1234,
        sshTarget: String = "",
        symbolFilePath: String = "",
        symbolTextOffset: Address? = nil,
        workingDirectory: String = "",
        architecture: TargetArchitecture = .aarch64,
        disassemblySyntax: DisassemblySyntax = .intel,
        fixtureID: String = "aarch64-kernel-boot",
        useExtendedRemote: Bool = false
    ) {
        self.backendID = backendID
        self.transport = transport
        self.gdbBinaryPath = gdbBinaryPath
        self.lldbBinaryPath = lldbBinaryPath
        self.executablePath = executablePath
        self.executableArgs = executableArgs
        self.stopOnEntry = stopOnEntry
        self.host = host
        self.port = port
        self.sshTarget = sshTarget
        self.symbolFilePath = symbolFilePath
        self.symbolTextOffset = symbolTextOffset
        self.workingDirectory = workingDirectory
        self.architecture = architecture
        self.disassemblySyntax = disassemblySyntax
        self.fixtureID = fixtureID
        self.useExtendedRemote = useExtendedRemote
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.backendID = try c.decodeIfPresent(String.self, forKey: .backendID) ?? "gdb-mi3"
        self.transport = try c.decodeIfPresent(TransportKind.self, forKey: .transport) ?? .remoteTCP
        self.gdbBinaryPath = try c.decodeIfPresent(String.self, forKey: .gdbBinaryPath) ?? GDBPathDetector.defaultPath()
        self.lldbBinaryPath = try c.decodeIfPresent(String.self, forKey: .lldbBinaryPath) ?? LLDBPathDetector.defaultPath()
        self.executablePath = try c.decodeIfPresent(String.self, forKey: .executablePath) ?? ""
        self.executableArgs = try c.decodeIfPresent(String.self, forKey: .executableArgs) ?? ""
        self.stopOnEntry = try c.decodeIfPresent(Bool.self, forKey: .stopOnEntry) ?? true
        self.host = try c.decodeIfPresent(String.self, forKey: .host) ?? "127.0.0.1"
        self.port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 1234
        self.sshTarget = try c.decodeIfPresent(String.self, forKey: .sshTarget) ?? ""
        self.symbolFilePath = try c.decodeIfPresent(String.self, forKey: .symbolFilePath) ?? ""
        self.symbolTextOffset = try c.decodeIfPresent(Address.self, forKey: .symbolTextOffset)
        self.workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory) ?? ""
        self.architecture = try c.decodeIfPresent(TargetArchitecture.self, forKey: .architecture) ?? .aarch64
        self.disassemblySyntax = try c.decodeIfPresent(DisassemblySyntax.self, forKey: .disassemblySyntax) ?? .intel
        self.fixtureID = try c.decodeIfPresent(String.self, forKey: .fixtureID) ?? "aarch64-kernel-boot"
        self.useExtendedRemote = try c.decodeIfPresent(Bool.self, forKey: .useExtendedRemote) ?? false
    }
}

public struct ConnectionTestCheck: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let label: String
    public let passed: Bool
    public let detail: String

    public init(label: String, passed: Bool, detail: String) {
        self.label = label
        self.passed = passed
        self.detail = detail
    }
}

public struct ConnectionTestResult: Sendable, Equatable {
    public let success: Bool
    public let summary: String
    public let checks: [ConnectionTestCheck]

    public init(success: Bool, summary: String, checks: [ConnectionTestCheck]) {
        self.success = success
        self.summary = summary
        self.checks = checks
    }
}

/// Discovers installed cross-GDB and GNU GDB binaries on macOS (Homebrew / PATH).
public enum GDBPathDetector {
    public static let candidateNames = [
        "aarch64-elf-gdb",
        "x86_64-elf-gdb",
        "arm-none-eabi-gdb",
        "riscv64-elf-gdb",
        "gdb-multiarch",
        "gdb"
    ]

    public static func discoverInstalledBinaries() -> [String] {
        let searchDirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin"
        ]
        var found: [String] = []
        let fm = FileManager.default
        for dir in searchDirs {
            for name in candidateNames {
                let path = "\(dir)/\(name)"
                if fm.isExecutableFile(atPath: path), !found.contains(path) {
                    found.append(path)
                }
            }
        }
        return found
    }

    public static func defaultPath() -> String {
        discoverInstalledBinaries().first ?? "/opt/homebrew/bin/aarch64-elf-gdb"
    }
}

/// Discovers installed LLDB Debug Adapter (`lldb-dap`) binaries on macOS (Command Line Tools / Xcode / Homebrew).
public enum LLDBPathDetector {
    public static let candidatePaths = [
        "/Library/Developer/CommandLineTools/usr/bin/lldb-dap",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/lldb-dap",
        "/opt/homebrew/opt/llvm/bin/lldb-dap",
        "/opt/homebrew/bin/lldb-dap",
        "/usr/local/opt/llvm/bin/lldb-dap",
        "/usr/local/bin/lldb-dap",
        "/usr/bin/lldb-dap"
    ]

    public static func discoverInstalledBinaries() -> [String] {
        let fm = FileManager.default
        var found: [String] = []
        for path in candidatePaths {
            if fm.isExecutableFile(atPath: path), !found.contains(path) {
                found.append(path)
            }
        }
        return found
    }

    public static func defaultPath() -> String {
        discoverInstalledBinaries().first ?? "/Library/Developer/CommandLineTools/usr/bin/lldb-dap"
    }
}

public struct SessionInfo: Sendable, Equatable {
    public let backendID: String
    public let targetTitle: String
    public let architecture: TargetArchitecture
    public let initialPC: Address?
    public let isRemote: Bool
    public let consolePrompt: String
    public let consoleTitle: String
    public let prefersSourceFirst: Bool

    public init(
        backendID: String,
        targetTitle: String,
        architecture: TargetArchitecture,
        initialPC: Address?,
        isRemote: Bool,
        consolePrompt: String? = nil,
        consoleTitle: String? = nil,
        prefersSourceFirst: Bool = false
    ) {
        self.backendID = backendID
        self.targetTitle = targetTitle
        self.architecture = architecture
        self.initialPC = initialPC
        self.isRemote = isRemote
        if let consolePrompt {
            self.consolePrompt = consolePrompt
        } else if backendID == "lldb-dap" {
            self.consolePrompt = "(lldb)"
        } else if backendID == "jdwp" {
            self.consolePrompt = "(jdwp)"
        } else {
            self.consolePrompt = "(gdb)"
        }
        if let consoleTitle {
            self.consoleTitle = consoleTitle
        } else if backendID == "lldb-dap" {
            self.consoleTitle = "LLDB Console"
        } else if backendID == "jdwp" {
            self.consoleTitle = "JDWP Console"
        } else {
            self.consoleTitle = "GDB Console"
        }
        self.prefersSourceFirst = prefersSourceFirst
    }
}

public struct SymbolModule: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let path: String
    public let baseAddress: Address?
    public let hasDebugSymbols: Bool

    public init(id: String = UUID().uuidString, name: String, path: String, baseAddress: Address?, hasDebugSymbols: Bool) {
        self.id = id
        self.name = name
        self.path = path
        self.baseAddress = baseAddress
        self.hasDebugSymbols = hasDebugSymbols
    }
}

public enum ConsoleStream: String, Sendable {
    case debugger
    case target
    case monitor
    case log
}

public enum BackendError: Error, LocalizedError, Sendable {
    case notConnected
    case alreadyConnected
    case launchFailed(String)
    case protocolError(String)
    case commandFailed(command: String, message: String)
    case unsupportedCapability(String)
    case cancelled
    case invalidAddress(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Debugger backend is not connected."
        case .alreadyConnected:
            return "Debugger backend is already connected."
        case .launchFailed(let detail):
            return "Failed to launch backend: \(detail)"
        case .protocolError(let detail):
            return "Backend protocol error: \(detail)"
        case .commandFailed(let cmd, let msg):
            return "Command '\(cmd)' failed: \(msg)"
        case .unsupportedCapability(let name):
            return "Active backend does not support \(name)."
        case .cancelled:
            return "Debugger operation was cancelled."
        case .invalidAddress(let raw):
            return "Invalid address: \(raw)"
        }
    }
}
