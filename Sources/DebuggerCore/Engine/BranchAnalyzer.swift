import Foundation

/// Computes OllyDbg/x64dbg-style gutter jump arrows and evaluates branch conditions live from CPU flags.
public enum BranchAnalyzer {
    public static func analyze(
        items: [DisassemblyItem],
        architecture: TargetArchitecture,
        activePC: Address?,
        registers: [RegisterValue]
    ) -> [BranchArrow] {
        var addressToRow: [Address: Int] = [:]
        var instructions: [(row: Int, ins: DisassemblyInstruction)] = []

        for (idx, item) in items.enumerated() {
            if case .instruction(let ins) = item.kind {
                addressToRow[ins.address] = idx
                instructions.append((idx, ins))
            }
        }

        let regMap = Dictionary(
            registers.compactMap { reg -> (String, UInt64)? in
                guard let val = reg.numericValue else { return nil }
                return (reg.name.lowercased(), val)
            },
            uniquingKeysWith: { first, _ in first }
        )

        struct RawEdge {
            let sourceAddress: Address
            let targetAddress: Address
            let sourceRow: Int
            let targetRow: Int?
            let kind: BranchKind
            let evaluation: BranchEvaluation
            var span: Int {
                guard let t = targetRow else { return Int.max }
                return abs(t - sourceRow)
            }
        }

        var rawEdges: [RawEdge] = []
        for (row, ins) in instructions {
            guard let (kind, target) = parseBranch(instruction: ins, architecture: architecture) else {
                continue
            }
            // Calls (bl / call) are included too. Their targets usually live outside the visible
            // window, in which case the canvas renders a short off-screen stub instead of a full arrow.
            let targetRow = addressToRow[target]
            let isCurrentPC = (activePC == ins.address)
            let eval: BranchEvaluation
            if isCurrentPC {
                eval = evaluateBranch(
                    instruction: ins,
                    kind: kind,
                    architecture: architecture,
                    registers: regMap
                )
            } else {
                eval = .unknown
            }

            rawEdges.append(RawEdge(
                sourceAddress: ins.address,
                targetAddress: target,
                sourceRow: row,
                targetRow: targetRow,
                kind: kind,
                evaluation: eval
            ))
        }

        // Assign non-overlapping lanes (shortest spans innermost = lane 0)
        rawEdges.sort { $0.span < $1.span }
        var laneOccupancy: [[ClosedRange<Int>]] = []
        var arrows: [BranchArrow] = []
        let lastRow = max(0, items.count - 1)

        for edge in rawEdges {
            // Off-screen jumps are drawn to the top/bottom edge, so reserve that whole span.
            // Off-screen calls only draw a stub at the source row.
            let farRow: Int
            if let t = edge.targetRow {
                farRow = t
            } else if edge.kind == .call {
                farRow = edge.sourceRow
            } else {
                farRow = edge.targetAddress < edge.sourceAddress ? 0 : lastRow
            }
            let low = min(edge.sourceRow, farRow)
            let high = max(edge.sourceRow, farRow)
            let range = low...high

            var chosenLane = 0
            while chosenLane < laneOccupancy.count {
                let overlaps = laneOccupancy[chosenLane].contains { existing in
                    existing.overlaps(range)
                }
                if !overlaps { break }
                chosenLane += 1
            }
            if chosenLane == laneOccupancy.count {
                laneOccupancy.append([])
            }
            laneOccupancy[chosenLane].append(range)

            arrows.append(BranchArrow(
                sourceAddress: edge.sourceAddress,
                targetAddress: edge.targetAddress,
                sourceRow: edge.sourceRow,
                targetRow: edge.targetRow,
                lane: chosenLane,
                kind: edge.kind,
                evaluation: edge.evaluation
            ))
        }

        return arrows
    }

    private static func parseBranch(
        instruction: DisassemblyInstruction,
        architecture: TargetArchitecture
    ) -> (BranchKind, Address)? {
        let mn = instruction.mnemonic.lowercased()
        let kind: BranchKind?

        switch architecture {
        case .aarch64:
            if mn == "b" {
                kind = .unconditional
            } else if mn == "bl" || mn == "blr" {
                kind = .call
            } else if mn.hasPrefix("b.") || mn == "cbz" || mn == "cbnz" || mn == "tbz" || mn == "tbnz" {
                kind = .conditional
            } else {
                kind = nil
            }
        case .x86_64, .x86_32, .x86_16:
            if mn == "jmp" || mn == "jmpq" {
                kind = .unconditional
            } else if mn == "call" || mn == "callq" {
                kind = .call
            } else if mn.hasPrefix("j") || mn.hasPrefix("loop") {
                kind = .conditional
            } else {
                kind = nil
            }
        case .jvm:
            if mn == "goto" || mn == "goto_w" || mn == "jsr" || mn == "jsr_w" {
                kind = .unconditional
            } else if mn.hasPrefix("if") {
                kind = .conditional
            } else {
                kind = nil
            }
        default:
            if mn == "j" || mn == "jmp" || mn == "b" {
                kind = .unconditional
            } else if mn.hasPrefix("b") || mn.hasPrefix("j") {
                kind = .conditional
            } else {
                kind = nil
            }
        }

        guard let resolvedKind = kind else { return nil }
        guard let targetAddr = extractTargetAddress(from: instruction.operands) else { return nil }
        return (resolvedKind, targetAddr)
    }

    private static func extractTargetAddress(from operands: String) -> Address? {
        // Look for the last hex literal (e.g., "x0, 0xffff8000001024c0 <kmain+0x40>" or "0x4012a0")
        let parts = operands.split { ch in
            ch.isWhitespace || ch == "," || ch == "<" || ch == ">" || ch == "(" || ch == ")"
        }
        for part in parts.reversed() {
            let s = String(part)
            if s.hasPrefix("0x") || s.hasPrefix("0X"), let addr = Address(hexString: s) {
                return addr
            }
        }
        return nil
    }

    private static func evaluateBranch(
        instruction: DisassemblyInstruction,
        kind: BranchKind,
        architecture: TargetArchitecture,
        registers: [String: UInt64]
    ) -> BranchEvaluation {
        if kind == .unconditional || kind == .call { return .taken }
        let mn = instruction.mnemonic.lowercased()

        switch architecture {
        case .x86_64, .x86_32, .x86_16:
            guard let flags = registers["eflags"] ?? registers["rflags"] else { return .unknown }
            let cf = (flags & (1 << 0)) != 0
            let pf = (flags & (1 << 2)) != 0
            let zf = (flags & (1 << 6)) != 0
            let sf = (flags & (1 << 7)) != 0
            let of = (flags & (1 << 11)) != 0

            switch mn {
            case "je", "jz": return zf ? .taken : .notTaken
            case "jne", "jnz": return !zf ? .taken : .notTaken
            case "jc", "jb", "jnae": return cf ? .taken : .notTaken
            case "jnc", "jae", "jnb": return !cf ? .taken : .notTaken
            case "jbe", "jna": return (cf || zf) ? .taken : .notTaken
            case "ja", "jnbe": return (!cf && !zf) ? .taken : .notTaken
            case "jl", "jnge": return (sf != of) ? .taken : .notTaken
            case "jge", "jnl": return (sf == of) ? .taken : .notTaken
            case "jle", "jng": return (zf || sf != of) ? .taken : .notTaken
            case "jg", "jnle": return (!zf && sf == of) ? .taken : .notTaken
            case "js": return sf ? .taken : .notTaken
            case "jns": return !sf ? .taken : .notTaken
            case "jo": return of ? .taken : .notTaken
            case "jno": return !of ? .taken : .notTaken
            case "jp", "jpe": return pf ? .taken : .notTaken
            case "jnp", "jpo": return !pf ? .taken : .notTaken
            default: return .unknown
            }

        case .aarch64:
            if mn == "cbz" || mn == "cbnz" {
                let firstOp = instruction.operands.split(separator: ",").first?
                    .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
                let normalized = firstOp.hasPrefix("w") ? "x" + firstOp.dropFirst() : firstOp
                if let val = registers[normalized] {
                    let masked = firstOp.hasPrefix("w") ? (val & 0xFFFF_FFFF) : val
                    let isZero = masked == 0
                    return (mn == "cbz" ? isZero : !isZero) ? .taken : .notTaken
                }
                return .unknown
            }

            guard let cpsr = registers["cpsr"] ?? registers["pstate"] else { return .unknown }
            let n = (cpsr & (1 << 31)) != 0
            let z = (cpsr & (1 << 30)) != 0
            let c = (cpsr & (1 << 29)) != 0
            let v = (cpsr & (1 << 28)) != 0

            switch mn {
            case "b.eq": return z ? .taken : .notTaken
            case "b.ne": return !z ? .taken : .notTaken
            case "b.cs", "b.hs": return c ? .taken : .notTaken
            case "b.cc", "b.lo": return !c ? .taken : .notTaken
            case "b.mi": return n ? .taken : .notTaken
            case "b.pl": return !n ? .taken : .notTaken
            case "b.vs": return v ? .taken : .notTaken
            case "b.vc": return !v ? .taken : .notTaken
            case "b.hi": return (c && !z) ? .taken : .notTaken
            case "b.ls": return (!c || z) ? .taken : .notTaken
            case "b.ge": return (n == v) ? .taken : .notTaken
            case "b.lt": return (n != v) ? .taken : .notTaken
            case "b.gt": return (!z && n == v) ? .taken : .notTaken
            case "b.le": return (z || n != v) ? .taken : .notTaken
            case "b.al": return .taken
            default: return .unknown
            }

        default:
            return .unknown
        }
    }
}
