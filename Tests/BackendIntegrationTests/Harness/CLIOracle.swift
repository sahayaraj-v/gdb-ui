import Foundation

struct CLIDebuggerSnapshot {
    let frameFunctions: [String]
    let locals: [String: String]
    let rawOutput: String
}

enum CLIOracle {

    /// Attaches `jdb` to a fresh suspended JDWP JVM, sets a breakpoint on `methodName`,
    /// continues to the hit, collects `where` + `locals`, and quits cleanly.
    static func runJDBSnapshot(
        jdb: String,
        java: String,
        classpath: String,
        mainClass: String,
        methodName: String,
        timeoutSeconds: Double = 20.0
    ) throws -> CLIDebuggerSnapshot {
        let target = try TargetProcessLauncher.launchJDWPTarget(
            java: java,
            classpath: classpath,
            mainClass: mainClass,
            timeoutSeconds: min(timeoutSeconds, 10.0)
        )
        defer { target.stop() }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: jdb)
        proc.arguments = ["-attach", "127.0.0.1:\(target.port)"]

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let lock = NSLock()
        var output = ""
        var signalWaiter: DispatchSemaphore?
        var signalSubstring: String?

        func appendChunk(_ data: Data) {
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            lock.lock()
            output.append(chunk)
            if let needle = signalSubstring, output.contains(needle) {
                signalSubstring = nil
                signalWaiter?.signal()
                signalWaiter = nil
            }
            lock.unlock()
        }

        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            appendChunk(d)
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            appendChunk(d)
        }
        defer {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            if proc.isRunning {
                proc.terminate()
            }
        }

        try proc.run()

        func waitForOutput(containing needle: String, timeout: Double) -> Bool {
            lock.lock()
            if output.contains(needle) {
                lock.unlock()
                return true
            }
            let sema = DispatchSemaphore(value: 0)
            signalSubstring = needle
            signalWaiter = sema
            lock.unlock()
            return sema.wait(timeout: .now() + timeout) == .success
        }

        func sendLine(_ line: String) {
            if let data = (line + "\n").data(using: .utf8) {
                inPipe.fileHandleForWriting.write(data)
            }
        }

        // Wait until jdb finishes handshake & prints initial prompt or VM started banner.
        _ = waitForOutput(containing: "> ", timeout: 6.0)
        sendLine("stop in \(methodName)")
        _ = waitForOutput(containing: "Set breakpoint", timeout: 5.0)
        sendLine("cont")

        guard waitForOutput(containing: "Breakpoint hit:", timeout: min(timeoutSeconds, 10.0)) else {
            lock.lock()
            let captured = output
            lock.unlock()
            throw NSError(domain: "CLIOracle", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "jdb did not hit breakpoint in \(methodName). Output:\n\(captured)"
            ])
        }

        // Allow prompt to settle after breakpoint banner, then inspect stack & locals.
        Thread.sleep(forTimeInterval: 0.15)
        sendLine("where")
        sendLine("locals")
        Thread.sleep(forTimeInterval: 0.35)
        sendLine("quit")
        try? inPipe.fileHandleForWriting.close()

        let exitDeadline = Date().addingTimeInterval(5.0)
        while proc.isRunning && Date() < exitDeadline {
            Thread.sleep(forTimeInterval: 0.02)
        }

        lock.lock()
        let captured = output
        lock.unlock()

        return parseJDBSnapshot(captured)
    }

    static func runLLDBBatch(
        lldb: String,
        executable: String,
        commands: [String],
        timeoutSeconds: Double = 20.0
    ) throws -> String {
        var args = ["--batch", "--no-lldbinit"]
        for cmd in commands {
            args.append("-o")
            args.append(cmd)
        }
        args.append(executable)
        let res = try ToolchainProbe.runSync(
            executable: lldb,
            arguments: args,
            timeoutSeconds: timeoutSeconds
        )
        return res.stdout + "\n" + res.stderr
    }

    static func runGDBBatch(
        gdb: String,
        executable: String,
        commands: [String],
        timeoutSeconds: Double = 20.0
    ) throws -> String {
        var args = ["--batch", "-nx"]
        for cmd in commands {
            args.append("-ex")
            args.append(cmd)
        }
        args.append(executable)
        let res = try ToolchainProbe.runSync(
            executable: gdb,
            arguments: args,
            timeoutSeconds: timeoutSeconds
        )
        return res.stdout + "\n" + res.stderr
    }

    // MARK: - Parsers

    static func parseJDBSnapshot(_ output: String) -> CLIDebuggerSnapshot {
        var frames: [String] = []
        var locals: [String: String] = [:]

        for rawLine in output.components(separatedBy: .newlines) {
            // Strip any leading jdb prompt(s) such as "> " or "main[1] " on the same line.
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            while line.hasPrefix("> ") {
                line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            if let promptRange = line.range(of: #"^[A-Za-z0-9_.-]+\[\d+\]\s+"#, options: .regularExpression) {
                line = String(line[promptRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            }

            // Example jdb `where` line: "[1] QuickSort.partition (QuickSort.java:30)"
            if let frameRange = line.range(of: #"\[\d+\]\s+"#, options: .regularExpression) {
                let after = line[frameRange.upperBound...].trimmingCharacters(in: .whitespaces)
                if let fn = after.split(separator: " ").first {
                    frames.append(String(fn))
                }
            }
            // Example jdb `locals` line: "low = 0"
            if let eqRange = line.range(of: " = "),
               !line.hasPrefix("Breakpoint hit"),
               !line.contains("[") {
                let name = line[..<eqRange.lowerBound].trimmingCharacters(in: .whitespaces)
                let val = line[eqRange.upperBound...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                    locals[name] = val
                }
            }
        }
        return CLIDebuggerSnapshot(frameFunctions: frames, locals: locals, rawOutput: output)
    }

    static func parseLLDBBacktraceAndLocals(_ output: String) -> CLIDebuggerSnapshot {
        var frames: [String] = []
        var locals: [String: String] = [:]

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // Example lldb `bt` line: "* frame #0: 0x0000000100003d14 sort_demo`partition(arr=..., low=0, high=7) at sort_demo.c:32:9"
            if line.contains("frame #"),
               let tick = line.firstIndex(of: "`") {
                let afterTick = line[line.index(after: tick)...]
                let fn = afterTick.prefix(while: { $0 != "(" && $0 != " " })
                if !fn.isEmpty {
                    frames.append(String(fn))
                }
            }
            // Example `frame variable` line: "(int) low = 0" or "(SortStats *) stats = 0x..."
            if line.hasPrefix("("),
               let closeParen = line.firstIndex(of: ")"),
               let eqRange = line.range(of: " = ") {
                let name = line[line.index(after: closeParen)..<eqRange.lowerBound]
                    .trimmingCharacters(in: .whitespaces)
                let val = line[eqRange.upperBound...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                    locals[name] = val
                }
            }
        }
        return CLIDebuggerSnapshot(frameFunctions: frames, locals: locals, rawOutput: output)
    }

    static func parseGDBBacktraceAndLocals(_ output: String) -> CLIDebuggerSnapshot {
        var frames: [String] = []
        var locals: [String: String] = [:]

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // Example gdb `bt` line: "#0  partition (arr=0x..., low=0, high=7, stats=0x...) at sort_demo.c:32"
            if line.hasPrefix("#") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 2 {
                    var idx = 1
                    if parts[1].hasPrefix("0x") && parts.count >= 4 && parts[2] == "in" {
                        idx = 3
                    }
                    let fn = parts[idx].prefix(while: { $0 != "(" })
                    if !fn.isEmpty {
                        frames.append(String(fn))
                    }
                }
            }
            // Example `info locals` / `info args` line: "pivot = 42"
            if let eqRange = line.range(of: " = "),
               !line.hasPrefix("Breakpoint"),
               !line.hasPrefix("#") {
                let name = line[..<eqRange.lowerBound].trimmingCharacters(in: .whitespaces)
                let val = line[eqRange.upperBound...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                    locals[name] = val
                }
            }
        }
        return CLIDebuggerSnapshot(frameFunctions: frames, locals: locals, rawOutput: output)
    }
}
