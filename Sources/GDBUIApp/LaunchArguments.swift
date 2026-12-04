import Foundation
import DebuggerCore

struct LaunchArguments {
    var showHelp: Bool = false
    var backendID: String?
    var gdbBinaryPath: String?
    var lldbBinaryPath: String?
    var executablePath: String?
    var executableArgs: String?
    var stopOnEntry: Bool?
    var host: String?
    var port: Int?
    var sshTarget: String?
    var symbolFilePath: String?
    var symbolTextOffset: Address?
    var workingDirectory: String?
    var architecture: TargetArchitecture?
    var disassemblySyntax: DisassemblySyntax?
    var fixtureID: String?
    var useExtendedRemote: Bool?

    static let usage: String = """
    Usage: GDBUIApp [options]

    Backend Selection (auto-connects when --backend is provided; otherwise opens the connection window):
      -b, --backend <id>         Backend to connect with: gdb-mi3 (or gdb), lldb-dap (or lldb), jdwp (or java), mock

    LLDB (macOS Mach-O / arm64) Options:
      -e, --exec, --program <p>  Path to local Mach-O executable (e.g. ./hello)
          --args <string>        Target program arguments (quoted string)
          --lldb <path>          Path to lldb-dap binary
          --stop-on-entry        Pause immediately on process entry (default)
          --no-stop-on-entry     Run immediately without pausing on entry

    JDWP (Java / JVM) Options:
          --host <host>          JVM host (default: 127.0.0.1)
          --port <port>          JDWP port (default: 5005)
          --target <host:port>   Shorthand for --host and --port
          --cwd <dir>            Java source root directory

    GDB/MI3 Options:
          --gdb <path>           Path to GDB binary (e.g. /opt/homebrew/bin/x86_64-elf-gdb)
          --host <host>          Remote GDB host (default: saved config or 127.0.0.1)
          --port <port>          Remote GDB port (default: saved config or 1234)
          --target <host:port>   Shorthand for --host and --port
          --ssh <user@host>      Use SSH remote GDB transport
      -s, --symbols, --elf <p>   Path to ELF symbol file
          --offset <hex>         Optional symbol text load offset (e.g. 0xffffffff80000000)
          --arch <arch>          Target architecture: aarch64, x86_64, x86_32, x86_16, riscv64, arm32, jvm, auto
          --syntax <flavor>      x86 disassembly syntax: intel, att
          --extended-remote      Use GDB extended-remote protocol
          --cwd <dir>            Working directory / source search root

    Mock Backend Options:
          --fixture <id>         Mock fixture: aarch64-kernel-boot, x86_64-kernel-paging

    General:
      -h, --help                 Show this help message and exit
    """

    static func parse(_ argv: [String]) -> LaunchArguments {
        var parsed = LaunchArguments()
        var i = 1 // skip executable path

        func nextValue(_ inlineValue: String?) -> String? {
            if let inlineValue { return inlineValue }
            guard i + 1 < argv.count else { return nil }
            i += 1
            return argv[i]
        }

        while i < argv.count {
            let raw = argv[i]
            let flag: String
            let inlineValue: String?
            if raw.hasPrefix("--"), let eq = raw.firstIndex(of: "=") {
                flag = String(raw[..<eq])
                inlineValue = String(raw[raw.index(after: eq)...])
            } else {
                flag = raw
                inlineValue = nil
            }

            switch flag {
            case "-h", "--help":
                parsed.showHelp = true

            case "-b", "--backend":
                if let val = nextValue(inlineValue) {
                    parsed.backendID = normalizeBackendID(val)
                }

            case "--gdb":
                parsed.gdbBinaryPath = nextValue(inlineValue)

            case "--lldb":
                parsed.lldbBinaryPath = nextValue(inlineValue)

            case "-e", "--exec", "--program":
                parsed.executablePath = nextValue(inlineValue)

            case "--args":
                parsed.executableArgs = nextValue(inlineValue)

            case "--stop-on-entry":
                parsed.stopOnEntry = true

            case "--no-stop-on-entry":
                parsed.stopOnEntry = false

            case "--host":
                parsed.host = nextValue(inlineValue)

            case "--port":
                if let val = nextValue(inlineValue), let p = Int(val) {
                    parsed.port = p
                }

            case "--target":
                if let val = nextValue(inlineValue) {
                    let parts = val.split(separator: ":", maxSplits: 1)
                    if parts.count == 2, let p = Int(parts[1]) {
                        parsed.host = String(parts[0])
                        parsed.port = p
                    } else if !val.isEmpty {
                        parsed.host = val
                    }
                }

            case "--ssh":
                parsed.sshTarget = nextValue(inlineValue)

            case "-s", "--symbols", "--elf":
                parsed.symbolFilePath = nextValue(inlineValue)

            case "--offset":
                if let val = nextValue(inlineValue) {
                    parsed.symbolTextOffset = Address(hexString: val)
                }

            case "--cwd":
                parsed.workingDirectory = nextValue(inlineValue)

            case "--arch":
                if let val = nextValue(inlineValue) {
                    parsed.architecture = parseArchitecture(val)
                }

            case "--syntax":
                if let val = nextValue(inlineValue)?.lowercased() {
                    if val == "intel" { parsed.disassemblySyntax = .intel }
                    else if val == "att" || val == "at&t" { parsed.disassemblySyntax = .att }
                }

            case "--extended-remote":
                parsed.useExtendedRemote = true

            case "--fixture":
                parsed.fixtureID = nextValue(inlineValue)

            default:
                break
            }

            i += 1
        }

        return parsed
    }

    func apply(to base: TargetConnectionConfig) -> TargetConnectionConfig {
        var config = base

        if let backendID {
            config.backendID = backendID
            if backendID == "mock" {
                config.transport = .mockFixture
            } else if backendID == "lldb-dap" {
                config.transport = .localProcess
            } else if backendID == "jdwp" {
                config.transport = .remoteTCP
                if port == nil && config.port == 1234 {
                    config.port = 5005
                }
                if architecture == nil {
                    config.architecture = .jvm
                }
            } else if config.transport == .mockFixture || config.transport == .localProcess {
                config.transport = .remoteTCP
            }
        }

        if let gdbBinaryPath { config.gdbBinaryPath = gdbBinaryPath }
        if let lldbBinaryPath { config.lldbBinaryPath = lldbBinaryPath }
        if let executablePath { config.executablePath = executablePath }
        if let executableArgs { config.executableArgs = executableArgs }
        if let stopOnEntry { config.stopOnEntry = stopOnEntry }
        if let host { config.host = host }
        if let port { config.port = port }
        if let sshTarget, !sshTarget.isEmpty {
            config.sshTarget = sshTarget
            config.transport = .sshRemote
        }
        if let symbolFilePath { config.symbolFilePath = symbolFilePath }
        if let symbolTextOffset { config.symbolTextOffset = symbolTextOffset }
        if let workingDirectory { config.workingDirectory = workingDirectory }
        if let fixtureID {
            config.fixtureID = fixtureID
            if architecture == nil {
                config.architecture = (fixtureID == "x86_64-kernel-paging") ? .x86_64 : .aarch64
            }
        }
        if let architecture { config.architecture = architecture }
        if let disassemblySyntax { config.disassemblySyntax = disassemblySyntax }
        if let useExtendedRemote { config.useExtendedRemote = useExtendedRemote }

        return config
    }

    private static func normalizeBackendID(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "gdb", "mi3", "gdb-mi3", "gdbmi3":
            return "gdb-mi3"
        case "lldb", "lldb-dap", "dap", "macho", "mach-o":
            return "lldb-dap"
        case "jdwp", "java", "jvm":
            return "jdwp"
        case "mock":
            return "mock"
        default:
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func parseArchitecture(_ raw: String) -> TargetArchitecture {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "auto", "unknown": return .unknown
        case "x86_32", "x86-32", "i386": return .x86_32
        case "x86_16", "x86-16", "i8086": return .x86_16
        case "jvm", "java", "bytecode": return .jvm
        default: return TargetArchitecture.fromGDBString(lower)
        }
    }
}
