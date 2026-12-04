import Foundation

final class RunningTarget {
    let process: Process
    let port: Int

    init(process: Process, port: Int) {
        self.process = process
        self.port = port
    }

    func stop() {
        process.stdoutReadCleanup?()
        if process.isRunning {
            process.terminate()
            let deadline = Date().addingTimeInterval(2.0)
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    deinit {
        stop()
    }
}

private extension Process {
    private static var cleanupKey: UInt8 = 0
    var stdoutReadCleanup: (() -> Void)? {
        get { objc_getAssociatedObject(self, &Self.cleanupKey) as? (() -> Void) }
        set { objc_setAssociatedObject(self, &Self.cleanupKey, newValue, .OBJC_ASSOCIATION_COPY_NONATOMIC) }
    }
}

enum TargetProcessLauncher {

    static func compileJava(
        javac: String,
        sourcePath: String,
        outputDirectory: String
    ) throws {
        let res = try ToolchainProbe.runSync(
            executable: javac,
            arguments: ["-g", "-d", outputDirectory, sourcePath],
            timeoutSeconds: 30.0
        )
        guard res.exitCode == 0 else {
            throw NSError(domain: "TargetProcessLauncher", code: Int(res.exitCode), userInfo: [
                NSLocalizedDescriptionKey: "javac failed:\n\(res.stderr)\n\(res.stdout)"
            ])
        }
    }

    static func launchJDWPTarget(
        java: String,
        classpath: String,
        mainClass: String,
        timeoutSeconds: Double = 10.0
    ) throws -> RunningTarget {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: java)
        proc.arguments = [
            "-agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=127.0.0.1:0",
            "-cp", classpath,
            mainClass
        ]

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let lock = NSLock()
        var buffer = ""
        let sema = DispatchSemaphore(value: 0)
        var discoveredPort: Int?

        func handleChunk(_ data: Data) {
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            lock.lock()
            buffer.append(chunk)
            if discoveredPort == nil,
               let range = buffer.range(of: "Listening for transport dt_socket at address:") {
                let tail = buffer[range.upperBound...]
                let digits = tail.trimmingCharacters(in: .whitespaces).prefix(while: \.isNumber)
                if let port = Int(digits), !digits.isEmpty {
                    discoveredPort = port
                    sema.signal()
                }
            }
            lock.unlock()
        }

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            handleChunk(data)
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            handleChunk(data)
        }

        proc.stdoutReadCleanup = {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
        }

        try proc.run()

        let waitResult = sema.wait(timeout: .now() + timeoutSeconds)
        lock.lock()
        let port = discoveredPort
        let captured = buffer
        lock.unlock()

        guard waitResult == .success, let port else {
            proc.terminate()
            throw NSError(domain: "TargetProcessLauncher", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Timed out waiting for JDWP listening port. Output:\n\(captured)"
            ])
        }

        return RunningTarget(process: proc, port: port)
    }

    static func compileC(
        compiler: String,
        sourcePath: String,
        outputPath: String
    ) throws {
        let res = try ToolchainProbe.runSync(
            executable: compiler,
            arguments: ["-g", "-O0", "-Wall", "-Wextra", sourcePath, "-o", outputPath],
            timeoutSeconds: 30.0
        )
        guard res.exitCode == 0 else {
            throw NSError(domain: "TargetProcessLauncher", code: Int(res.exitCode), userInfo: [
                NSLocalizedDescriptionKey: "C compilation failed:\n\(res.stderr)\n\(res.stdout)"
            ])
        }
    }

    static func launchGDBServer(
        gdbserver: String,
        binaryPath: String,
        timeoutSeconds: Double = 10.0
    ) throws -> RunningTarget {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: gdbserver)
        proc.arguments = ["127.0.0.1:0", binaryPath]

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let lock = NSLock()
        var buffer = ""
        let sema = DispatchSemaphore(value: 0)
        var discoveredPort: Int?

        func handleChunk(_ data: Data) {
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            lock.lock()
            buffer.append(chunk)
            if discoveredPort == nil,
               let range = buffer.range(of: "Listening on port ") {
                let tail = buffer[range.upperBound...]
                let digits = tail.prefix(while: \.isNumber)
                if let port = Int(digits), !digits.isEmpty {
                    discoveredPort = port
                    sema.signal()
                }
            }
            lock.unlock()
        }

        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            handleChunk(d)
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            handleChunk(d)
        }
        proc.stdoutReadCleanup = {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
        }

        try proc.run()
        let res = sema.wait(timeout: .now() + timeoutSeconds)
        lock.lock()
        let port = discoveredPort
        let captured = buffer
        lock.unlock()

        guard res == .success, let port else {
            proc.terminate()
            throw NSError(domain: "TargetProcessLauncher", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Timed out waiting for gdbserver port. Output:\n\(captured)"
            ])
        }
        return RunningTarget(process: proc, port: port)
    }
}
