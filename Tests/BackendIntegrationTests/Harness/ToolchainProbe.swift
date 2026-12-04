import Foundation
import XCTest
import DebuggerCore

enum ToolchainProbe {

    struct CommandOutput {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    static func runSync(
        executable: String,
        arguments: [String] = [],
        workingDirectory: String? = nil,
        timeoutSeconds: Double = 20.0
    ) throws -> CommandOutput {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let cwd = workingDirectory, !cwd.isEmpty {
            proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
            throw NSError(domain: "ToolchainProbe", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Command timed out: \(executable) \(arguments.joined(separator: " "))"
            ])
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return CommandOutput(
            exitCode: proc.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }

    static func findExecutable(named names: [String], extraPaths: [String] = []) -> String? {
        let fm = FileManager.default
        for p in extraPaths where fm.isExecutableFile(atPath: p) {
            return p
        }
        let pathDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        let standardDirs = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        for dir in (pathDirs + standardDirs) {
            for name in names {
                let candidate = (dir as NSString).appendingPathComponent(name)
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    static func javaHomePaths(binary: String) -> [String] {
        var paths: [String] = []
        if let javaHome = ProcessInfo.processInfo.environment["JAVA_HOME"], !javaHome.isEmpty {
            paths.append((javaHome as NSString).appendingPathComponent("bin/\(binary)"))
        }
        // Check macOS `/usr/libexec/java_home` cleanly
        if FileManager.default.isExecutableFile(atPath: "/usr/libexec/java_home"),
           let out = try? runSync(executable: "/usr/libexec/java_home", timeoutSeconds: 5.0),
           out.exitCode == 0 {
            let trimmed = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                paths.append((trimmed as NSString).appendingPathComponent("bin/\(binary)"))
            }
        }
        return paths
    }

    static func workingJavaTools() -> (javac: String, java: String, jdb: String?)? {
        guard let javac = findExecutable(named: ["javac"], extraPaths: javaHomePaths(binary: "javac")),
              let java = findExecutable(named: ["java"], extraPaths: javaHomePaths(binary: "java")),
              let check = try? runSync(executable: javac, arguments: ["-version"], timeoutSeconds: 10.0),
              check.exitCode == 0
        else {
            return nil
        }
        let jdb = findExecutable(named: ["jdb"], extraPaths: javaHomePaths(binary: "jdb"))
        return (javac, java, jdb)
    }

    static func workingLLDBTools() -> (clang: String, lldbDAP: String, lldb: String?)? {
        guard let clang = findExecutable(named: ["clang"]),
              let lldbDAP = LLDBPathDetector.discoverInstalledBinaries().first ?? findExecutable(named: ["lldb-dap"]),
              let check = try? runSync(executable: clang, arguments: ["--version"], timeoutSeconds: 10.0),
              check.exitCode == 0
        else {
            return nil
        }
        let lldb = findExecutable(named: ["lldb"], extraPaths: ["/usr/bin/lldb", "/opt/homebrew/opt/llvm/bin/lldb"])
        return (clang, lldbDAP, lldb)
    }

    static func workingGDBTools() -> (clang: String, gdb: String, gdbserver: String)? {
        guard let clang = findExecutable(named: ["clang", "gcc"]),
              let gdb = findExecutable(
                named: ["gdb", "gdb-multiarch", "x86_64-elf-gdb", "aarch64-elf-gdb"],
                extraPaths: GDBPathDetector.discoverInstalledBinaries()
              ),
              let gdbserver = findExecutable(named: ["gdbserver"]),
              let check = try? runSync(executable: gdb, arguments: ["--version"], timeoutSeconds: 10.0),
              check.exitCode == 0
        else {
            return nil
        }
        return (clang, gdb, gdbserver)
    }

    static func fixturePath(_ relativePath: String) throws -> String {
        if let bundleRoot = Bundle.module.resourceURL {
            let bundled = bundleRoot.appendingPathComponent("Fixtures").appendingPathComponent(relativePath).path
            if FileManager.default.fileExists(atPath: bundled) {
                return bundled
            }
        }
        let sourceDir = ((#filePath as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        let fallback = ((sourceDir as NSString).appendingPathComponent("Fixtures") as NSString).appendingPathComponent(relativePath)
        if FileManager.default.fileExists(atPath: fallback) {
            return fallback
        }
        throw NSError(domain: "ToolchainProbe", code: 404, userInfo: [
            NSLocalizedDescriptionKey: "Fixture not found: \(relativePath)"
        ])
    }

    static func findMarkerLine(_ marker: String, inFile path: String) throws -> Int {
        let contents = try String(contentsOfFile: path, encoding: .utf8)
        for (idx, line) in contents.components(separatedBy: .newlines).enumerated() {
            if line.contains(marker) {
                return idx + 1
            }
        }
        throw NSError(domain: "ToolchainProbe", code: 404, userInfo: [
            NSLocalizedDescriptionKey: "Marker '\(marker)' not found in \(path)"
        ])
    }
}

final class TemporaryWorkspace {
    let url: URL

    init(prefix: String = "gdbui-it") throws {
        let unique = "\(prefix)-\(UUID().uuidString)"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(unique, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.url = dir
    }

    var path: String { url.path }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}
