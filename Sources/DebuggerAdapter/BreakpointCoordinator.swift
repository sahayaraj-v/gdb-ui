import Foundation
import DebuggerCore

/// Adapter-owned breakpoint state machine unifying:
/// - `.imperative` drivers (GDB/MI3, Mock),
/// - `.declarativeBuckets` drivers (LLDB/DAP, serialized per bucket so array-index races cannot happen), and
/// - `.bytecodeLocation` drivers (JDWP, with pending/resolved class-prepare tracking + client conditions/logpoints).
public actor BreakpointCoordinator {
    private var entries: [Breakpoint] = []
    private var nextClientID: Int = 1

    // Client-side condition / logpoint specs keyed by breakpoint ID
    private var clientConditions: [String: String] = [:]
    private var clientHitTargets: [String: Int] = [:]
    private var clientHitCounts: [String: Int] = [:]
    private var clientLogMessages: [String: String] = [:]

    // Pending bytecode / source specs awaiting class load
    private var pendingClassWatchSpecs: [String: BreakpointSpec] = [:]

    // Declarative bucket caches for DAP-style drivers
    private var sourceBuckets: [String: [BreakpointSpec]] = [:]
    private var functionBucket: [BreakpointSpec] = []
    private var instructionBucket: [Address] = []
    private var watchpoints: [Breakpoint] = []

    public init() {}

    public func currentBreakpoints() -> [Breakpoint] {
        entries
    }

    public func reset() {
        entries.removeAll()
        clientConditions.removeAll()
        clientHitTargets.removeAll()
        clientHitCounts.removeAll()
        clientLogMessages.removeAll()
        pendingClassWatchSpecs.removeAll()
        sourceBuckets.removeAll()
        functionBucket.removeAll()
        instructionBucket.removeAll()
        watchpoints.removeAll()
        nextClientID = 1
    }

    // MARK: - Mutations

    public func addBreakpoint(
        _ spec: BreakpointSpec,
        using driver: any DebuggerDriver
    ) async throws -> [Breakpoint] {
        let caps = driver.capabilities
        switch caps.breakpointModel {
        case .imperative:
            return try await addImperative(spec, caps: caps, driver: driver)
        case .declarativeBuckets:
            return try await addDeclarative(spec, driver: driver)
        case .bytecodeLocation:
            return try await addBytecode(spec, caps: caps, driver: driver)
        }
    }

    public func toggleSourceBreakpoint(
        file: String,
        line: Int,
        using driver: any DebuggerDriver
    ) async throws -> [Breakpoint] {
        if let existing = findBreakpoint(file: file, line: line) {
            return try await removeBreakpoint(id: existing.id, using: driver)
        }
        let spec = BreakpointSpec(kind: .software, location: "\(file):\(line)")
        return try await addBreakpoint(spec, using: driver)
    }

    public func toggleAddressBreakpoint(
        _ address: Address,
        using driver: any DebuggerDriver
    ) async throws -> [Breakpoint] {
        if let existing = findBreakpoint(address: address) {
            return try await removeBreakpoint(id: existing.id, using: driver)
        }
        let spec = BreakpointSpec(kind: .software, location: "*\(address.formattedHex())")
        return try await addBreakpoint(spec, using: driver)
    }

    public func removeBreakpoint(
        id: String,
        using driver: any DebuggerDriver
    ) async throws -> [Breakpoint] {
        let caps = driver.capabilities

        let removedPending = pendingClassWatchSpecs.removeValue(forKey: id)
        clientConditions.removeValue(forKey: id)
        clientHitTargets.removeValue(forKey: id)
        clientHitCounts.removeValue(forKey: id)
        clientLogMessages.removeValue(forKey: id)
        let targetEntry = entries.first { $0.id == id }

        if removedPending != nil && (targetEntry?.isPending ?? false) {
            entries.removeAll { $0.id == id }
            return entries
        }

        switch caps.breakpointModel {
        case .imperative, .bytecodeLocation:
            try await driver.removeBreakpoint(id: id)
            entries.removeAll { $0.id == id }
            return entries

        case .declarativeBuckets:
            return try await removeDeclarative(id: id, existing: targetEntry, driver: driver)
        }
    }

    public func setEnabled(
        id: String,
        enabled: Bool,
        using driver: any DebuggerDriver
    ) async throws -> [Breakpoint] {
        let caps = driver.capabilities
        switch caps.breakpointModel {
        case .imperative, .bytecodeLocation:
            let isPendingOnly = entries.first { $0.id == id }?.isPending == true && pendingClassWatchSpecs[id] != nil
            if !isPendingOnly {
                try await driver.setBreakpointEnabled(id: id, enabled: enabled)
            }
            if let idx = entries.firstIndex(where: { $0.id == id }) {
                entries[idx].enabled = enabled
            }
            return entries

        case .declarativeBuckets:
            guard let existing = entries.first(where: { $0.id == id }) else { return entries }

            if existing.kind == .watchRead || existing.kind == .watchWrite || existing.kind == .watchAccess {
                try await driver.setBreakpointEnabled(id: id, enabled: enabled)
                if let idx = entries.firstIndex(where: { $0.id == id }) {
                    entries[idx].enabled = enabled
                }
                if let wIdx = watchpoints.firstIndex(where: { $0.id == id }) {
                    watchpoints[wIdx].enabled = enabled
                }
                return entries
            }

            if let file = existing.location?.file, let line = existing.location?.line {
                let normalizedFile = normalizeFileKey(file)
                var bucket = sourceBuckets[normalizedFile] ?? []
                if enabled {
                    if !bucket.contains(where: { Self.matchesLine($0.location, file: file, line: line) }) {
                        bucket.append(BreakpointSpec(
                            kind: existing.kind,
                            location: "\(file):\(line)",
                            condition: existing.condition,
                            temporary: false,
                            logMessage: existing.logMessage
                        ))
                    }
                } else {
                    bucket.removeAll { Self.matchesLine($0.location, file: file, line: line) }
                }
                sourceBuckets[normalizedFile] = bucket
                let synced = try await driver.syncSourceBreakpoints(file: file, specs: bucket)
                var merged = entries.filter { normalizeFileKey($0.location?.file ?? "") != normalizedFile && $0.id != id }
                merged.append(contentsOf: synced)
                if !enabled {
                    var disabled = existing
                    disabled.enabled = false
                    merged.append(disabled)
                }
                entries = merged.sorted { ($0.location?.line ?? 0) < ($1.location?.line ?? 0) }
                return entries
            }

            try await driver.setBreakpointEnabled(id: id, enabled: enabled)
            if let idx = entries.firstIndex(where: { $0.id == id }) {
                entries[idx].enabled = enabled
            }
            return entries
        }
    }

    public func setCondition(
        id: String,
        condition: String?,
        using driver: any DebuggerDriver
    ) async throws -> [Breakpoint] {
        let trimmed = condition?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCondition = (trimmed?.isEmpty == false) ? trimmed : nil
        let caps = driver.capabilities

        if caps.supportsNativeConditions && caps.breakpointModel != .bytecodeLocation {
            if caps.breakpointModel == .imperative {
                try await driver.setBreakpointCondition(id: id, condition: normalizedCondition)
                if let idx = entries.firstIndex(where: { $0.id == id }) {
                    entries[idx].condition = normalizedCondition
                    entries[idx].isClientEvaluated = false
                }
                return entries
            } else {
                let existing = entries.first { $0.id == id }
                if let existing, let file = existing.location?.file, let line = existing.location?.line {
                    let key = normalizeFileKey(file)
                    var bucket = sourceBuckets[key] ?? []
                    for i in bucket.indices where Self.matchesLine(bucket[i].location, file: file, line: line) {
                        bucket[i] = BreakpointSpec(
                            kind: bucket[i].kind,
                            location: bucket[i].location,
                            condition: normalizedCondition,
                            temporary: bucket[i].temporary,
                            logMessage: bucket[i].logMessage
                        )
                    }
                    sourceBuckets[key] = bucket
                    let synced = try await driver.syncSourceBreakpoints(file: file, specs: bucket)
                    return replaceBucketEntries(forFile: file, synced: synced)
                } else if let existing, let sym = existing.symbol {
                    for i in functionBucket.indices where functionBucket[i].location == sym {
                        functionBucket[i] = BreakpointSpec(
                            kind: functionBucket[i].kind,
                            location: sym,
                            condition: normalizedCondition,
                            temporary: functionBucket[i].temporary,
                            logMessage: functionBucket[i].logMessage
                        )
                    }
                    let synced = try await driver.syncFunctionBreakpoints(specs: functionBucket)
                    return replaceFunctionEntries(synced: synced)
                }
            }
        }

        if let normalizedCondition {
            clientConditions[id] = normalizedCondition
        } else {
            clientConditions.removeValue(forKey: id)
        }
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].condition = normalizedCondition
            entries[idx].isClientEvaluated = (normalizedCondition != nil) || (entries[idx].logMessage != nil)
        }
        return entries
    }

    public func setHitCount(
        id: String,
        targetCount: Int?,
        using driver: any DebuggerDriver
    ) async throws -> [Breakpoint] {
        let caps = driver.capabilities
        if caps.supportsNativeHitCount {
            try await driver.setBreakpointHitCount(id: id, count: targetCount)
        }
        if let targetCount, targetCount > 0 {
            clientHitTargets[id] = targetCount
        } else {
            clientHitTargets.removeValue(forKey: id)
        }
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].isClientEvaluated = !caps.supportsNativeHitCount && (targetCount != nil)
        }
        return entries
    }

    // MARK: - Stop & Driver Events Reconciliation

    public func applyDriverUpdate(_ update: DriverBreakpointUpdate) -> [Breakpoint] {
        if let idx = entries.firstIndex(where: { $0.id == update.id }) {
            entries[idx].isResolved = update.isResolved
            entries[idx].isPending = update.isPending
            if let hit = update.hitCount {
                entries[idx].hitCount = hit
            }
            if let reason = update.statusReason {
                entries[idx].statusReason = reason
            }
        }
        return entries
    }

    /// Reconciles newly loaded/prepared classes (e.g. JDWP `CLASS_PREPARE`) against pending breakpoints.
    public func resolvePendingForPreparedClass(
        _ entry: SourceFileEntry,
        using driver: any DebuggerDriver
    ) async -> [Breakpoint] {
        let matches = pendingClassWatchSpecs.filter { _, spec in
            Self.specMatchesPreparedClass(spec: spec, entry: entry)
        }
        guard !matches.isEmpty else { return entries }

        for (pendingID, spec) in matches {
            if let resolved = try? await driver.addBreakpoint(spec) {
                pendingClassWatchSpecs.removeValue(forKey: pendingID)
                let cond = clientConditions.removeValue(forKey: pendingID)
                let hitTarget = clientHitTargets.removeValue(forKey: pendingID)
                let logMsg = clientLogMessages.removeValue(forKey: pendingID)
                if let cond { clientConditions[resolved.id] = cond }
                if let hitTarget { clientHitTargets[resolved.id] = hitTarget }
                if let logMsg { clientLogMessages[resolved.id] = logMsg }
                entries.removeAll { $0.id == pendingID }
                var promoted = resolved
                promoted.condition = promoted.condition ?? cond
                promoted.logMessage = promoted.logMessage ?? logMsg
                promoted.isClientEvaluated = (promoted.condition != nil && !driver.capabilities.supportsNativeConditions) || (promoted.logMessage != nil)
                entries.append(promoted)
            }
        }

        return entries
    }

    /// Evaluates Adapter-side conditions, hit counts, and logpoints when a breakpoint stop arrives.
    public func evaluateStopConditionIfNeeded(
        stopInfo: StopInfo,
        using driver: any DebuggerDriver
    ) async -> (shouldPauseUI: Bool, logpointLine: String?) {
        guard stopInfo.reason == .breakpointHit, let bpID = stopInfo.breakpointID else {
            return (true, nil)
        }

        clientHitCounts[bpID, default: 0] += 1
        let count = clientHitCounts[bpID] ?? 1
        if let idx = entries.firstIndex(where: { $0.id == bpID }) {
            entries[idx].hitCount = count
        }
        let cond = clientConditions[bpID]
        let hitTarget = clientHitTargets[bpID]
        let logMessage = clientLogMessages[bpID]

        if let hitTarget, count < hitTarget {
            return (false, nil)
        }

        if let cond, !cond.isEmpty, driver.capabilities.supportsLiveEvaluation {
            if let eval = try? await driver.evaluateExpression(cond, threadID: stopInfo.threadID, frameIndex: 0) {
                if !Self.interpretTruthiness(eval.value) {
                    return (false, nil)
                }
            }
        }

        if let logMessage, !logMessage.isEmpty {
            return (false, "[Logpoint \(bpID)] \(logMessage)\n")
        }

        return (true, nil)
    }

    // MARK: - Strategy Implementations

    private func addImperative(
        _ spec: BreakpointSpec,
        caps: DriverCapabilities,
        driver: any DebuggerDriver
    ) async throws -> [Breakpoint] {
        var added = try await driver.addBreakpoint(spec)
        if !caps.supportsNativeConditions, let cond = spec.condition, !cond.isEmpty {
            clientConditions[added.id] = cond
            added.isClientEvaluated = true
        }
        if let log = spec.logMessage, !log.isEmpty {
            clientLogMessages[added.id] = log
            added.isClientEvaluated = true
        }
        if !entries.contains(where: { $0.id == added.id }) {
            entries.append(added)
        }
        return entries
    }

    /// Recognises driver error text signalling that the target class has not been loaded/prepared yet
    /// (e.g. "Class not loaded", "Class not yet loaded", "class not prepared").
    static func isClassNotLoadedMessage(_ msg: String) -> Bool {
        let lower = msg.lowercased()
        return lower.contains("not loaded")
            || lower.contains("not yet loaded")
            || lower.contains("prepared")
    }

    private func addBytecode(
        _ spec: BreakpointSpec,
        caps: DriverCapabilities,
        driver: any DebuggerDriver
    ) async throws -> [Breakpoint] {
        do {
            var added = try await driver.addBreakpoint(spec)
            if let cond = spec.condition, !cond.isEmpty {
                clientConditions[added.id] = cond
                added.isClientEvaluated = true
            }
            if let log = spec.logMessage, !log.isEmpty {
                clientLogMessages[added.id] = log
                added.isClientEvaluated = true
            }
            entries.removeAll { $0.id == added.id }
            entries.append(added)
            return entries
        } catch let error as BackendError {
            if case .commandFailed(_, let msg) = error,
               Self.isClassNotLoadedMessage(msg) {
                let pid = "pending-\(nextClientID)"
                nextClientID += 1
                pendingClassWatchSpecs[pid] = spec
                if let cond = spec.condition, !cond.isEmpty {
                    clientConditions[pid] = cond
                }
                if let log = spec.logMessage, !log.isEmpty {
                    clientLogMessages[pid] = log
                }
                let pendingBP = Breakpoint(
                    id: pid,
                    kind: spec.kind,
                    location: SourceLocation(file: spec.location, line: 1),
                    originalLocation: spec.location,
                    enabled: true,
                    condition: spec.condition,
                    logMessage: spec.logMessage,
                    isResolved: false,
                    isPending: true,
                    statusReason: "Waiting for class load",
                    isClientEvaluated: (spec.condition != nil) || (spec.logMessage != nil)
                )
                entries.append(pendingBP)
                return entries
            }
            throw error
        }
    }

    private func addDeclarative(
        _ spec: BreakpointSpec,
        driver: any DebuggerDriver
    ) async throws -> [Breakpoint] {
        if spec.kind == .watchRead || spec.kind == .watchWrite || spec.kind == .watchAccess {
            let wp = try await driver.addBreakpoint(spec)
            watchpoints.removeAll { $0.id == wp.id }
            watchpoints.append(wp)
            entries.removeAll { $0.id == wp.id }
            entries.append(wp)
            return entries
        }

        let trimmed = spec.location.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("*"), let addr = Address(hexString: String(trimmed.dropFirst())) {
            if !instructionBucket.contains(addr) {
                instructionBucket.append(addr)
            }
            let synced = try await driver.syncInstructionBreakpoints(addresses: instructionBucket)
            var merged = entries.filter { bp in
                !(bp.kind == .hardware && bp.location == nil && bp.symbol == nil) &&
                !(bp.address != nil && bp.location == nil && bp.symbol == nil && bp.kind == .software)
            }
            merged.append(contentsOf: synced)
            entries = merged
            return entries
        }

        if let colonIdx = trimmed.lastIndex(of: ":"),
           let line = Int(trimmed[trimmed.index(after: colonIdx)...]) {
            let file = String(trimmed[..<colonIdx])
            let key = normalizeFileKey(file)
            var bucket = sourceBuckets[key] ?? []
            if !bucket.contains(where: { Self.matchesLine($0.location, file: file, line: line) }) {
                bucket.append(spec)
            }
            sourceBuckets[key] = bucket
            let synced = try await driver.syncSourceBreakpoints(file: file, specs: bucket)
            return replaceBucketEntries(forFile: file, synced: synced)
        }

        if !functionBucket.contains(where: { $0.location == trimmed }) {
            functionBucket.append(spec)
        }
        let synced = try await driver.syncFunctionBreakpoints(specs: functionBucket)
        return replaceFunctionEntries(synced: synced)
    }

    private func removeDeclarative(
        id: String,
        existing: Breakpoint?,
        driver: any DebuggerDriver
    ) async throws -> [Breakpoint] {
        guard let existing else { return entries }

        if existing.kind == .watchRead || existing.kind == .watchWrite || existing.kind == .watchAccess {
            try await driver.removeBreakpoint(id: id)
            watchpoints.removeAll { $0.id == id }
            entries.removeAll { $0.id == id }
            return entries
        }

        if let file = existing.location?.file, let line = existing.location?.line {
            let key = normalizeFileKey(file)
            var bucket = sourceBuckets[key] ?? []
            bucket.removeAll { Self.matchesLine($0.location, file: file, line: line) }
            sourceBuckets[key] = bucket
            let synced = try await driver.syncSourceBreakpoints(file: file, specs: bucket)
            return replaceBucketEntries(forFile: file, synced: synced)
        }

        if let addr = existing.address, existing.symbol == nil {
            instructionBucket.removeAll { $0 == addr }
            let synced = try await driver.syncInstructionBreakpoints(addresses: instructionBucket)
            entries.removeAll { $0.id == id }
            for bp in synced where !entries.contains(where: { $0.id == bp.id }) {
                entries.append(bp)
            }
            return entries
        }

        if let sym = existing.symbol ?? Optional(existing.originalLocation) {
            functionBucket.removeAll { $0.location == sym }
            let synced = try await driver.syncFunctionBreakpoints(specs: functionBucket)
            return replaceFunctionEntries(synced: synced)
        }

        entries.removeAll { $0.id == id }
        return entries
    }

    // MARK: - Helpers

    private func replaceBucketEntries(forFile file: String, synced: [Breakpoint]) -> [Breakpoint] {
        let key = normalizeFileKey(file)
        entries.removeAll { bp in
            guard bp.kind != .watchRead && bp.kind != .watchWrite && bp.kind != .watchAccess else { return false }
            return normalizeFileKey(bp.location?.file ?? "") == key
        }
        entries.append(contentsOf: synced)
        return entries
    }

    private func replaceFunctionEntries(synced: [Breakpoint]) -> [Breakpoint] {
        entries.removeAll { $0.symbol != nil && $0.location == nil }
        entries.append(contentsOf: synced)
        return entries
    }

    private func findBreakpoint(file: String, line: Int) -> Breakpoint? {
        entries.first { bp in
            bp.location?.line == line && (bp.location?.matches(filePath: file) ?? false)
        }
    }

    private func findBreakpoint(address: Address) -> Breakpoint? {
        entries.first { $0.address == address }
    }

    private func normalizeFileKey(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func matchesLine(_ specLocation: String, file: String, line: Int) -> Bool {
        guard let colon = specLocation.lastIndex(of: ":"),
              let l = Int(specLocation[specLocation.index(after: colon)...]),
              l == line
        else { return false }
        let specFile = String(specLocation[..<colon])
        return SourceLocation(file: specFile, line: l).matches(filePath: file)
    }

    private static func specMatchesPreparedClass(spec: BreakpointSpec, entry: SourceFileEntry) -> Bool {
        let loc = spec.location
        let classPart: String
        if let colon = loc.lastIndex(of: ":"), Int(loc[loc.index(after: colon)...]) != nil {
            classPart = String(loc[..<colon])
        } else {
            classPart = loc
        }
        let targetBase = URL(fileURLWithPath: classPart).lastPathComponent.replacingOccurrences(of: ".java", with: "")
        let entryBase = URL(fileURLWithPath: entry.fileName).deletingPathExtension().lastPathComponent
        return !targetBase.isEmpty && (entryBase == targetBase || entry.displayPath.localizedCaseInsensitiveContains(targetBase))
    }

    private static func interpretTruthiness(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["false", "0", "0x0", "null", "nil"].contains(lower) {
            return false
        }
        return !lower.isEmpty
    }
}
