import Foundation

/// Semantic token kinds emitted by `LogPrettyFormatter` so both terminal ANSI output
/// and SwiftUI `AttributedString` views share identical pretty-printing and highlighting.
public enum LogTokenKind: Hashable, Sendable {
    case plain
    case timestamp
    case badgeGDB
    case badgeLLDB
    case badgeJDWP
    case badgeMonitor
    case badgeTarget
    case badgeSystem
    case directionOut
    case directionIn
    case directionErr
    case prompt
    case command
    case statusOK
    case statusWarn
    case statusError
    case key
    case string
    case number
    case address
    case boolean
    case nullValue
    case punctuation
    case dimmed
}

public struct StyledLogSpan: Equatable, Sendable {
    public let text: String
    public let kind: LogTokenKind

    public init(_ text: String, kind: LogTokenKind = .plain) {
        self.text = text
        self.kind = kind
    }
}

public enum LogBackendSource: String, Sendable {
    case gdb = "GDB/MI3"
    case lldb = "LLDB/DAP"
    case jdwp = "JDWP"
}

/// Architecture-independent pretty printer and colorizer for GDB/MI3, LLDB/DAP, JDWP,
/// stderr, and interactive debugger console logs.
public enum LogPrettyFormatter {
    private static let timeLock = NSLock()
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    public static func formatTimestamp(_ date: Date = Date()) -> String {
        timeLock.lock()
        defer { timeLock.unlock() }
        return timeFormatter.string(from: date)
    }

    /// True unless the user opted out via `NO_COLOR` (https://no-color.org).
    public static var ansiColorEnabledByDefault: Bool {
        let env = ProcessInfo.processInfo.environment
        if let noColor = env["NO_COLOR"], !noColor.isEmpty {
            return false
        }
        return true
    }

    // MARK: - High-Level Formatters

    /// Pretty-prints a GDB/MI3 wire line (`>>>`, `<<<`, or `!!!`).
    public static func formatMI3(
        direction: String,
        line: String,
        timestamp: Date? = Date(),
        prettyPrint: Bool = true
    ) -> [StyledLogSpan] {
        let clean = line.trimmingCharacters(in: .newlines)
        var spans: [StyledLogSpan] = []

        if let timestamp {
            spans.append(StyledLogSpan(formatTimestamp(timestamp) + " ", kind: .timestamp))
        }
        spans.append(StyledLogSpan("[GDB/MI3]", kind: .badgeGDB))
        spans.append(StyledLogSpan(" ", kind: .plain))
        spans.append(StyledLogSpan(direction, kind: directionKind(direction)))
        spans.append(StyledLogSpan(" ", kind: .plain))

        if direction == "!!!" {
            spans.append(StyledLogSpan(clean, kind: .statusError))
            return spans
        }

        if clean == "(gdb)" {
            spans.append(StyledLogSpan("(gdb)", kind: .prompt))
            return spans
        }

        if direction == ">>>" {
            appendMI3Command(clean, into: &spans)
            return spans
        }

        appendMI3IncomingRecord(clean, prettyPrint: prettyPrint, into: &spans)
        return spans
    }

    /// Pretty-prints an LLDB/DAP JSON wire message (`>>>`, `<<<`, or `!!!`).
    public static func formatDAP(
        direction: String,
        payload: String,
        timestamp: Date? = Date(),
        prettyPrint: Bool = true
    ) -> [StyledLogSpan] {
        let clean = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        var spans: [StyledLogSpan] = []

        if let timestamp {
            spans.append(StyledLogSpan(formatTimestamp(timestamp) + " ", kind: .timestamp))
        }
        spans.append(StyledLogSpan("[LLDB/DAP]", kind: .badgeLLDB))
        spans.append(StyledLogSpan(" ", kind: .plain))
        spans.append(StyledLogSpan(direction, kind: directionKind(direction)))
        spans.append(StyledLogSpan(" ", kind: .plain))

        if direction == "!!!" {
            spans.append(StyledLogSpan(clean, kind: .statusError))
            return spans
        }

        if let data = clean.data(using: .utf8),
           let jsonObj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            if let dict = jsonObj as? [String: Any] {
                appendDAPSummaryHeader(dict, into: &spans)
                if prettyPrint {
                    spans.append(StyledLogSpan("\n  ", kind: .plain))
                    appendPrettyJSON(dict, indent: 2, into: &spans)
                } else {
                    spans.append(StyledLogSpan("  ", kind: .plain))
                    appendCompactJSON(dict, into: &spans)
                }
            } else {
                if prettyPrint {
                    spans.append(StyledLogSpan("\n  ", kind: .plain))
                    appendPrettyJSON(jsonObj, indent: 2, into: &spans)
                } else {
                    appendCompactJSON(jsonObj, into: &spans)
                }
            }
            return spans
        }

        appendHighlightedInlineText(clean, baseKind: .plain, into: &spans)
        return spans
    }

    /// Pretty-prints a JDWP wire packet message (`>>>`, `<<<`, or `!!!`).
    public static func formatJDWP(
        direction: String,
        payload: String,
        timestamp: Date? = Date(),
        prettyPrint: Bool = true
    ) -> [StyledLogSpan] {
        let clean = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        var spans: [StyledLogSpan] = []

        if let timestamp {
            spans.append(StyledLogSpan(formatTimestamp(timestamp) + " ", kind: .timestamp))
        }
        spans.append(StyledLogSpan("[JDWP]", kind: .badgeJDWP))
        spans.append(StyledLogSpan(" ", kind: .plain))
        spans.append(StyledLogSpan(direction, kind: directionKind(direction)))
        spans.append(StyledLogSpan(" ", kind: .plain))

        if direction == "!!!" {
            spans.append(StyledLogSpan(clean, kind: .statusError))
            return spans
        }

        if let data = clean.data(using: .utf8),
           let jsonObj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            if let dict = jsonObj as? [String: Any] {
                appendJDWPSummaryHeader(dict, into: &spans)
                if prettyPrint {
                    spans.append(StyledLogSpan("\n  ", kind: .plain))
                    appendPrettyJSON(dict, indent: 2, into: &spans)
                } else {
                    spans.append(StyledLogSpan("  ", kind: .plain))
                    appendCompactJSON(dict, into: &spans)
                }
            } else {
                if prettyPrint {
                    spans.append(StyledLogSpan("\n  ", kind: .plain))
                    appendPrettyJSON(jsonObj, indent: 2, into: &spans)
                } else {
                    appendCompactJSON(jsonObj, into: &spans)
                }
            }
            return spans
        }

        appendHighlightedInlineText(clean, baseKind: .plain, into: &spans)
        return spans
    }

    /// Formats a backend stderr line (`[GDB stderr]` / `[LLDB stderr]` / `[JDWP stderr]`).
    public static func formatStderr(
        source: LogBackendSource,
        text: String,
        timestamp: Date? = Date()
    ) -> [StyledLogSpan] {
        let clean = text.trimmingCharacters(in: .newlines)
        var spans: [StyledLogSpan] = []
        if let timestamp {
            spans.append(StyledLogSpan(formatTimestamp(timestamp) + " ", kind: .timestamp))
        }
        let label: String
        switch source {
        case .gdb:  label = "[GDB stderr]"
        case .lldb: label = "[LLDB stderr]"
        case .jdwp: label = "[JDWP stderr]"
        }
        spans.append(StyledLogSpan(label, kind: .directionErr))
        spans.append(StyledLogSpan(" ", kind: .plain))
        spans.append(StyledLogSpan(clean, kind: .statusError))
        return spans
    }

    /// Formats any in-app console entry (automatically detecting MI3/DAP/JDWP wire logs,
    /// raw JSON, prompts, addresses, errors, warnings, and key=value pairs).
    public static func formatConsoleEntry(
        stream: ConsoleStream,
        text: String,
        timestamp: Date? = nil,
        prettyPrint: Bool = true
    ) -> [StyledLogSpan] {
        let trimmed = text.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { return [] }

        // Detect tagged MI3/DAP/JDWP wire records routed into the log stream
        for dir in [">>>", "<<<", "!!!"] {
            let miPrefix = "[MI3 \(dir)] "
            if trimmed.hasPrefix(miPrefix) {
                let body = String(trimmed.dropFirst(miPrefix.count))
                return formatMI3(direction: dir, line: body, timestamp: timestamp, prettyPrint: prettyPrint)
            }
            let dapPrefix = "[DAP \(dir)] "
            if trimmed.hasPrefix(dapPrefix) {
                let body = String(trimmed.dropFirst(dapPrefix.count))
                return formatDAP(direction: dir, payload: body, timestamp: timestamp, prettyPrint: prettyPrint)
            }
            let jdwpPrefix = "[JDWP \(dir)] "
            if trimmed.hasPrefix(jdwpPrefix) {
                let body = String(trimmed.dropFirst(jdwpPrefix.count))
                return formatJDWP(direction: dir, payload: body, timestamp: timestamp, prettyPrint: prettyPrint)
            }
        }

        if trimmed.hasPrefix("[MI3 stderr] ") {
            return formatStderr(source: .gdb, text: String(trimmed.dropFirst(13)), timestamp: timestamp)
        }
        if trimmed.hasPrefix("[DAP stderr] ") {
            return formatStderr(source: .lldb, text: String(trimmed.dropFirst(13)), timestamp: timestamp)
        }
        if trimmed.hasPrefix("[JDWP stderr] ") {
            return formatStderr(source: .jdwp, text: String(trimmed.dropFirst(14)), timestamp: timestamp)
        }

        var spans: [StyledLogSpan] = []
        if let timestamp {
            spans.append(StyledLogSpan(formatTimestamp(timestamp) + " ", kind: .timestamp))
        }

        switch stream {
        case .debugger:
            spans.append(StyledLogSpan("[DBG] ", kind: .badgeGDB))
        case .target:
            spans.append(StyledLogSpan("[OUT] ", kind: .badgeTarget))
        case .monitor:
            spans.append(StyledLogSpan("[QEMU] ", kind: .badgeMonitor))
        case .log:
            spans.append(StyledLogSpan("[LOG] ", kind: .badgeSystem))
        }

        // If the entire console payload is a JSON object/array, pretty-print it
        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
           let data = trimmed.data(using: .utf8),
           let jsonObj = try? JSONSerialization.jsonObject(with: data, options: []) {
            if prettyPrint {
                spans.append(StyledLogSpan("\n  ", kind: .plain))
                appendPrettyJSON(jsonObj, indent: 2, into: &spans)
            } else {
                appendCompactJSON(jsonObj, into: &spans)
            }
            return spans
        }

        let baseKind: LogTokenKind
        switch stream {
        case .debugger: baseKind = .plain
        case .target: baseKind = .string
        case .monitor: baseKind = .badgeMonitor
        case .log:
            let lower = trimmed.lowercased()
            if lower.contains("error") || lower.contains("failed") || lower.contains("timed out") {
                baseKind = .statusError
            } else if lower.contains("warn") {
                baseKind = .statusWarn
            } else {
                baseKind = .dimmed
            }
        }

        appendHighlightedInlineText(trimmed, baseKind: baseKind, into: &spans)
        return spans
    }

    // MARK: - ANSI Terminal Renderer

    public static func renderANSI(
        _ spans: [StyledLogSpan],
        useColor: Bool = LogPrettyFormatter.ansiColorEnabledByDefault
    ) -> String {
        guard useColor else {
            return spans.map(\.text).joined()
        }

        var out = ""
        out.reserveCapacity(spans.reduce(0) { $0 + $1.text.count + 8 })
        for span in spans {
            guard !span.text.isEmpty else { continue }
            if let code = ansiCode(for: span.kind) {
                out.append(code)
                out.append(span.text)
                out.append("\u{1B}[0m")
            } else {
                out.append(span.text)
            }
        }
        return out
    }

    public static func renderPlain(_ spans: [StyledLogSpan]) -> String {
        spans.map(\.text).joined()
    }

    private static func ansiCode(for kind: LogTokenKind) -> String? {
        switch kind {
        case .plain:        return nil
        case .timestamp:    return "\u{1B}[90m"          // bright black / gray
        case .badgeGDB:     return "\u{1B}[1;36m"        // bold cyan
        case .badgeLLDB:    return "\u{1B}[1;35m"        // bold magenta
        case .badgeJDWP:    return "\u{1B}[1;93m"        // bold bright yellow (JVM amber)
        case .badgeMonitor: return "\u{1B}[1;34m"        // bold blue
        case .badgeTarget:  return "\u{1B}[1;32m"        // bold green
        case .badgeSystem:  return "\u{1B}[1;33m"        // bold yellow
        case .directionOut: return "\u{1B}[1;94m"        // bold bright blue
        case .directionIn:  return "\u{1B}[1;92m"        // bold bright green
        case .directionErr: return "\u{1B}[1;91m"        // bold bright red
        case .prompt:       return "\u{1B}[1;36m"        // bold cyan
        case .command:      return "\u{1B}[1;97m"        // bold bright white
        case .statusOK:     return "\u{1B}[1;32m"        // bold green
        case .statusWarn:   return "\u{1B}[1;33m"        // bold yellow
        case .statusError:  return "\u{1B}[1;91m"        // bold bright red
        case .key:          return "\u{1B}[36m"          // cyan
        case .string:       return "\u{1B}[32m"          // green
        case .number:       return "\u{1B}[35m"          // magenta
        case .address:      return "\u{1B}[93m"          // bright yellow
        case .boolean:      return "\u{1B}[94m"          // bright blue
        case .nullValue:    return "\u{1B}[90m"          // gray
        case .punctuation:  return "\u{1B}[90m"          // gray
        case .dimmed:       return "\u{1B}[2;37m"        // dim white
        }
    }

    // MARK: - JDWP Header Formatting

    private static func appendJDWPSummaryHeader(_ dict: [String: Any], into spans: inout [StyledLogSpan]) {
        let type = (dict["type"] as? String) ?? ""
        let id = dict["id"] as? Int
        let cmdName = (dict["name"] as? String) ?? "JDWP"
        let bytes = dict["bytes"] as? Int

        switch type {
        case "handshake":
            let target = (dict["target"] as? String) ?? ""
            let status = (dict["status"] as? String) ?? "JDWP-Handshake"
            spans.append(StyledLogSpan("handshake", kind: .dimmed))
            if !target.isEmpty {
                spans.append(StyledLogSpan("  ", kind: .plain))
                spans.append(StyledLogSpan(target, kind: .string))
            }
            spans.append(StyledLogSpan("  ", kind: .plain))
            spans.append(StyledLogSpan(status, kind: .statusOK))

        case "request":
            spans.append(StyledLogSpan("req", kind: .dimmed))
            if let id {
                spans.append(StyledLogSpan(" #\(id)", kind: .number))
            }
            spans.append(StyledLogSpan("  ", kind: .plain))
            spans.append(StyledLogSpan(cmdName, kind: .command))
            if let set = dict["set"] as? Int, let cmd = dict["command"] as? Int {
                spans.append(StyledLogSpan(" (\(set),\(cmd))", kind: .dimmed))
            }
            if let bytes {
                spans.append(StyledLogSpan("  [\(bytes)B]", kind: .number))
            }

        case "reply":
            let err = (dict["error"] as? Int) ?? 0
            let errName = (dict["errorName"] as? String) ?? ""
            spans.append(StyledLogSpan("res", kind: .dimmed))
            if let id {
                spans.append(StyledLogSpan(" #\(id)", kind: .number))
            }
            spans.append(StyledLogSpan("  ", kind: .plain))
            spans.append(StyledLogSpan(cmdName, kind: .command))
            spans.append(StyledLogSpan("  ", kind: .plain))
            if err == 0 {
                spans.append(StyledLogSpan("OK", kind: .statusOK))
            } else {
                let errLabel = errName.isEmpty ? "ERROR \(err)" : "ERROR \(err) (\(errName))"
                spans.append(StyledLogSpan(errLabel, kind: .statusError))
            }
            if let bytes {
                spans.append(StyledLogSpan("  [\(bytes)B]", kind: .number))
            }

        case "event":
            let events = (dict["events"] as? [String]) ?? []
            spans.append(StyledLogSpan("evt", kind: .dimmed))
            if let id, id != 0 {
                spans.append(StyledLogSpan(" #\(id)", kind: .number))
            }
            spans.append(StyledLogSpan("  ", kind: .plain))
            spans.append(StyledLogSpan(cmdName, kind: .command))
            if !events.isEmpty {
                let summary = events.joined(separator: ",")
                let warnEvents = Set(["BREAKPOINT", "SINGLE_STEP", "VM_DEATH", "EXCEPTION"])
                let evtKind: LogTokenKind = events.contains(where: warnEvents.contains) ? .statusWarn : .string
                spans.append(StyledLogSpan(" [", kind: .punctuation))
                spans.append(StyledLogSpan(summary, kind: evtKind))
                spans.append(StyledLogSpan("]", kind: .punctuation))
            }
            if let bytes {
                spans.append(StyledLogSpan("  [\(bytes)B]", kind: .number))
            }

        default:
            spans.append(StyledLogSpan(cmdName, kind: .command))
        }
    }

    // MARK: - DAP Header & Pretty JSON Formatting

    private static func appendDAPSummaryHeader(_ dict: [String: Any], into spans: inout [StyledLogSpan]) {
        let type = (dict["type"] as? String) ?? ""
        let seq = (dict["request_seq"] as? Int) ?? (dict["seq"] as? Int)

        switch type {
        case "request":
            let cmd = (dict["command"] as? String) ?? "request"
            spans.append(StyledLogSpan("req", kind: .dimmed))
            if let seq {
                spans.append(StyledLogSpan(" #\(seq)", kind: .number))
            }
            spans.append(StyledLogSpan("  ", kind: .plain))
            spans.append(StyledLogSpan(cmd, kind: .command))

        case "response":
            let cmd = (dict["command"] as? String) ?? "response"
            let ok = (dict["success"] as? Bool) ?? false
            spans.append(StyledLogSpan("res", kind: .dimmed))
            if let seq {
                spans.append(StyledLogSpan(" #\(seq)", kind: .number))
            }
            spans.append(StyledLogSpan("  ", kind: .plain))
            spans.append(StyledLogSpan(cmd, kind: .command))
            spans.append(StyledLogSpan("  ", kind: .plain))
            spans.append(StyledLogSpan(ok ? "OK" : "ERROR", kind: ok ? .statusOK : .statusError))
            if !ok, let msg = dict["message"] as? String, !msg.isEmpty {
                spans.append(StyledLogSpan(" (\(msg))", kind: .statusError))
            }

        case "event":
            let name = (dict["event"] as? String) ?? "event"
            spans.append(StyledLogSpan("evt", kind: .dimmed))
            spans.append(StyledLogSpan("  ", kind: .plain))
            let evtKind: LogTokenKind = (name == "stopped" || name == "exited" || name == "terminated")
                ? .statusWarn
                : .command
            spans.append(StyledLogSpan(name, kind: evtKind))
            if let body = dict["body"] as? [String: Any],
               let reason = body["reason"] as? String, !reason.isEmpty {
                spans.append(StyledLogSpan(" (", kind: .punctuation))
                spans.append(StyledLogSpan("reason", kind: .key))
                spans.append(StyledLogSpan(": ", kind: .punctuation))
                spans.append(StyledLogSpan(reason, kind: .string))
                spans.append(StyledLogSpan(")", kind: .punctuation))
            }

        default:
            spans.append(StyledLogSpan("json", kind: .dimmed))
        }
    }

    private static func appendPrettyJSON(_ value: Any, indent: Int, into spans: inout [StyledLogSpan]) {
        let pad = String(repeating: " ", count: indent)
        let innerPad = String(repeating: " ", count: indent + 2)

        if value is NSNull {
            spans.append(StyledLogSpan("null", kind: .nullValue))
            return
        }

        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                let b = num.boolValue
                spans.append(StyledLogSpan(b ? "true" : "false", kind: b ? .boolean : .statusWarn))
            } else {
                spans.append(StyledLogSpan(num.stringValue, kind: .number))
            }
            return
        }

        if let str = value as? String {
            let escaped = escapeJSONString(str)
            let kind: LogTokenKind = isHexAddressString(str) ? .address : .string
            spans.append(StyledLogSpan("\"\(escaped)\"", kind: kind))
            return
        }

        if let arr = value as? [Any] {
            if arr.isEmpty {
                spans.append(StyledLogSpan("[]", kind: .punctuation))
                return
            }
            spans.append(StyledLogSpan("[\n", kind: .punctuation))
            for (idx, elem) in arr.enumerated() {
                spans.append(StyledLogSpan(innerPad, kind: .plain))
                appendPrettyJSON(elem, indent: indent + 2, into: &spans)
                if idx < arr.count - 1 {
                    spans.append(StyledLogSpan(",", kind: .punctuation))
                }
                spans.append(StyledLogSpan("\n", kind: .plain))
            }
            spans.append(StyledLogSpan("\(pad)]", kind: .punctuation))
            return
        }

        if let dict = value as? [String: Any] {
            if dict.isEmpty {
                spans.append(StyledLogSpan("{}", kind: .punctuation))
                return
            }
            let sortedKeys = dict.keys.sorted()
            spans.append(StyledLogSpan("{\n", kind: .punctuation))
            for (idx, key) in sortedKeys.enumerated() {
                spans.append(StyledLogSpan(innerPad, kind: .plain))
                spans.append(StyledLogSpan("\"\(escapeJSONString(key))\"", kind: .key))
                spans.append(StyledLogSpan(": ", kind: .punctuation))
                if let val = dict[key] {
                    appendPrettyJSON(val, indent: indent + 2, into: &spans)
                } else {
                    spans.append(StyledLogSpan("null", kind: .nullValue))
                }
                if idx < sortedKeys.count - 1 {
                    spans.append(StyledLogSpan(",", kind: .punctuation))
                }
                spans.append(StyledLogSpan("\n", kind: .plain))
            }
            spans.append(StyledLogSpan("\(pad)}", kind: .punctuation))
            return
        }

        spans.append(StyledLogSpan(String(describing: value), kind: .plain))
    }

    private static func appendCompactJSON(_ value: Any, into spans: inout [StyledLogSpan]) {
        if value is NSNull {
            spans.append(StyledLogSpan("null", kind: .nullValue))
        } else if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                spans.append(StyledLogSpan(num.boolValue ? "true" : "false", kind: .boolean))
            } else {
                spans.append(StyledLogSpan(num.stringValue, kind: .number))
            }
        } else if let str = value as? String {
            let kind: LogTokenKind = isHexAddressString(str) ? .address : .string
            spans.append(StyledLogSpan("\"\(escapeJSONString(str))\"", kind: kind))
        } else if let arr = value as? [Any] {
            spans.append(StyledLogSpan("[", kind: .punctuation))
            for (idx, elem) in arr.enumerated() {
                if idx > 0 { spans.append(StyledLogSpan(", ", kind: .punctuation)) }
                appendCompactJSON(elem, into: &spans)
            }
            spans.append(StyledLogSpan("]", kind: .punctuation))
        } else if let dict = value as? [String: Any] {
            spans.append(StyledLogSpan("{", kind: .punctuation))
            for (idx, key) in dict.keys.sorted().enumerated() {
                if idx > 0 { spans.append(StyledLogSpan(", ", kind: .punctuation)) }
                spans.append(StyledLogSpan("\"\(escapeJSONString(key))\"", kind: .key))
                spans.append(StyledLogSpan(": ", kind: .punctuation))
                if let val = dict[key] {
                    appendCompactJSON(val, into: &spans)
                }
            }
            spans.append(StyledLogSpan("}", kind: .punctuation))
        }
    }

    // MARK: - GDB/MI3 Pretty Formatting

    private static func appendMI3Command(_ line: String, into spans: inout [StyledLogSpan]) {
        var idx = line.startIndex
        var tokenDigits = ""
        while idx < line.endIndex, line[idx].isNumber {
            tokenDigits.append(line[idx])
            idx = line.index(after: idx)
        }
        if !tokenDigits.isEmpty {
            spans.append(StyledLogSpan("#\(tokenDigits) ", kind: .number))
        }

        let rest = String(line[idx...])
        let parts = rest.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        if let cmd = parts.first {
            spans.append(StyledLogSpan(String(cmd), kind: .command))
            if parts.count > 1 {
                spans.append(StyledLogSpan(" ", kind: .plain))
                appendHighlightedInlineText(String(parts[1]), baseKind: .plain, into: &spans)
            }
        } else {
            spans.append(StyledLogSpan(rest, kind: .plain))
        }
    }

    private static func appendMI3IncomingRecord(
        _ line: String,
        prettyPrint: Bool,
        into spans: inout [StyledLogSpan]
    ) {
        guard let first = line.first else { return }

        // Stream records: ~"console", @"target", &"log"
        if (first == "~" || first == "@" || first == "&"), line.count >= 2 {
            let streamTag: String
            let tagKind: LogTokenKind
            switch first {
            case "~": streamTag = "~console"; tagKind = .badgeGDB
            case "@": streamTag = "@target"; tagKind = .badgeTarget
            default:  streamTag = "&log"; tagKind = .badgeSystem
            }
            spans.append(StyledLogSpan(streamTag + " ", kind: tagKind))
            let tail = String(line.dropFirst())
            if tail.hasPrefix("\"") && tail.hasSuffix("\"") && tail.count >= 2 {
                let inner = unescapeMIString(String(tail.dropFirst().dropLast()))
                let cleaned = inner.trimmingCharacters(in: .newlines)
                appendHighlightedInlineText(cleaned, baseKind: first == "@" ? .string : .plain, into: &spans)
            } else {
                appendHighlightedInlineText(tail, baseKind: .plain, into: &spans)
            }
            return
        }

        // Optional leading numeric token
        var idx = line.startIndex
        var tokenDigits = ""
        while idx < line.endIndex, line[idx].isNumber {
            tokenDigits.append(line[idx])
            idx = line.index(after: idx)
        }
        if !tokenDigits.isEmpty {
            spans.append(StyledLogSpan("#\(tokenDigits) ", kind: .number))
        }

        guard idx < line.endIndex else { return }
        let prefixChar = line[idx]
        if "^*+=".contains(prefixChar) {
            idx = line.index(after: idx)
            var recordClass = ""
            while idx < line.endIndex, line[idx] != "," {
                recordClass.append(line[idx])
                idx = line.index(after: idx)
            }

            let badge = "\(prefixChar)\(recordClass)"
            let classKind: LogTokenKind
            if prefixChar == "^" {
                switch recordClass {
                case "done", "connected", "exit": classKind = .statusOK
                case "running": classKind = .directionOut
                case "error": classKind = .statusError
                default: classKind = .command
                }
            } else if prefixChar == "*" {
                classKind = (recordClass == "stopped") ? .statusWarn : .directionOut
            } else {
                classKind = .dimmed
            }

            spans.append(StyledLogSpan(badge, kind: classKind))

            if idx < line.endIndex, line[idx] == "," {
                let payloadStart = line.index(after: idx)
                let payload = String(line[payloadStart...])
                if !payload.isEmpty {
                    if prettyPrint {
                        spans.append(StyledLogSpan("\n", kind: .plain))
                        appendPrettyMI3Payload(payload, baseIndent: 2, into: &spans)
                    } else {
                        spans.append(StyledLogSpan(" ", kind: .plain))
                        appendPrettyMI3Payload(payload, baseIndent: 0, compact: true, into: &spans)
                    }
                }
            }
            return
        }

        appendHighlightedInlineText(line, baseKind: .plain, into: &spans)
    }

    /// Recursively pretty-prints and colorizes GDB/MI3 comma-separated `key=val`, `{...}`, `[...]` payloads.
    private static func appendPrettyMI3Payload(
        _ text: String,
        baseIndent: Int,
        compact: Bool = false,
        into spans: inout [StyledLogSpan]
    ) {
        let chars = Array(text)
        var i = 0
        var depth = 0

        func indentString() -> String {
            guard !compact else { return "" }
            return String(repeating: " ", count: baseIndent + depth * 2)
        }

        if !compact {
            spans.append(StyledLogSpan(indentString(), kind: .plain))
        }

        while i < chars.count {
            let ch = chars[i]

            // Quoted string literal
            if ch == "\"" {
                var raw = "\""
                var content = ""
                i += 1
                while i < chars.count {
                    let c = chars[i]
                    raw.append(c)
                    if c == "\\" && i + 1 < chars.count {
                        i += 1
                        let esc = chars[i]
                        raw.append(esc)
                        content.append(esc)
                        i += 1
                        continue
                    }
                    if c == "\"" {
                        i += 1
                        break
                    }
                    content.append(c)
                    i += 1
                }
                let kind: LogTokenKind = isHexAddressString(content) ? .address : .string
                spans.append(StyledLogSpan(raw, kind: kind))
                continue
            }

            // Opening brace/bracket
            if ch == "{" || ch == "[" {
                let closeChar: Character = (ch == "{") ? "}" : "]"
                // Keep empty `{}` or `[]` on one line
                if i + 1 < chars.count && chars[i + 1] == closeChar {
                    spans.append(StyledLogSpan("\(ch)\(closeChar)", kind: .punctuation))
                    i += 2
                    continue
                }
                depth += 1
                if compact {
                    spans.append(StyledLogSpan(String(ch), kind: .punctuation))
                } else {
                    spans.append(StyledLogSpan("\(ch)\n", kind: .punctuation))
                    spans.append(StyledLogSpan(indentString(), kind: .plain))
                }
                i += 1
                continue
            }

            // Closing brace/bracket
            if ch == "}" || ch == "]" {
                depth = max(0, depth - 1)
                if compact {
                    spans.append(StyledLogSpan(String(ch), kind: .punctuation))
                } else {
                    spans.append(StyledLogSpan("\n\(indentString())", kind: .plain))
                    spans.append(StyledLogSpan(String(ch), kind: .punctuation))
                }
                i += 1
                continue
            }

            // Comma separator
            if ch == "," {
                if compact {
                    spans.append(StyledLogSpan(", ", kind: .punctuation))
                } else {
                    spans.append(StyledLogSpan(",\n", kind: .punctuation))
                    spans.append(StyledLogSpan(indentString(), kind: .plain))
                }
                i += 1
                continue
            }

            // Identifier / key before '='
            if ch.isLetter || ch == "_" {
                let start = i
                while i < chars.count, (chars[i].isLetter || chars[i].isNumber || chars[i] == "-" || chars[i] == "_") {
                    i += 1
                }
                let word = String(chars[start..<i])
                if i < chars.count && chars[i] == "=" {
                    spans.append(StyledLogSpan(word, kind: .key))
                    spans.append(StyledLogSpan(" = ", kind: .punctuation))
                    i += 1
                } else {
                    spans.append(StyledLogSpan(word, kind: .plain))
                }
                continue
            }

            spans.append(StyledLogSpan(String(ch), kind: .punctuation))
            i += 1
        }
    }

    // MARK: - Inline Console Highlighter

    private static func appendHighlightedInlineText(
        _ text: String,
        baseKind: LogTokenKind,
        into spans: inout [StyledLogSpan]
    ) {
        let chars = Array(text)
        var i = 0
        var buffer = ""

        func flushBuffer() {
            if !buffer.isEmpty {
                spans.append(StyledLogSpan(buffer, kind: baseKind))
                buffer.removeAll(keepingCapacity: true)
            }
        }

        outer: while i < chars.count {
            let ch = chars[i]

            // Prompts: (gdb), (lldb), (jdwp), (qemu)
            if ch == "(" {
                let tail = String(chars[i..<min(chars.count, i + 7)])
                for p in ["(gdb)", "(lldb)", "(jdwp)", "(qemu)"] {
                    if tail.hasPrefix(p) {
                        flushBuffer()
                        spans.append(StyledLogSpan(p, kind: .prompt))
                        i += p.count
                        continue outer
                    }
                }
            }

            // Quoted string
            if ch == "\"" {
                flushBuffer()
                var str = "\""
                i += 1
                while i < chars.count {
                    let c = chars[i]
                    str.append(c)
                    if c == "\\" && i + 1 < chars.count {
                        i += 1
                        str.append(chars[i])
                        i += 1
                        continue
                    }
                    i += 1
                    if c == "\"" { break }
                }
                spans.append(StyledLogSpan(str, kind: .string))
                continue
            }

            // Hex address literal: 0x...
            if ch == "0", i + 2 < chars.count, (chars[i + 1] == "x" || chars[i + 1] == "X"), chars[i + 2].isHexDigit {
                let prevIsWord = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber || chars[i - 1] == "_")
                if !prevIsWord {
                    flushBuffer()
                    let start = i
                    i += 2
                    while i < chars.count, chars[i].isHexDigit {
                        i += 1
                    }
                    spans.append(StyledLogSpan(String(chars[start..<i]), kind: .address))
                    continue
                }
            }

            // CLI flag (e.g. -s, --all)
            if ch == "-", i + 1 < chars.count, (chars[i + 1].isLetter || chars[i + 1] == "-") {
                let prevIsSpace = (i == 0 || chars[i - 1].isWhitespace)
                if prevIsSpace {
                    flushBuffer()
                    let start = i
                    while i < chars.count, !chars[i].isWhitespace {
                        i += 1
                    }
                    spans.append(StyledLogSpan(String(chars[start..<i]), kind: .key))
                    continue
                }
            }

            // Register prefix ($rax, $pc, $sp)
            if ch == "$", i + 1 < chars.count, (chars[i + 1].isLetter || chars[i + 1] == "_") {
                flushBuffer()
                let start = i
                i += 1
                while i < chars.count, (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") {
                    i += 1
                }
                spans.append(StyledLogSpan(String(chars[start..<i]), kind: .key))
                continue
            }

            // Word tokens (error/warning keywords, key=value)
            if ch.isLetter || ch == "_" {
                let start = i
                while i < chars.count, (chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "-") {
                    i += 1
                }
                let word = String(chars[start..<i])
                let lower = word.lowercased()

                if i < chars.count && chars[i] == "=" {
                    flushBuffer()
                    spans.append(StyledLogSpan(word, kind: .key))
                    spans.append(StyledLogSpan("=", kind: .punctuation))
                    i += 1
                    continue
                }

                if ["error", "failed", "fatal", "sigsegv", "sigabrt", "sigbus", "sigill"].contains(lower) {
                    flushBuffer()
                    spans.append(StyledLogSpan(word, kind: .statusError))
                    continue
                }
                if ["warning", "warn", "sigtrap", "sigint", "stopped", "breakpoint"].contains(lower) {
                    flushBuffer()
                    spans.append(StyledLogSpan(word, kind: .statusWarn))
                    continue
                }
                if ["connected", "loaded", "ok", "running"].contains(lower) {
                    flushBuffer()
                    spans.append(StyledLogSpan(word, kind: .statusOK))
                    continue
                }

                buffer.append(word)
                continue
            }

            buffer.append(ch)
            i += 1
        }

        flushBuffer()
    }

    // MARK: - String Helpers

    private static func directionKind(_ direction: String) -> LogTokenKind {
        switch direction {
        case ">>>": return .directionOut
        case "<<<": return .directionIn
        default:    return .directionErr
        }
    }

    private static func isHexAddressString(_ s: String) -> Bool {
        guard s.count >= 3, (s.hasPrefix("0x") || s.hasPrefix("0X")) else { return false }
        return s.dropFirst(2).allSatisfy(\.isHexDigit)
    }

    private static func escapeJSONString(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "\"": out.append("\\\"")
            case "\\": out.append("\\\\")
            case "\n": out.append("\\n")
            case "\r": out.append("\\r")
            case "\t": out.append("\\t")
            default:   out.append(ch)
            }
        }
        return out
    }

    private static func unescapeMIString(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "\\", s.index(after: i) < s.endIndex {
                let next = s[s.index(after: i)]
                switch next {
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                default:
                    out.append("\\")
                    out.append(next)
                }
                i = s.index(i, offsetBy: 2)
            } else {
                out.append(c)
                i = s.index(after: i)
            }
        }
        return out
    }
}

public extension LogPrettyFormatter {
    /// Formats a structured `WireTraceRecord` directly without string prefix sniffing.
    static func formatWireTrace(
        _ trace: WireTraceRecord,
        prettyPrint: Bool = true
    ) -> [StyledLogSpan] {
        let dir = trace.direction.rawValue
        let mappedDir = (dir == "ERR") ? "!!!" : dir
        switch trace.wireProtocol {
        case .gdbMI3:
            return formatMI3(
                direction: mappedDir,
                line: trace.rawPayload,
                timestamp: trace.timestamp,
                prettyPrint: prettyPrint
            )
        case .lldbDAP:
            return formatDAP(
                direction: mappedDir,
                payload: trace.rawPayload,
                timestamp: trace.timestamp,
                prettyPrint: prettyPrint
            )
        case .jdwp:
            return formatJDWP(
                direction: mappedDir,
                payload: trace.rawPayload,
                timestamp: trace.timestamp,
                prettyPrint: prettyPrint
            )
        case .mock, .custom:
            var spans: [StyledLogSpan] = [
                StyledLogSpan(formatTimestamp(trace.timestamp) + " ", kind: .timestamp),
                StyledLogSpan("[\(trace.wireProtocol.rawValue)]", kind: .badgeSystem),
                StyledLogSpan(" ", kind: .plain),
                StyledLogSpan(dir, kind: trace.direction == .outbound ? .directionOut : (trace.direction == .inbound ? .directionIn : .directionErr)),
                StyledLogSpan(" ", kind: .plain)
            ]
            spans.append(StyledLogSpan(trace.summary.isEmpty ? trace.rawPayload : "\(trace.summary) \(trace.rawPayload)", kind: .plain))
            return spans
        }
    }
}
