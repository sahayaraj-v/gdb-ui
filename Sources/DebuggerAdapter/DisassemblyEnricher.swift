import Foundation
import DebuggerCore

/// Adapter-owned disassembly normalizer & enricher:
/// - Invokes `JVMBytecodeDecoder` when a driver supplies raw `.bytecode(...)` payloads,
/// - Injects cached source line headers in `.mixedSourceAndAssembly` mode,
/// - Populates `semanticOperandTokens` with canonical register aliases so canvases highlight accurately,
/// - Attaches missing reference docs via `InstructionDocumentationProvider`.
public struct DisassemblyEnricher: Sendable {
    public init() {}

    public func buildItems(
        from payload: DriverDisassemblyPayload,
        mode: DisassemblyMode,
        syntax: DisassemblySyntax,
        architecture: TargetArchitecture,
        searchRoots: [String],
        sourceCache: SourceFileCache,
        driver: (any DebuggerDriver)?
    ) async -> [DisassemblyItem] {
        let rawInstructions: [DisassemblyInstruction]
        switch payload {
        case .native(let instructions):
            rawInstructions = instructions
        case .bytecode(let scopeID, let methodName, let sourceFile, let rawBytes, let lineByBCI):
            rawInstructions = JVMBytecodeDecoder.decode(
                bytes: rawBytes,
                scopeID: scopeID,
                methodName: methodName,
                sourceFile: sourceFile,
                lineByBCI: lineByBCI
            )
        }

        let enriched = rawInstructions.map { ins in
            enrichInstruction(ins, architecture: architecture, syntax: syntax)
        }

        guard mode == .mixedSourceAndAssembly else {
            return enriched.map(DisassemblyItem.init(instruction:))
        }

        var items: [DisassemblyItem] = []
        items.reserveCapacity(enriched.count + 16)

        var lastFile: String?
        var lastLine: Int?

        for ins in enriched {
            if let file = ins.sourceFile, let line = ins.sourceLine, line > 0 {
                if file != lastFile || line != lastLine {
                    lastFile = file
                    lastLine = line
                    var lineText: String?
                    if let resolved = await sourceCache.lines(
                        for: file,
                        relativeFile: file,
                        searchRoots: searchRoots,
                        driver: driver
                    ), line - 1 < resolved.lines.count {
                        lineText = resolved.lines[line - 1].trimmingCharacters(in: .whitespaces)
                    }
                    items.append(DisassemblyItem(sourceFile: file, line: line, text: lineText))
                }
            }
            items.append(DisassemblyItem(instruction: ins))
        }

        return items
    }

    public func enrichInstruction(
        _ ins: DisassemblyInstruction,
        architecture: TargetArchitecture,
        syntax: DisassemblySyntax
    ) -> DisassemblyInstruction {
        var copy = ins

        if copy.semanticOperandTokens.isEmpty && !copy.operands.isEmpty {
            copy.semanticOperandTokens = tokenizeOperands(copy.operands, architecture: architecture)
        }

        if copy.comment == nil || copy.comment?.isEmpty == true {
            if let doc = InstructionDocumentationProvider.lookup(
                instruction: copy,
                architecture: architecture,
                syntax: syntax
            ) {
                // Attach concise one-line summary comment if instruction lacked compiler annotation
                if let firstSentence = doc.summary.split(separator: ".").first {
                    copy.comment = String(firstSentence)
                }
            }
        }

        return copy
    }

    /// Classifies raw operand tokens and normalizes register aliases (`w0` -> `x0`, `eax`/`ax`/`al` -> `rax`).
    public func tokenizeOperands(
        _ operands: String,
        architecture: TargetArchitecture
    ) -> [OperandToken] {
        guard !operands.isEmpty else { return [] }
        var rawTokens: [String] = []
        var current = ""
        for ch in operands {
            if ch.isLetter || ch.isNumber || ch == "_" || ch == "." || ch == "$" || ch == "%" || ch == "#" {
                current.append(ch)
            } else {
                if !current.isEmpty {
                    rawTokens.append(current)
                    current = ""
                }
                rawTokens.append(String(ch))
            }
        }
        if !current.isEmpty { rawTokens.append(current) }

        return rawTokens.map { token in
            classifyToken(token, architecture: architecture)
        }
    }

    private func classifyToken(_ token: String, architecture: TargetArchitecture) -> OperandToken {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count == 1 && !trimmed.first!.isLetter && !trimmed.first!.isNumber {
            return OperandToken(text: token, kind: .punctuation)
        }

        let strippedPercent = trimmed.hasPrefix("%") ? String(trimmed.dropFirst()) : trimmed
        let strippedImm = trimmed.hasPrefix("#") || trimmed.hasPrefix("$") ? String(trimmed.dropFirst()) : trimmed

        if let addr = Address(hexString: strippedImm) {
            let kind: OperandTokenKind = (trimmed.hasPrefix("#") || trimmed.hasPrefix("$")) ? .immediate : .memoryAddress
            return OperandToken(text: token, kind: kind, addressValue: addr)
        }

        if (trimmed.hasPrefix("#") || trimmed.hasPrefix("$")), Int(strippedImm) != nil {
            return OperandToken(text: token, kind: .immediate)
        }

        if Int(trimmed) != nil {
            return OperandToken(text: token, kind: .immediate)
        }

        if let canonical = canonicalRegisterName(for: strippedPercent, architecture: architecture) {
            return OperandToken(text: token, kind: .register, canonicalRegister: canonical)
        }

        return OperandToken(text: token, kind: .symbol)
    }

    public func canonicalRegisterName(for raw: String, architecture: TargetArchitecture) -> String? {
        let lower = raw.lowercased()
        switch architecture {
        case .aarch64:
            if lower == "sp" || lower == "wsp" { return "sp" }
            if lower == "lr" { return "x30" }
            if lower == "fp" { return "x29" }
            if lower == "xzr" || lower == "wzr" { return "xzr" }
            if lower == "pc" || lower == "cpsr" || lower == "pstate" { return lower }
            if (lower.hasPrefix("x") || lower.hasPrefix("w")),
               let idx = Int(lower.dropFirst()), idx >= 0 && idx <= 30 {
                return "x\(idx)"
            }
            if lower.hasPrefix("v") || lower.hasPrefix("q") || lower.hasPrefix("d") || lower.hasPrefix("s"),
               let idx = Int(lower.dropFirst()), idx >= 0 && idx <= 31 {
                return "v\(idx)"
            }
            return nil

        case .x86_64, .x86_32, .x86_16:
            let gprMap: [String: String] = [
                "rax": "rax", "eax": "rax", "ax": "rax", "al": "rax", "ah": "rax",
                "rbx": "rbx", "ebx": "rbx", "bx": "rbx", "bl": "rbx", "bh": "rbx",
                "rcx": "rcx", "ecx": "rcx", "cx": "rcx", "cl": "rcx", "ch": "rcx",
                "rdx": "rdx", "edx": "rdx", "dx": "rdx", "dl": "rdx", "dh": "rdx",
                "rsi": "rsi", "esi": "rsi", "si": "rsi", "sil": "rsi",
                "rdi": "rdi", "edi": "rdi", "di": "rdi", "dil": "rdi",
                "rbp": "rbp", "ebp": "rbp", "bp": "rbp", "bpl": "rbp",
                "rsp": "rsp", "esp": "rsp", "sp": "rsp", "spl": "rsp",
                "rip": "rip", "eip": "rip", "eflags": "eflags", "rflags": "eflags"
            ]
            if let mapped = gprMap[lower] { return mapped }
            for n in 8...15 {
                if lower == "r\(n)" || lower == "r\(n)d" || lower == "r\(n)w" || lower == "r\(n)b" {
                    return "r\(n)"
                }
            }
            if lower.hasPrefix("xmm") || lower.hasPrefix("ymm") || lower.hasPrefix("zmm") {
                return lower
            }
            return nil

        case .riscv64:
            if ["ra", "sp", "gp", "tp", "fp", "pc"].contains(lower) { return lower }
            if lower.hasPrefix("x"), let idx = Int(lower.dropFirst()), idx >= 0 && idx <= 31 {
                return lower
            }
            if lower.hasPrefix("a") || lower.hasPrefix("t") || lower.hasPrefix("s") {
                if Int(lower.dropFirst()) != nil { return lower }
            }
            return nil

        case .arm32:
            if ["sp", "lr", "pc", "cpsr"].contains(lower) { return lower }
            if lower.hasPrefix("r"), let idx = Int(lower.dropFirst()), idx >= 0 && idx <= 15 {
                return lower
            }
            return nil

        case .jvm:
            if lower.hasPrefix("slot_") { return lower }
            return nil

        case .unknown:
            return nil
        }
    }
}
