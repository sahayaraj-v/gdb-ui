import Foundation

/// Pure-Swift, architecture-aware instruction reference lookup providing syntax and concise
/// descriptions for AArch64, x86/x86-64 (Intel & AT&T), RISC-V 64, and ARM32 instructions.
public enum InstructionDocumentationProvider {
    private struct DocEntry: Sendable {
        let syntax: String
        let summary: String
        let details: String?

        init(_ syntax: String, _ summary: String, details: String? = nil) {
            self.syntax = syntax
            self.summary = summary
            self.details = details
        }
    }

    private struct X86DocEntry: Sendable {
        let intel: String
        let att: String
        let summary: String
        let details: String?

        init(_ intel: String, att: String? = nil, _ summary: String, details: String? = nil) {
            self.intel = intel
            self.att = att ?? intel
            self.summary = summary
            self.details = details
        }
    }

    // MARK: - Public Lookup API

    public static func lookup(
        instruction: DisassemblyInstruction,
        architecture: TargetArchitecture,
        syntax: DisassemblySyntax = .intel
    ) -> InstructionDocumentation? {
        lookup(
            mnemonic: instruction.mnemonic,
            operands: instruction.operands,
            architecture: architecture,
            syntax: syntax
        )
    }

    public static func lookup(
        mnemonic: String,
        operands: String = "",
        architecture: TargetArchitecture,
        syntax: DisassemblySyntax = .intel
    ) -> InstructionDocumentation? {
        let cleaned = mnemonic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return nil }

        switch architecture {
        case .aarch64:
            return lookupAArch64(cleaned)
        case .x86_64, .x86_32, .x86_16:
            return lookupX86(cleaned, operands: operands, syntax: syntax)
        case .riscv64:
            return lookupRISCV64(cleaned)
        case .arm32:
            return lookupARM32(cleaned)
        case .jvm:
            return lookupJVM(cleaned)
        case .unknown:
            return lookupAArch64(cleaned)
                ?? lookupX86(cleaned, operands: operands, syntax: syntax)
                ?? lookupRISCV64(cleaned)
                ?? lookupARM32(cleaned)
                ?? lookupJVM(cleaned)
        }
    }

    // MARK: - JVM Bytecode Lookup

    private static func lookupJVM(_ mn: String) -> InstructionDocumentation? {
        if let entry = jvmTable[mn] {
            return InstructionDocumentation(
                mnemonic: mn,
                syntax: entry.syntax,
                summary: entry.summary,
                details: entry.details
            )
        }
        if mn.hasPrefix("iload_") || mn.hasPrefix("lload_") || mn.hasPrefix("fload_") || mn.hasPrefix("dload_") || mn.hasPrefix("aload_") {
            return InstructionDocumentation(
                mnemonic: mn,
                syntax: mn,
                summary: "Load local variable onto operand stack",
                details: "Shorthand load for local variable slot \(mn.split(separator: "_").last ?? "")."
            )
        }
        if mn.hasPrefix("istore_") || mn.hasPrefix("lstore_") || mn.hasPrefix("fstore_") || mn.hasPrefix("dstore_") || mn.hasPrefix("astore_") {
            return InstructionDocumentation(
                mnemonic: mn,
                syntax: mn,
                summary: "Store top of operand stack into local variable",
                details: "Shorthand store into local variable slot \(mn.split(separator: "_").last ?? "")."
            )
        }
        if mn.hasPrefix("iconst_") || mn.hasPrefix("lconst_") || mn.hasPrefix("fconst_") || mn.hasPrefix("dconst_") {
            return InstructionDocumentation(
                mnemonic: mn,
                syntax: mn,
                summary: "Push constant onto operand stack",
                details: "Pushes a small compile-time constant without a constant-pool lookup."
            )
        }
        if mn.hasPrefix("if") {
            return InstructionDocumentation(
                mnemonic: mn,
                syntax: "\(mn) <bci>",
                summary: "Conditional bytecode branch",
                details: "Pops value(s) from the operand stack and branches to target bytecode index if condition holds."
            )
        }
        return nil
    }

    private static let jvmTable: [String: (syntax: String, summary: String, details: String)] = [
        "nop": ("nop", "No operation", "Does nothing."),
        "aconst_null": ("aconst_null", "Push null reference", "Pushes a null object reference onto the operand stack."),
        "bipush": ("bipush <byte>", "Push signed byte as int", "Sign-extends an 8-bit immediate to int and pushes it."),
        "sipush": ("sipush <short>", "Push signed short as int", "Sign-extends a 16-bit immediate to int and pushes it."),
        "ldc": ("ldc #<index>", "Push constant from constant pool", "Pushes an int, float, String, or Class constant."),
        "ldc_w": ("ldc_w #<index>", "Push constant (wide index)", "Pushes a constant from the constant pool using a 16-bit index."),
        "ldc2_w": ("ldc2_w #<index>", "Push long/double constant", "Pushes a 64-bit long or double constant from the constant pool."),
        "dup": ("dup", "Duplicate top stack value", "Duplicates the top word on the operand stack."),
        "pop": ("pop", "Pop top stack value", "Discards the top word on the operand stack."),
        "iadd": ("iadd", "Add two ints", "Pops two ints, pushes their sum."),
        "isub": ("isub", "Subtract two ints", "Pops two ints, pushes value1 - value2."),
        "imul": ("imul", "Multiply two ints", "Pops two ints, pushes their product."),
        "idiv": ("idiv", "Divide two ints", "Pops two ints, pushes value1 / value2."),
        "iinc": ("iinc <slot>, <delta>", "Increment local int", "Adds a signed byte constant directly to a local int variable."),
        "goto": ("goto <bci>", "Unconditional branch", "Jumps to the target bytecode index within the method."),
        "return": ("return", "Return void from method", "Exits the current void method."),
        "ireturn": ("ireturn", "Return int from method", "Returns the top int value to the caller."),
        "lreturn": ("lreturn", "Return long from method", "Returns the top long value to the caller."),
        "areturn": ("areturn", "Return object reference", "Returns the top object reference to the caller."),
        "getstatic": ("getstatic #<index>", "Get static field", "Pushes the value of a static class field."),
        "putstatic": ("putstatic #<index>", "Set static field", "Stores the top stack value into a static class field."),
        "getfield": ("getfield #<index>", "Get instance field", "Pops objectref and pushes the value of its field."),
        "putfield": ("putfield #<index>", "Set instance field", "Pops value and objectref, stores value into field."),
        "invokevirtual": ("invokevirtual #<index>", "Invoke instance method", "Dispatches an instance method based on runtime class."),
        "invokespecial": ("invokespecial #<index>", "Invoke constructor/private/super", "Directly invokes <init>, private, or superclass method."),
        "invokestatic": ("invokestatic #<index>", "Invoke static method", "Invokes a class (static) method."),
        "invokeinterface": ("invokeinterface #<index>", "Invoke interface method", "Dispatches an interface method on the target object."),
        "invokedynamic": ("invokedynamic #<index>", "Invoke dynamic call site", "Invokes a bootstrap-linked dynamic call site (e.g. lambdas)."),
        "new": ("new #<index>", "Allocate new object", "Allocates an uninitialized object instance and pushes its reference."),
        "athrow": ("athrow", "Throw exception", "Throws the Throwable reference at the top of the operand stack.")
    ]

    // MARK: - AArch64 Lookup

    private static func lookupAArch64(_ mn: String) -> InstructionDocumentation? {
        if let entry = aarch64Table[mn] {
            return InstructionDocumentation(
                mnemonic: mn.uppercased(),
                syntax: entry.syntax,
                summary: entry.summary,
                details: entry.details
            )
        }

        // Conditional branches: b.<cond> (e.g. b.eq, b.hs, b.lo, b.ne)
        if mn.hasPrefix("b.") {
            let cond = String(mn.dropFirst(2))
            if let desc = armConditionCodes[cond] {
                return InstructionDocumentation(
                    mnemonic: mn.uppercased(),
                    syntax: "\(mn) <label>",
                    summary: "Branch if \(desc.text)",
                    details: "Condition: \(desc.flags). PC-relative conditional branch."
                )
            }
        }

        // Flag-setting 's' suffix fallback (e.g., adds, subs, ands, bics, adcs, sbcs, negs)
        if mn.count > 2, mn.hasSuffix("s") {
            let base = String(mn.dropLast())
            if let baseEntry = aarch64Table[base], aarch64FlagSettingBases.contains(base) {
                let updatedSyntax = replaceLeadingMnemonic(in: baseEntry.syntax, with: mn)
                return InstructionDocumentation(
                    mnemonic: mn.uppercased(),
                    syntax: updatedSyntax,
                    summary: "\(baseEntry.summary) and update NZCV flags",
                    details: "Sets PSTATE N, Z, C, V condition flags based on the result."
                )
            }
        }

        return nil
    }

    // MARK: - x86 / x86-64 Lookup

    private static func lookupX86(
        _ mn: String,
        operands: String,
        syntax: DisassemblySyntax
    ) -> InstructionDocumentation? {
        // Handle prefixes separated by whitespace (e.g. "lock cmpxchg [rdi], rsi" or "rep movsb")
        if let prefixInfo = x86Prefixes[mn] {
            let parts = operands.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            if let nextMn = parts.first.map({ String($0).lowercased() }), !nextMn.isEmpty {
                let rest = parts.count > 1 ? String(parts[1]) : ""
                if let inner = lookupX86(nextMn, operands: rest, syntax: syntax) {
                    return InstructionDocumentation(
                        mnemonic: "\(mn.uppercased()) \(inner.mnemonic)",
                        syntax: "\(mn) \(inner.syntax)",
                        summary: "\(prefixInfo.short) \(lowercaseFirst(inner.summary))",
                        details: [prefixInfo.detail, inner.details].compactMap { $0 }.joined(separator: " ")
                    )
                }
            }
            return InstructionDocumentation(
                mnemonic: mn.uppercased(),
                syntax: "\(mn) <instr>",
                summary: prefixInfo.standalone,
                details: prefixInfo.detail
            )
        }

        if let doc = lookupX86Core(mn, syntax: syntax) {
            return doc
        }

        // AT&T explicit width-conversion forms: movzbl, movzwl, movzbq, movsbl, movslq, etc.
        if mn.hasPrefix("movz"), mn.count == 6 {
            return InstructionDocumentation(
                mnemonic: mn.uppercased(),
                syntax: syntax == .att ? "\(mn) src, dst" : "movzx dst, src",
                summary: "Move with zero-extension to wider register",
                details: "AT&T size-qualified zero-extending move (Intel: movzx)."
            )
        }
        if mn.hasPrefix("movs"), mn.count == 6, mn != "movsb", mn != "movsw", mn != "movsd", mn != "movsq", mn != "movss" {
            return InstructionDocumentation(
                mnemonic: mn.uppercased(),
                syntax: syntax == .att ? "\(mn) src, dst" : "movsx dst, src",
                summary: "Move with sign-extension to wider register",
                details: "AT&T size-qualified sign-extending move (Intel: movsx / movsxd)."
            )
        }

        // AT&T single-letter operand size suffix fallback (b=8, w=16, l=32, q=64)
        if mn.count >= 3, let last = mn.last, "bwlq".contains(last) {
            let base = String(mn.dropLast())
            if let baseDoc = lookupX86Core(base, syntax: syntax) {
                let sizeLabel: String
                switch last {
                case "b": sizeLabel = "8-bit"
                case "w": sizeLabel = "16-bit"
                case "l": sizeLabel = "32-bit"
                default: sizeLabel = "64-bit"
                }
                let updatedSyntax = replaceLeadingMnemonic(in: baseDoc.syntax, with: mn)
                let combinedDetails = [baseDoc.details, "Operand size: \(sizeLabel) (AT&T '\(last)' suffix)."]
                    .compactMap { $0 }
                    .joined(separator: " ")
                return InstructionDocumentation(
                    mnemonic: mn.uppercased(),
                    syntax: updatedSyntax,
                    summary: baseDoc.summary,
                    details: combinedDetails
                )
            }
        }

        return nil
    }

    private static func lookupX86Core(_ mn: String, syntax: DisassemblySyntax) -> InstructionDocumentation? {
        if let entry = x86Table[mn] {
            return InstructionDocumentation(
                mnemonic: mn.uppercased(),
                syntax: syntax == .att ? entry.att : entry.intel,
                summary: entry.summary,
                details: entry.details
            )
        }

        // Conditional jumps: j<cc>
        if mn.hasPrefix("j"), mn.count >= 2 {
            let cond = String(mn.dropFirst())
            if let desc = x86ConditionCodes[cond] {
                return InstructionDocumentation(
                    mnemonic: mn.uppercased(),
                    syntax: "\(mn) <target>",
                    summary: "Jump if \(desc.text)",
                    details: "Condition: \(desc.flags)."
                )
            }
        }

        // Conditional move: cmov<cc>
        if mn.hasPrefix("cmov"), mn.count >= 5 {
            let cond = String(mn.dropFirst(4))
            if let desc = x86ConditionCodes[cond] {
                return InstructionDocumentation(
                    mnemonic: mn.uppercased(),
                    syntax: syntax == .att ? "\(mn) src, dst" : "\(mn) dst, src",
                    summary: "Conditional move if \(desc.text)",
                    details: "Copies source to destination only when \(desc.flags)."
                )
            }
        }

        // Set byte on condition: set<cc>
        if mn.hasPrefix("set"), mn.count >= 4 {
            let cond = String(mn.dropFirst(3))
            if let desc = x86ConditionCodes[cond] {
                return InstructionDocumentation(
                    mnemonic: mn.uppercased(),
                    syntax: "\(mn) dst8",
                    summary: "Set byte to 1 if \(desc.text), else 0",
                    details: "Condition: \(desc.flags)."
                )
            }
        }

        return nil
    }

    // MARK: - RISC-V 64 Lookup

    private static func lookupRISCV64(_ mn: String) -> InstructionDocumentation? {
        if let entry = riscvTable[mn] {
            return InstructionDocumentation(
                mnemonic: mn.uppercased(),
                syntax: entry.syntax,
                summary: entry.summary,
                details: entry.details
            )
        }

        // Compressed RV64C prefix (e.g. c.addi, c.ldsp, c.mv, c.jr)
        if mn.hasPrefix("c.") {
            let base = String(mn.dropFirst(2))
            if let entry = riscvTable[base] {
                let updatedSyntax = replaceLeadingMnemonic(in: entry.syntax, with: mn)
                return InstructionDocumentation(
                    mnemonic: mn.uppercased(),
                    syntax: updatedSyntax,
                    summary: "\(entry.summary) (16-bit compressed)",
                    details: entry.details
                )
            }
        }

        return nil
    }

    // MARK: - ARM32 Lookup

    private static func lookupARM32(_ mn: String) -> InstructionDocumentation? {
        // Strip Thumb-2 width specifiers (.w / .n)
        let baseMn: String
        if mn.hasSuffix(".w") || mn.hasSuffix(".n") {
            baseMn = String(mn.dropLast(2))
        } else {
            baseMn = mn
        }

        if let entry = arm32Table[baseMn] {
            return InstructionDocumentation(
                mnemonic: mn.uppercased(),
                syntax: entry.syntax,
                summary: entry.summary,
                details: entry.details
            )
        }

        // Try stripping 2-letter ARM condition suffix (e.g. addeq, bne, ldrlt, moveq)
        if baseMn.count >= 3 {
            let cond = String(baseMn.suffix(2))
            if let desc = armConditionCodes[cond] {
                let stem = String(baseMn.dropLast(2))
                if let entry = arm32Table[stem] {
                    return InstructionDocumentation(
                        mnemonic: mn.uppercased(),
                        syntax: replaceLeadingMnemonic(in: entry.syntax, with: mn),
                        summary: "\(entry.summary) if \(desc.text)",
                        details: "Condition: \(desc.flags)."
                    )
                }
                if stem.count > 2, stem.hasSuffix("s") {
                    let root = String(stem.dropLast())
                    if let entry = arm32Table[root] {
                        return InstructionDocumentation(
                            mnemonic: mn.uppercased(),
                            syntax: replaceLeadingMnemonic(in: entry.syntax, with: mn),
                            summary: "\(entry.summary) and update flags if \(desc.text)",
                            details: "Condition: \(desc.flags). Updates CPSR NZCV flags."
                        )
                    }
                }
            }
        }

        // Flag-setting 's' suffix (e.g. adds, subs, movs)
        if baseMn.count > 2, baseMn.hasSuffix("s") {
            let root = String(baseMn.dropLast())
            if let entry = arm32Table[root] {
                return InstructionDocumentation(
                    mnemonic: mn.uppercased(),
                    syntax: replaceLeadingMnemonic(in: entry.syntax, with: mn),
                    summary: "\(entry.summary) and update CPSR flags",
                    details: "Sets CPSR N, Z, C, V flags."
                )
            }
        }

        return nil
    }

    // MARK: - Helpers

    private static func replaceLeadingMnemonic(in syntax: String, with mnemonic: String) -> String {
        let parts = syntax.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        if parts.count > 1 {
            return "\(mnemonic) \(parts[1])"
        }
        return mnemonic
    }

    private static func lowercaseFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.lowercased() + text.dropFirst()
    }

    // MARK: - Condition Code Tables

    private struct ConditionDesc: Sendable {
        let text: String
        let flags: String
    }

    private static let armConditionCodes: [String: ConditionDesc] = [
        "eq": ConditionDesc(text: "equal", flags: "Z == 1"),
        "ne": ConditionDesc(text: "not equal", flags: "Z == 0"),
        "cs": ConditionDesc(text: "carry set / unsigned higher or same", flags: "C == 1"),
        "hs": ConditionDesc(text: "unsigned higher or same", flags: "C == 1"),
        "cc": ConditionDesc(text: "carry clear / unsigned lower", flags: "C == 0"),
        "lo": ConditionDesc(text: "unsigned lower", flags: "C == 0"),
        "mi": ConditionDesc(text: "minus / negative", flags: "N == 1"),
        "pl": ConditionDesc(text: "plus / positive or zero", flags: "N == 0"),
        "vs": ConditionDesc(text: "signed overflow", flags: "V == 1"),
        "vc": ConditionDesc(text: "no signed overflow", flags: "V == 0"),
        "hi": ConditionDesc(text: "unsigned higher", flags: "C == 1 && Z == 0"),
        "ls": ConditionDesc(text: "unsigned lower or same", flags: "C == 0 || Z == 1"),
        "ge": ConditionDesc(text: "signed greater or equal", flags: "N == V"),
        "lt": ConditionDesc(text: "signed less than", flags: "N != V"),
        "gt": ConditionDesc(text: "signed greater than", flags: "Z == 0 && N == V"),
        "le": ConditionDesc(text: "signed less or equal", flags: "Z == 1 || N != V"),
        "al": ConditionDesc(text: "always (unconditional)", flags: "Any"),
        "nv": ConditionDesc(text: "always (reserved NV)", flags: "Any")
    ]

    private static let x86ConditionCodes: [String: ConditionDesc] = [
        "e": ConditionDesc(text: "equal", flags: "ZF == 1"),
        "z": ConditionDesc(text: "zero / equal", flags: "ZF == 1"),
        "ne": ConditionDesc(text: "not equal", flags: "ZF == 0"),
        "nz": ConditionDesc(text: "not zero / not equal", flags: "ZF == 0"),
        "a": ConditionDesc(text: "unsigned above", flags: "CF == 0 && ZF == 0"),
        "nbe": ConditionDesc(text: "unsigned not below or equal", flags: "CF == 0 && ZF == 0"),
        "ae": ConditionDesc(text: "unsigned above or equal", flags: "CF == 0"),
        "nb": ConditionDesc(text: "unsigned not below", flags: "CF == 0"),
        "nc": ConditionDesc(text: "not carry", flags: "CF == 0"),
        "b": ConditionDesc(text: "unsigned below", flags: "CF == 1"),
        "nae": ConditionDesc(text: "unsigned not above or equal", flags: "CF == 1"),
        "c": ConditionDesc(text: "carry set", flags: "CF == 1"),
        "be": ConditionDesc(text: "unsigned below or equal", flags: "CF == 1 || ZF == 1"),
        "na": ConditionDesc(text: "unsigned not above", flags: "CF == 1 || ZF == 1"),
        "g": ConditionDesc(text: "signed greater", flags: "ZF == 0 && SF == OF"),
        "nle": ConditionDesc(text: "signed not less or equal", flags: "ZF == 0 && SF == OF"),
        "ge": ConditionDesc(text: "signed greater or equal", flags: "SF == OF"),
        "nl": ConditionDesc(text: "signed not less", flags: "SF == OF"),
        "l": ConditionDesc(text: "signed less", flags: "SF != OF"),
        "nge": ConditionDesc(text: "signed not greater or equal", flags: "SF != OF"),
        "le": ConditionDesc(text: "signed less or equal", flags: "ZF == 1 || SF != OF"),
        "ng": ConditionDesc(text: "signed not greater", flags: "ZF == 1 || SF != OF"),
        "o": ConditionDesc(text: "overflow", flags: "OF == 1"),
        "no": ConditionDesc(text: "no overflow", flags: "OF == 0"),
        "s": ConditionDesc(text: "sign / negative", flags: "SF == 1"),
        "ns": ConditionDesc(text: "not sign / non-negative", flags: "SF == 0"),
        "p": ConditionDesc(text: "parity even", flags: "PF == 1"),
        "pe": ConditionDesc(text: "parity even", flags: "PF == 1"),
        "np": ConditionDesc(text: "parity odd", flags: "PF == 0"),
        "po": ConditionDesc(text: "parity odd", flags: "PF == 0")
    ]

    private struct PrefixInfo: Sendable {
        let short: String
        let standalone: String
        let detail: String
    }

    private static let x86Prefixes: [String: PrefixInfo] = [
        "lock": PrefixInfo(short: "Atomically", standalone: "Assert bus LOCK# for atomic memory operation", detail: "Guarantees exclusive read-modify-write access across CPUs."),
        "rep": PrefixInfo(short: "Repeat while RCX != 0:", standalone: "Repeat string instruction RCX times", detail: "Decrements RCX/ECX on each iteration until zero."),
        "repe": PrefixInfo(short: "Repeat while equal (RCX != 0 && ZF == 1):", standalone: "Repeat string instruction while equal", detail: "Terminates when RCX == 0 or ZF == 0."),
        "repz": PrefixInfo(short: "Repeat while zero (RCX != 0 && ZF == 1):", standalone: "Repeat string instruction while zero", detail: "Terminates when RCX == 0 or ZF == 0."),
        "repne": PrefixInfo(short: "Repeat while not equal (RCX != 0 && ZF == 0):", standalone: "Repeat string instruction while not equal", detail: "Terminates when RCX == 0 or ZF == 1."),
        "repnz": PrefixInfo(short: "Repeat while not zero (RCX != 0 && ZF == 0):", standalone: "Repeat string instruction while not zero", detail: "Terminates when RCX == 0 or ZF == 1."),
        "bnd": PrefixInfo(short: "MPX bounds-checked:", standalone: "Intel MPX bounds prefix", detail: "Legacy MPX prefix (treated as NOP on modern CPUs)."),
        "notrack": PrefixInfo(short: "No CET indirect branch tracking:", standalone: "Disable CET IBT tracking for next indirect branch", detail: "Allows indirect jump/call without requiring ENDBR at target.")
    ]

    // MARK: - AArch64 Instruction Table

    private static let aarch64FlagSettingBases: Set<String> = [
        "add", "sub", "adc", "sbc", "and", "bic", "neg", "ngc"
    ]

    private static let aarch64Table: [String: DocEntry] = [
        // Data movement & address generation
        "mov": DocEntry("mov Xd, Xm|#imm", "Copy register or immediate value into destination register"),
        "movz": DocEntry("movz Xd, #imm{, lsl #s}", "Move 16-bit immediate shifted left, zeroing all other bits"),
        "movn": DocEntry("movn Xd, #imm{, lsl #s}", "Move bitwise-inverted 16-bit shifted immediate into register"),
        "movk": DocEntry("movk Xd, #imm{, lsl #s}", "Insert 16-bit immediate into register, preserving other bits"),
        "mvn": DocEntry("mvn Xd, Xm", "Bitwise NOT of source register into destination"),
        "adr": DocEntry("adr Xd, <label>", "Compute PC-relative address (±1 MB range)"),
        "adrp": DocEntry("adrp Xd, <page>", "Compute 4 KB page-aligned PC-relative address (±4 GB range)"),

        // Load & Store (single, pair, unscaled, atomic/ordered)
        "ldr": DocEntry("ldr Xt, [Xn{, #off}]", "Load 32-bit or 64-bit register from memory"),
        "ldrb": DocEntry("ldrb Wt, [Xn{, #off}]", "Load unsigned byte from memory and zero-extend"),
        "ldrh": DocEntry("ldrh Wt, [Xn{, #off}]", "Load unsigned 16-bit halfword from memory and zero-extend"),
        "ldrsb": DocEntry("ldrsb Xt, [Xn{, #off}]", "Load signed byte from memory and sign-extend"),
        "ldrsh": DocEntry("ldrsh Xt, [Xn{, #off}]", "Load signed 16-bit halfword from memory and sign-extend"),
        "ldrsw": DocEntry("ldrsw Xt, [Xn{, #off}]", "Load signed 32-bit word from memory and sign-extend to 64-bit"),
        "ldur": DocEntry("ldur Xt, [Xn, #simm9]", "Load register from memory using unscaled 9-bit signed offset"),
        "ldurb": DocEntry("ldurb Wt, [Xn, #simm9]", "Load unsigned byte using unscaled signed offset"),
        "ldurh": DocEntry("ldurh Wt, [Xn, #simm9]", "Load unsigned halfword using unscaled signed offset"),
        "ldursw": DocEntry("ldursw Xt, [Xn, #simm9]", "Load signed 32-bit word using unscaled signed offset"),
        "ldp": DocEntry("ldp Xt1, Xt2, [Xn{, #off}]", "Load pair of registers from consecutive memory addresses"),
        "ldnp": DocEntry("ldnp Xt1, Xt2, [Xn{, #off}]", "Load pair of registers with non-temporal cache hint"),
        "str": DocEntry("str Xt, [Xn{, #off}]", "Store 32-bit or 64-bit register to memory"),
        "strb": DocEntry("strb Wt, [Xn{, #off}]", "Store low byte of register to memory"),
        "strh": DocEntry("strh Wt, [Xn{, #off}]", "Store low 16-bit halfword of register to memory"),
        "stur": DocEntry("stur Xt, [Xn, #simm9]", "Store register to memory using unscaled 9-bit signed offset"),
        "sturb": DocEntry("sturb Wt, [Xn, #simm9]", "Store low byte using unscaled signed offset"),
        "sturh": DocEntry("sturh Wt, [Xn, #simm9]", "Store low halfword using unscaled signed offset"),
        "stp": DocEntry("stp Xt1, Xt2, [Xn{, #off}]", "Store pair of registers to consecutive memory addresses"),
        "stnp": DocEntry("stnp Xt1, Xt2, [Xn{, #off}]", "Store pair of registers with non-temporal cache hint"),
        "ldar": DocEntry("ldar Xt, [Xn]", "Load-acquire register (enforces memory acquire ordering)"),
        "ldarb": DocEntry("ldarb Wt, [Xn]", "Load-acquire unsigned byte"),
        "ldarh": DocEntry("ldarh Wt, [Xn]", "Load-acquire unsigned halfword"),
        "stlr": DocEntry("stlr Xt, [Xn]", "Store-release register (enforces memory release ordering)"),
        "stlrb": DocEntry("stlrb Wt, [Xn]", "Store-release byte"),
        "stlrh": DocEntry("stlrh Wt, [Xn]", "Store-release halfword"),
        "ldxr": DocEntry("ldxr Xt, [Xn]", "Load-exclusive register (starts LL/SC atomic sequence)"),
        "stxr": DocEntry("stxr Ws, Xt, [Xn]", "Store-exclusive register; Ws = 0 if succeeded, 1 if failed"),
        "ldaxr": DocEntry("ldaxr Xt, [Xn]", "Load-acquire exclusive register"),
        "stlxr": DocEntry("stlxr Ws, Xt, [Xn]", "Store-release exclusive register"),
        "clrex": DocEntry("clrex", "Clear local exclusive monitor state"),
        "cas": DocEntry("cas Xs, Xt, [Xn]", "Atomic compare-and-swap memory with Xs -> Xt"),
        "casa": DocEntry("casa Xs, Xt, [Xn]", "Atomic compare-and-swap with acquire semantics"),
        "casl": DocEntry("casl Xs, Xt, [Xn]", "Atomic compare-and-swap with release semantics"),
        "casal": DocEntry("casal Xs, Xt, [Xn]", "Atomic compare-and-swap with acquire-release semantics"),
        "swp": DocEntry("swp Xs, Xt, [Xn]", "Atomic swap register with memory"),
        "ldadd": DocEntry("ldadd Xs, Xt, [Xn]", "Atomic add to memory, returning original value in Xt"),
        "prfm": DocEntry("prfm <prfop>, [Xn{, #off}]", "Prefetch memory line into cache"),

        // Arithmetic & Comparison
        "add": DocEntry("add Xd, Xn, Xm|#imm", "Add operands and store result in Xd"),
        "adds": DocEntry("adds Xd, Xn, Xm|#imm", "Add operands and update NZCV condition flags", details: "Sets N, Z, C, V flags."),
        "sub": DocEntry("sub Xd, Xn, Xm|#imm", "Subtract second operand from Xn and store in Xd"),
        "subs": DocEntry("subs Xd, Xn, Xm|#imm", "Subtract operands and update NZCV condition flags", details: "Sets N, Z, C, V flags."),
        "adc": DocEntry("adc Xd, Xn, Xm", "Add with carry flag: Xd = Xn + Xm + C"),
        "sbc": DocEntry("sbc Xd, Xn, Xm", "Subtract with borrow: Xd = Xn - Xm - !C"),
        "neg": DocEntry("neg Xd, Xm", "Two's-complement negate: Xd = -Xm"),
        "ngc": DocEntry("ngc Xd, Xm", "Negate with borrow: Xd = -Xm - !C"),
        "cmp": DocEntry("cmp Xn, Xm|#imm", "Compare operands (computes Xn - op, sets NZCV flags)", details: "Alias for SUBS XZR, Xn, op. Discards result and updates N, Z, C, V."),
        "cmn": DocEntry("cmn Xn, Xm|#imm", "Compare negative (computes Xn + op, sets NZCV flags)", details: "Alias for ADDS XZR, Xn, op."),
        "mul": DocEntry("mul Xd, Xn, Xm", "Multiply two registers: Xd = Xn * Xm"),
        "mneg": DocEntry("mneg Xd, Xn, Xm", "Multiply-negate: Xd = -(Xn * Xm)"),
        "madd": DocEntry("madd Xd, Xn, Xm, Xa", "Multiply-add: Xd = Xa + (Xn * Xm)"),
        "msub": DocEntry("msub Xd, Xn, Xm, Xa", "Multiply-subtract: Xd = Xa - (Xn * Xm)"),
        "smull": DocEntry("smull Xd, Wn, Wm", "Signed 32×32 -> 64-bit multiply"),
        "umull": DocEntry("umull Xd, Wn, Wm", "Unsigned 32×32 -> 64-bit multiply"),
        "smulh": DocEntry("smulh Xd, Xn, Xm", "High 64 bits of signed 64×64 multiply"),
        "umulh": DocEntry("umulh Xd, Xn, Xm", "High 64 bits of unsigned 64×64 multiply"),
        "sdiv": DocEntry("sdiv Xd, Xn, Xm", "Signed integer division: Xd = Xn / Xm (0 if Xm == 0)"),
        "udiv": DocEntry("udiv Xd, Xn, Xm", "Unsigned integer division: Xd = Xn / Xm (0 if Xm == 0)"),

        // Bitwise, Shifts, Extensions & Bitfields
        "and": DocEntry("and Xd, Xn, Xm|#imm", "Bitwise AND: Xd = Xn & op"),
        "ands": DocEntry("ands Xd, Xn, Xm|#imm", "Bitwise AND and update NZCV flags", details: "Sets N, Z flags; clears C, V."),
        "tst": DocEntry("tst Xn, Xm|#imm", "Bitwise test (computes Xn & op, updates NZ flags)", details: "Alias for ANDS XZR, Xn, op."),
        "orr": DocEntry("orr Xd, Xn, Xm|#imm", "Bitwise OR: Xd = Xn | op"),
        "orn": DocEntry("orn Xd, Xn, Xm", "Bitwise OR NOT: Xd = Xn | ~Xm"),
        "eor": DocEntry("eor Xd, Xn, Xm|#imm", "Bitwise XOR: Xd = Xn ^ op"),
        "eon": DocEntry("eon Xd, Xn, Xm", "Bitwise XOR NOT: Xd = Xn ^ ~Xm"),
        "bic": DocEntry("bic Xd, Xn, Xm", "Bitwise bit clear: Xd = Xn & ~Xm"),
        "lsl": DocEntry("lsl Xd, Xn, Xm|#imm", "Logical shift left"),
        "lsr": DocEntry("lsr Xd, Xn, Xm|#imm", "Logical shift right (zero-fill)"),
        "asr": DocEntry("asr Xd, Xn, Xm|#imm", "Arithmetic shift right (sign-extending)"),
        "ror": DocEntry("ror Xd, Xn, Xm|#imm", "Rotate right"),
        "ubfm": DocEntry("ubfm Xd, Xn, #immr, #imms", "Unsigned bitfield move"),
        "sbfm": DocEntry("sbfm Xd, Xn, #immr, #imms", "Signed bitfield move"),
        "bfm": DocEntry("bfm Xd, Xn, #immr, #imms", "Bitfield move (preserving other bits of Xd)"),
        "ubfx": DocEntry("ubfx Xd, Xn, #lsb, #width", "Extract unsigned bitfield and zero-extend"),
        "sbfx": DocEntry("sbfx Xd, Xn, #lsb, #width", "Extract signed bitfield and sign-extend"),
        "bfi": DocEntry("bfi Xd, Xn, #lsb, #width", "Insert low bits of Xn into Xd at bit position lsb"),
        "bfxil": DocEntry("bfxil Xd, Xn, #lsb, #width", "Extract bitfield from Xn and insert into low bits of Xd"),
        "extr": DocEntry("extr Xd, Xn, Xm, #lsb", "Extract register from concatenated pair (Xn:Xm) >> lsb"),
        "uxtb": DocEntry("uxtb Wd, Wn", "Unsigned extend byte (8-bit -> 32-bit)"),
        "uxth": DocEntry("uxth Wd, Wn", "Unsigned extend halfword (16-bit -> 32-bit)"),
        "uxtw": DocEntry("uxtw Xd, Wn", "Unsigned extend word (32-bit -> 64-bit)"),
        "sxtb": DocEntry("sxtb Xd, Wn", "Sign-extend byte to register width"),
        "sxth": DocEntry("sxth Xd, Wn", "Sign-extend halfword to register width"),
        "sxtw": DocEntry("sxtw Xd, Wn", "Sign-extend 32-bit word to 64-bit"),
        "clz": DocEntry("clz Xd, Xn", "Count leading zero bits"),
        "cls": DocEntry("cls Xd, Xn", "Count leading sign bits"),
        "rbit": DocEntry("rbit Xd, Xn", "Reverse bit order"),
        "rev": DocEntry("rev Xd, Xn", "Reverse byte order (endian swap)"),
        "rev16": DocEntry("rev16 Xd, Xn", "Reverse bytes within each 16-bit halfword"),
        "rev32": DocEntry("rev32 Xd, Xn", "Reverse bytes within each 32-bit word"),

        // Conditional Select & Compare
        "csel": DocEntry("csel Xd, Xn, Xm, <cond>", "Select Xn if cond is true, else Xm"),
        "csinc": DocEntry("csinc Xd, Xn, Xm, <cond>", "Select Xn if cond is true, else Xm + 1"),
        "csinv": DocEntry("csinv Xd, Xn, Xm, <cond>", "Select Xn if cond is true, else ~Xm"),
        "csneg": DocEntry("csneg Xd, Xn, Xm, <cond>", "Select Xn if cond is true, else -Xm"),
        "cset": DocEntry("cset Xd, <cond>", "Set Xd to 1 if cond is true, else 0"),
        "csetm": DocEntry("csetm Xd, <cond>", "Set Xd to -1 (all 1s) if cond is true, else 0"),
        "cinc": DocEntry("cinc Xd, Xn, <cond>", "Increment Xn if cond is true, else copy Xn"),
        "cinv": DocEntry("cinv Xd, Xn, <cond>", "Bitwise invert Xn if cond is true, else copy Xn"),
        "cneg": DocEntry("cneg Xd, Xn, <cond>", "Negate Xn if cond is true, else copy Xn"),
        "ccmp": DocEntry("ccmp Xn, Xm|#imm, #nzcv, <cond>", "Conditional compare: compare if cond true, else load #nzcv into flags"),
        "ccmn": DocEntry("ccmn Xn, Xm|#imm, #nzcv, <cond>", "Conditional compare negative"),

        // Branches & Calls
        "b": DocEntry("b <label>", "Unconditional PC-relative branch"),
        "bl": DocEntry("bl <label>", "Branch with link (call subroutine; saves return address in x30/LR)"),
        "br": DocEntry("br Xn", "Indirect unconditional branch to address in register Xn"),
        "blr": DocEntry("blr Xn", "Indirect call to address in Xn (saves return address in x30/LR)"),
        "ret": DocEntry("ret {Xn}", "Return from subroutine (branches to x30/LR by default)"),
        "retab": DocEntry("retab", "Authenticate LR with Key B and return from subroutine (PAC)"),
        "retaa": DocEntry("retaa", "Authenticate LR with Key A and return from subroutine (PAC)"),
        "cbz": DocEntry("cbz Xt, <label>", "Compare and branch if register is zero (Xt == 0)"),
        "cbnz": DocEntry("cbnz Xt, <label>", "Compare and branch if register is non-zero (Xt != 0)"),
        "tbz": DocEntry("tbz Xt, #bit, <label>", "Test single bit and branch if bit is zero"),
        "tbnz": DocEntry("tbnz Xt, #bit, <label>", "Test single bit and branch if bit is non-zero"),

        // System, Kernel, Barriers, Exceptions & PAC
        "mrs": DocEntry("mrs Xt, <sysreg>", "Read system register into general-purpose register"),
        "msr": DocEntry("msr <sysreg>, Xt|#imm", "Write general-purpose register or immediate into system register"),
        "dsb": DocEntry("dsb <option>", "Data Synchronization Barrier (waits for memory accesses to complete)"),
        "dmb": DocEntry("dmb <option>", "Data Memory Barrier (orders memory accesses across barrier)"),
        "isb": DocEntry("isb {<option>}", "Instruction Synchronization Barrier (flushes pipeline & refetches instructions)"),
        "tlbi": DocEntry("tlbi <op>{, Xt}", "TLB Invalidate operation (flushes virtual-to-physical translations)"),
        "dc": DocEntry("dc <op>, Xt", "Data Cache maintenance operation (clean/invalidate/zero)"),
        "ic": DocEntry("ic <op>{, Xt}", "Instruction Cache invalidation operation"),
        "at": DocEntry("at <op>, Xt", "Address Translate (writes physical translation to PAR_EL1)"),
        "svc": DocEntry("svc #imm16", "Supervisor Call (traps to EL1 syscall/exception handler)"),
        "hvc": DocEntry("hvc #imm16", "Hypervisor Call (traps to EL2 hypervisor)"),
        "smc": DocEntry("smc #imm16", "Secure Monitor Call (traps to EL3 firmware)"),
        "eret": DocEntry("eret", "Exception Return (restores PC from ELR_ELx and PSTATE from SPSR_ELx)"),
        "wfi": DocEntry("wfi", "Wait For Interrupt (enters low-power idle until IRQ/FIQ/SError)"),
        "wfe": DocEntry("wfe", "Wait For Event (low-power wait until SEV or exception)"),
        "sev": DocEntry("sev", "Send Event (wakes all cores waiting in WFE)"),
        "sevl": DocEntry("sevl", "Send Event Local (sets local core event register)"),
        "nop": DocEntry("nop", "No operation"),
        "yield": DocEntry("yield", "Hint that current thread can yield execution (spinlock hint)"),
        "brk": DocEntry("brk #imm16", "Software breakpoint trap (generates debug exception)"),
        "hlt": DocEntry("hlt #imm16", "Halting debug instruction (halts core for external debugger)"),
        "bti": DocEntry("bti {<targets>}", "Branch Target Identification landing pad"),
        "pacibsp": DocEntry("pacibsp", "Sign LR (x30) with Pointer Authentication Key B using SP"),
        "autibsp": DocEntry("autibsp", "Authenticate LR (x30) with Pointer Authentication Key B using SP"),
        "paciasp": DocEntry("paciasp", "Sign LR (x30) with Pointer Authentication Key A using SP"),
        "autiasp": DocEntry("autiasp", "Authenticate LR (x30) with Pointer Authentication Key A using SP"),
        "udf": DocEntry("udf #imm16", "Permanently undefined instruction (traps as illegal instruction)"),

        // Common Floating-Point & SIMD
        "fmov": DocEntry("fmov Fd, Fn|Xn|#imm", "Move floating-point register, GPR bit-pattern, or FP constant"),
        "fadd": DocEntry("fadd Fd, Fn, Fm", "Floating-point addition"),
        "fsub": DocEntry("fsub Fd, Fn, Fm", "Floating-point subtraction"),
        "fmul": DocEntry("fmul Fd, Fn, Fm", "Floating-point multiplication"),
        "fdiv": DocEntry("fdiv Fd, Fn, Fm", "Floating-point division"),
        "fmadd": DocEntry("fmadd Fd, Fn, Fm, Fa", "Fused floating-point multiply-add: Fa + (Fn * Fm)"),
        "fmsub": DocEntry("fmsub Fd, Fn, Fm, Fa", "Fused floating-point multiply-subtract: Fa - (Fn * Fm)"),
        "fneg": DocEntry("fneg Fd, Fn", "Floating-point negate"),
        "fabs": DocEntry("fabs Fd, Fn", "Floating-point absolute value"),
        "fsqrt": DocEntry("fsqrt Fd, Fn", "Floating-point square root"),
        "fcmp": DocEntry("fcmp Fn, Fm|#0.0", "Floating-point compare (updates NZCV flags)"),
        "fcvt": DocEntry("fcvt Fd, Fn", "Convert floating-point precision (e.g., single <-> double)"),
        "scvtf": DocEntry("scvtf Fd, Xn", "Convert signed integer to floating-point"),
        "ucvtf": DocEntry("ucvtf Fd, Xn", "Convert unsigned integer to floating-point"),
        "fcvtzs": DocEntry("fcvtzs Xd, Fn", "Convert floating-point to signed integer (round toward zero)"),
        "fcvtzu": DocEntry("fcvtzu Xd, Fn", "Convert floating-point to unsigned integer (round toward zero)"),
        "dup": DocEntry("dup Vd.T, Xn|Vn.Ts[idx]", "Duplicate scalar element across all SIMD vector lanes"),
        "ld1": DocEntry("ld1 {Vt.T}, [Xn]", "Load single-element SIMD vector structure from memory"),
        "st1": DocEntry("st1 {Vt.T}, [Xn]", "Store single-element SIMD vector structure to memory")
    ]

    // MARK: - x86 / x86-64 Instruction Table

    private static let x86Table: [String: X86DocEntry] = [
        // Data movement & stack
        "mov": X86DocEntry("mov dst, src", att: "mov src, dst", "Copy data from source to destination"),
        "movabs": X86DocEntry("movabs dst, imm64", att: "movabs $imm64, dst", "Move 64-bit immediate or absolute address into register"),
        "movzx": X86DocEntry("movzx dst, src", att: "movzx src, dst", "Move with zero-extension to wider register"),
        "movsx": X86DocEntry("movsx dst, src", att: "movsx src, dst", "Move with sign-extension to wider register"),
        "movsxd": X86DocEntry("movsxd r64, r/m32", att: "movslq r/m32, r64", "Sign-extend 32-bit value into 64-bit register"),
        "lea": X86DocEntry("lea dst, [expr]", att: "lea expr, dst", "Load Effective Address (computes address without reading memory)"),
        "xchg": X86DocEntry("xchg op1, op2", att: "xchg op1, op2", "Exchange contents of two operands (implicit LOCK if memory)"),
        "cmpxchg": X86DocEntry("cmpxchg dst, src", att: "cmpxchg src, dst", "Compare RAX/EAX with dst; if equal, store src into dst, else load dst into RAX", details: "Updates ZF (1 if exchanged) and arithmetic flags."),
        "xadd": X86DocEntry("xadd dst, src", att: "xadd src, dst", "Exchange operands and store sum in destination"),
        "push": X86DocEntry("push src", "Decrement stack pointer (RSP) and write operand onto stack"),
        "pop": X86DocEntry("pop dst", "Read top of stack into operand and increment stack pointer (RSP)"),
        "pushf": X86DocEntry("pushf / pushfq", "Push RFLAGS/EFLAGS register onto stack"),
        "pushfq": X86DocEntry("pushfq", "Push 64-bit RFLAGS register onto stack"),
        "popf": X86DocEntry("popf / popfq", "Pop top of stack into RFLAGS/EFLAGS register"),
        "popfq": X86DocEntry("popfq", "Pop 64-bit value from stack into RFLAGS"),
        "pusha": X86DocEntry("pusha / pushad", "Push all general-purpose registers onto stack (32/16-bit)"),
        "popa": X86DocEntry("popa / popad", "Pop all general-purpose registers from stack (32/16-bit)"),
        "cbw": X86DocEntry("cbw", "Sign-extend AL into AX"),
        "cwde": X86DocEntry("cwde", "Sign-extend AX into EAX"),
        "cdqe": X86DocEntry("cdqe", "Sign-extend EAX into RAX"),
        "cltq": X86DocEntry("cltq", "Sign-extend EAX into RAX (AT&T alias for CDQE)"),
        "cwd": X86DocEntry("cwd", "Sign-extend AX into DX:AX"),
        "cdq": X86DocEntry("cdq", "Sign-extend EAX into EDX:EAX (prepares for IDIV)"),
        "cqo": X86DocEntry("cqo", "Sign-extend RAX into RDX:RAX (prepares for 64-bit IDIV)"),
        "cqto": X86DocEntry("cqto", "Sign-extend RAX into RDX:RAX (AT&T alias for CQO)"),

        // Arithmetic & Comparison
        "add": X86DocEntry("add dst, src", att: "add src, dst", "Add source to destination: dst = dst + src", details: "Updates OF, SF, ZF, AF, CF, PF."),
        "adc": X86DocEntry("adc dst, src", att: "adc src, dst", "Add with carry flag: dst = dst + src + CF", details: "Updates OF, SF, ZF, AF, CF, PF."),
        "sub": X86DocEntry("sub dst, src", att: "sub src, dst", "Subtract source from destination: dst = dst - src", details: "Updates OF, SF, ZF, AF, CF, PF."),
        "sbb": X86DocEntry("sbb dst, src", att: "sbb src, dst", "Subtract with borrow: dst = dst - (src + CF)", details: "Updates OF, SF, ZF, AF, CF, PF."),
        "inc": X86DocEntry("inc dst", "Increment operand by 1 (preserves CF)", details: "Updates OF, SF, ZF, AF, PF; CF is unchanged."),
        "dec": X86DocEntry("dec dst", "Decrement operand by 1 (preserves CF)", details: "Updates OF, SF, ZF, AF, PF; CF is unchanged."),
        "neg": X86DocEntry("neg dst", "Two's-complement negate: dst = -dst", details: "CF = 0 if operand was 0, else 1."),
        "mul": X86DocEntry("mul src", "Unsigned multiply RAX/EAX by src; result in RDX:RAX"),
        "imul": X86DocEntry("imul dst, src{, imm}", att: "imul src, dst", "Signed integer multiplication"),
        "div": X86DocEntry("div src", "Unsigned divide RDX:RAX by src; quotient in RAX, remainder in RDX"),
        "idiv": X86DocEntry("idiv src", "Signed divide RDX:RAX by src; quotient in RAX, remainder in RDX"),
        "cmp": X86DocEntry("cmp op1, op2", att: "cmp op2, op1", "Compare operands by computing op1 - op2 and updating flags", details: "Discards result; sets OF, SF, ZF, AF, CF, PF."),
        "test": X86DocEntry("test op1, op2", att: "test op2, op1", "Bitwise AND operands to set flags without modifying them", details: "Sets SF, ZF, PF; clears CF and OF."),

        // Bitwise, Shifts & Bit Manipulation
        "and": X86DocEntry("and dst, src", att: "and src, dst", "Bitwise AND: dst = dst & src", details: "Sets SF, ZF, PF; clears OF, CF."),
        "or": X86DocEntry("or dst, src", att: "or src, dst", "Bitwise OR: dst = dst | src", details: "Sets SF, ZF, PF; clears OF, CF."),
        "xor": X86DocEntry("xor dst, src", att: "xor src, dst", "Bitwise XOR: dst = dst ^ src (xor r, r zeroes register)", details: "Sets SF, ZF, PF; clears OF, CF."),
        "not": X86DocEntry("not dst", "Bitwise one's-complement NOT: dst = ~dst (flags unchanged)"),
        "shl": X86DocEntry("shl dst, count", att: "shl count, dst", "Logical shift left (zero-fill LSBs)"),
        "sal": X86DocEntry("sal dst, count", att: "sal count, dst", "Arithmetic shift left (identical to SHL)"),
        "shr": X86DocEntry("shr dst, count", att: "shr count, dst", "Logical shift right (zero-fill MSBs)"),
        "sar": X86DocEntry("sar dst, count", att: "sar count, dst", "Arithmetic shift right (sign-extending MSBs)"),
        "rol": X86DocEntry("rol dst, count", att: "rol count, dst", "Rotate bits left"),
        "ror": X86DocEntry("ror dst, count", att: "ror count, dst", "Rotate bits right"),
        "rcl": X86DocEntry("rcl dst, count", att: "rcl count, dst", "Rotate left through Carry Flag (CF)"),
        "rcr": X86DocEntry("rcr dst, count", att: "rcr count, dst", "Rotate right through Carry Flag (CF)"),
        "shld": X86DocEntry("shld dst, src, count", att: "shld count, src, dst", "Double-precision shift left"),
        "shrd": X86DocEntry("shrd dst, src, count", att: "shrd count, src, dst", "Double-precision shift right"),
        "bt": X86DocEntry("bt base, bit", att: "bt bit, base", "Bit test: copy selected bit into CF"),
        "bts": X86DocEntry("bts base, bit", att: "bts bit, base", "Bit test and set: copy bit into CF, then set bit to 1"),
        "btr": X86DocEntry("btr base, bit", att: "btr bit, base", "Bit test and reset: copy bit into CF, then clear bit to 0"),
        "btc": X86DocEntry("btc base, bit", att: "btc bit, base", "Bit test and complement: copy bit into CF, then toggle bit"),
        "bsf": X86DocEntry("bsf dst, src", att: "bsf src, dst", "Bit scan forward: index of least significant set bit"),
        "bsr": X86DocEntry("bsr dst, src", att: "bsr src, dst", "Bit scan reverse: index of most significant set bit"),
        "lzcnt": X86DocEntry("lzcnt dst, src", att: "lzcnt src, dst", "Count leading zero bits"),
        "tzcnt": X86DocEntry("tzcnt dst, src", att: "tzcnt src, dst", "Count trailing zero bits"),
        "popcnt": X86DocEntry("popcnt dst, src", att: "popcnt src, dst", "Count number of set (1) bits"),
        "bswap": X86DocEntry("bswap reg", "Reverse byte order (endian swap)"),

        // Control Flow
        "jmp": X86DocEntry("jmp <target>", "Unconditional jump to target address"),
        "call": X86DocEntry("call <target>", "Push return address onto stack and jump to subroutine"),
        "ret": X86DocEntry("ret {imm16}", "Pop return address from stack into RIP/EIP and resume caller"),
        "retn": X86DocEntry("retn {imm16}", "Near return from subroutine"),
        "retf": X86DocEntry("retf {imm16}", "Far return (pops IP and CS from stack)"),
        "leave": X86DocEntry("leave", "Tear down stack frame (mov rsp, rbp; pop rbp)"),
        "enter": X86DocEntry("enter size, nesting", "Create stack frame for procedure"),
        "jcxz": X86DocEntry("jcxz <target>", "Jump if CX == 0"),
        "jecxz": X86DocEntry("jecxz <target>", "Jump if ECX == 0"),
        "jrcxz": X86DocEntry("jrcxz <target>", "Jump if RCX == 0"),
        "loop": X86DocEntry("loop <target>", "Decrement RCX/ECX and jump if non-zero"),
        "loope": X86DocEntry("loope <target>", "Decrement RCX and jump if RCX != 0 and ZF == 1"),
        "loopne": X86DocEntry("loopne <target>", "Decrement RCX and jump if RCX != 0 and ZF == 0"),

        // String Operations
        "movsb": X86DocEntry("movsb", "Copy byte from [RSI] to [RDI] and advance pointers"),
        "movsw": X86DocEntry("movsw", "Copy 16-bit word from [RSI] to [RDI] and advance pointers"),
        "movsd": X86DocEntry("movsd / movsd xmm, m64", "Move scalar double-precision float or copy 32-bit string dword"),
        "movsq": X86DocEntry("movsq", "Copy 64-bit qword from [RSI] to [RDI] and advance pointers"),
        "stosb": X86DocEntry("stosb", "Store AL at [RDI] and advance RDI"),
        "stosw": X86DocEntry("stosw", "Store AX at [RDI] and advance RDI"),
        "stosd": X86DocEntry("stosd", "Store EAX at [RDI] and advance RDI"),
        "stosq": X86DocEntry("stosq", "Store RAX at [RDI] and advance RDI"),
        "lodsb": X86DocEntry("lodsb", "Load byte from [RSI] into AL and advance RSI"),
        "lodsq": X86DocEntry("lodsq", "Load qword from [RSI] into RAX and advance RSI"),
        "cmpsb": X86DocEntry("cmpsb", "Compare bytes at [RSI] and [RDI] and advance pointers"),
        "scasb": X86DocEntry("scasb", "Compare AL with byte at [RDI] and advance RDI"),

        // System, Kernel, Flags, Barriers & CET
        "nop": X86DocEntry("nop", "No operation"),
        "endbr64": X86DocEntry("endbr64", "Intel CET indirect branch landing pad (64-bit; NOP if CET off)"),
        "endbr32": X86DocEntry("endbr32", "Intel CET indirect branch landing pad (32-bit; NOP if CET off)"),
        "syscall": X86DocEntry("syscall", "Fast system call into OS kernel (loads RIP from IA32_LSTAR)"),
        "sysret": X86DocEntry("sysret / sysretq", "Fast return from OS kernel syscall to user mode"),
        "sysretq": X86DocEntry("sysretq", "Fast return from 64-bit kernel syscall to Ring 3"),
        "int": X86DocEntry("int imm8", "Trigger software interrupt vector imm8"),
        "int3": X86DocEntry("int3", "Software breakpoint trap (interrupt vector 3, opcode 0xCC)"),
        "iret": X86DocEntry("iret", "Return from interrupt handler (restores IP, CS, FLAGS)"),
        "iretq": X86DocEntry("iretq", "64-bit return from interrupt (restores RIP, CS, RFLAGS, RSP, SS)"),
        "hlt": X86DocEntry("hlt", "Halt CPU until next external interrupt or reset"),
        "cli": X86DocEntry("cli", "Clear Interrupt Flag (disables maskable hardware interrupts)"),
        "sti": X86DocEntry("sti", "Set Interrupt Flag (enables maskable hardware interrupts)"),
        "cld": X86DocEntry("cld", "Clear Direction Flag (string ops increment addresses)"),
        "std": X86DocEntry("std", "Set Direction Flag (string ops decrement addresses)"),
        "clc": X86DocEntry("clc", "Clear Carry Flag (CF = 0)"),
        "stc": X86DocEntry("stc", "Set Carry Flag (CF = 1)"),
        "cmc": X86DocEntry("cmc", "Complement (invert) Carry Flag"),
        "cpuid": X86DocEntry("cpuid", "Query CPU identification and feature flags (leaf in EAX)"),
        "rdtsc": X86DocEntry("rdtsc", "Read 64-bit Time-Stamp Counter into EDX:EAX"),
        "rdtscp": X86DocEntry("rdtscp", "Read Time-Stamp Counter and processor ID (serializing)"),
        "rdmsr": X86DocEntry("rdmsr", "Read Model-Specific Register indexed by ECX into EDX:EAX"),
        "wrmsr": X86DocEntry("wrmsr", "Write EDX:EAX into Model-Specific Register indexed by ECX"),
        "in": X86DocEntry("in al|ax|eax, port", att: "in port, %al|%ax|%eax", "Read data from hardware I/O port"),
        "out": X86DocEntry("out port, al|ax|eax", att: "out %al|%ax|%eax, port", "Write data to hardware I/O port"),
        "lgdt": X86DocEntry("lgdt [mem]", "Load Global Descriptor Table Register (GDTR)"),
        "lidt": X86DocEntry("lidt [mem]", "Load Interrupt Descriptor Table Register (IDTR)"),
        "sgdt": X86DocEntry("sgdt [mem]", "Store Global Descriptor Table Register (GDTR)"),
        "sidt": X86DocEntry("sidt [mem]", "Store Interrupt Descriptor Table Register (IDTR)"),
        "ltr": X86DocEntry("ltr sel", "Load Task Register selector"),
        "invlpg": X86DocEntry("invlpg [mem]", "Invalidate TLB entry for virtual address"),
        "wbinvd": X86DocEntry("wbinvd", "Write back and invalidate internal CPU caches"),
        "mfence": X86DocEntry("mfence", "Memory Fence (serializes all loads and stores)"),
        "lfence": X86DocEntry("lfence", "Load Fence (serializes loads and speculative execution)"),
        "sfence": X86DocEntry("sfence", "Store Fence (serializes stores to memory)"),
        "pause": X86DocEntry("pause", "Spin-wait loop hint (reduces power & memory-order violations)"),
        "ud2": X86DocEntry("ud2", "Undefined instruction (guaranteed #UD invalid-opcode trap)"),
        "swapgs": X86DocEntry("swapgs", "Swap GS base MSR with KernelGSBase MSR on kernel entry/exit"),

        // Common SSE / AVX
        "movaps": X86DocEntry("movaps xmm1, xmm2/m128", att: "movaps src, dst", "Move aligned packed single-precision floats (16-byte aligned)"),
        "movups": X86DocEntry("movups xmm1, xmm2/m128", att: "movups src, dst", "Move unaligned packed single-precision floats"),
        "movdqa": X86DocEntry("movdqa xmm1, xmm2/m128", att: "movdqa src, dst", "Move aligned 128-bit integer vector"),
        "movdqu": X86DocEntry("movdqu xmm1, xmm2/m128", att: "movdqu src, dst", "Move unaligned 128-bit integer vector"),
        "movss": X86DocEntry("movss xmm1, xmm2/m32", att: "movss src, dst", "Move scalar single-precision float"),
        "addss": X86DocEntry("addss dst, src", att: "addss src, dst", "Add scalar single-precision floats"),
        "addsd": X86DocEntry("addsd dst, src", att: "addsd src, dst", "Add scalar double-precision floats"),
        "subss": X86DocEntry("subss dst, src", att: "subss src, dst", "Subtract scalar single-precision floats"),
        "subsd": X86DocEntry("subsd dst, src", att: "subsd src, dst", "Subtract scalar double-precision floats"),
        "mulss": X86DocEntry("mulss dst, src", att: "mulss src, dst", "Multiply scalar single-precision floats"),
        "mulsd": X86DocEntry("mulsd dst, src", att: "mulsd src, dst", "Multiply scalar double-precision floats"),
        "divss": X86DocEntry("divss dst, src", att: "divss src, dst", "Divide scalar single-precision floats"),
        "divsd": X86DocEntry("divsd dst, src", att: "divsd src, dst", "Divide scalar double-precision floats"),
        "pxor": X86DocEntry("pxor dst, src", att: "pxor src, dst", "Bitwise XOR 128-bit XMM registers (zeroes XMM when dst == src)"),
        "xorps": X86DocEntry("xorps dst, src", att: "xorps src, dst", "Bitwise XOR packed single-precision floats"),
        "xorpd": X86DocEntry("xorpd dst, src", att: "xorpd src, dst", "Bitwise XOR packed double-precision floats"),
        "ucomiss": X86DocEntry("ucomiss xmm1, xmm2/m32", att: "ucomiss src, dst", "Unordered compare scalar single-precision floats (sets EFLAGS)"),
        "ucomisd": X86DocEntry("ucomisd xmm1, xmm2/m64", att: "ucomisd src, dst", "Unordered compare scalar double-precision floats (sets EFLAGS)"),
        "cvtsi2sd": X86DocEntry("cvtsi2sd xmm, r/m", att: "cvtsi2sd src, dst", "Convert integer to scalar double-precision float"),
        "cvtsd2si": X86DocEntry("cvtsd2si reg, xmm/m64", att: "cvtsd2si src, dst", "Convert scalar double-precision float to integer")
    ]

    // MARK: - RISC-V 64 Instruction Table

    private static let riscvTable: [String: DocEntry] = [
        // Upper immediates & pseudo-moves
        "lui": DocEntry("lui rd, imm", "Load upper 20-bit immediate into bits [31:12] and sign-extend"),
        "auipc": DocEntry("auipc rd, imm", "Add upper 20-bit immediate to PC"),
        "mv": DocEntry("mv rd, rs", "Copy register rs into rd (pseudo: addi rd, rs, 0)"),
        "li": DocEntry("li rd, imm", "Load immediate constant into register (pseudo)"),
        "la": DocEntry("la rd, symbol", "Load PC-relative symbol address (pseudo)"),
        "nop": DocEntry("nop", "No operation (pseudo: addi x0, x0, 0)"),

        // Loads & Stores
        "lb": DocEntry("lb rd, off(rs1)", "Load signed byte from memory and sign-extend"),
        "lh": DocEntry("lh rd, off(rs1)", "Load signed 16-bit halfword and sign-extend"),
        "lw": DocEntry("lw rd, off(rs1)", "Load signed 32-bit word and sign-extend"),
        "ld": DocEntry("ld rd, off(rs1)", "Load 64-bit doubleword from memory"),
        "lbu": DocEntry("lbu rd, off(rs1)", "Load unsigned byte and zero-extend"),
        "lhu": DocEntry("lhu rd, off(rs1)", "Load unsigned 16-bit halfword and zero-extend"),
        "lwu": DocEntry("lwu rd, off(rs1)", "Load unsigned 32-bit word and zero-extend"),
        "sb": DocEntry("sb rs2, off(rs1)", "Store low byte of rs2 to memory"),
        "sh": DocEntry("sh rs2, off(rs1)", "Store low 16-bit halfword of rs2 to memory"),
        "sw": DocEntry("sw rs2, off(rs1)", "Store low 32-bit word of rs2 to memory"),
        "sd": DocEntry("sd rs2, off(rs1)", "Store 64-bit doubleword rs2 to memory"),

        // Arithmetic, Logic & Shifts
        "addi": DocEntry("addi rd, rs1, imm", "Add 12-bit sign-extended immediate to rs1"),
        "addiw": DocEntry("addiw rd, rs1, imm", "Add immediate (32-bit) and sign-extend result to 64-bit"),
        "add": DocEntry("add rd, rs1, rs2", "Add registers: rd = rs1 + rs2"),
        "addw": DocEntry("addw rd, rs1, rs2", "Add low 32 bits and sign-extend to 64-bit"),
        "sub": DocEntry("sub rd, rs1, rs2", "Subtract registers: rd = rs1 - rs2"),
        "subw": DocEntry("subw rd, rs1, rs2", "Subtract low 32 bits and sign-extend to 64-bit"),
        "neg": DocEntry("neg rd, rs", "Two's-complement negate (pseudo: sub rd, x0, rs)"),
        "not": DocEntry("not rd, rs", "Bitwise NOT (pseudo: xori rd, rs, -1)"),
        "andi": DocEntry("andi rd, rs1, imm", "Bitwise AND with 12-bit immediate"),
        "ori": DocEntry("ori rd, rs1, imm", "Bitwise OR with 12-bit immediate"),
        "xori": DocEntry("xori rd, rs1, imm", "Bitwise XOR with 12-bit immediate"),
        "and": DocEntry("and rd, rs1, rs2", "Bitwise AND: rd = rs1 & rs2"),
        "or": DocEntry("or rd, rs1, rs2", "Bitwise OR: rd = rs1 | rs2"),
        "xor": DocEntry("xor rd, rs1, rs2", "Bitwise XOR: rd = rs1 ^ rs2"),
        "slli": DocEntry("slli rd, rs1, shamt", "Shift left logical by immediate"),
        "srli": DocEntry("srli rd, rs1, shamt", "Shift right logical by immediate"),
        "srai": DocEntry("srai rd, rs1, shamt", "Shift right arithmetic by immediate"),
        "sll": DocEntry("sll rd, rs1, rs2", "Shift left logical by rs2"),
        "srl": DocEntry("srl rd, rs1, rs2", "Shift right logical by rs2"),
        "sra": DocEntry("sra rd, rs1, rs2", "Shift right arithmetic by rs2"),
        "slt": DocEntry("slt rd, rs1, rs2", "Set rd = 1 if signed rs1 < rs2, else 0"),
        "sltu": DocEntry("sltu rd, rs1, rs2", "Set rd = 1 if unsigned rs1 < rs2, else 0"),
        "slti": DocEntry("slti rd, rs1, imm", "Set rd = 1 if signed rs1 < imm, else 0"),
        "sltiu": DocEntry("sltiu rd, rs1, imm", "Set rd = 1 if unsigned rs1 < imm, else 0"),
        "seqz": DocEntry("seqz rd, rs", "Set rd = 1 if rs == 0, else 0 (pseudo)"),
        "snez": DocEntry("snez rd, rs", "Set rd = 1 if rs != 0, else 0 (pseudo)"),
        "mul": DocEntry("mul rd, rs1, rs2", "Multiply registers (low 64 bits)"),
        "mulh": DocEntry("mulh rd, rs1, rs2", "High 64 bits of signed 64×64 multiply"),
        "div": DocEntry("div rd, rs1, rs2", "Signed integer division"),
        "divu": DocEntry("divu rd, rs1, rs2", "Unsigned integer division"),
        "rem": DocEntry("rem rd, rs1, rs2", "Signed integer remainder"),
        "remu": DocEntry("remu rd, rs1, rs2", "Unsigned integer remainder"),

        // Branches & Jumps
        "jal": DocEntry("jal rd, <label>", "Jump and link (saves PC+4 in rd)"),
        "jalr": DocEntry("jalr rd, off(rs1)", "Indirect jump and link to (rs1 + off) & ~1"),
        "j": DocEntry("j <label>", "Unconditional jump (pseudo: jal x0, label)"),
        "jr": DocEntry("jr rs", "Indirect jump to address in rs (pseudo: jalr x0, 0(rs))"),
        "call": DocEntry("call <symbol>", "Call far subroutine (pseudo: auipc + jalr ra)"),
        "tail": DocEntry("tail <symbol>", "Tail-call far subroutine (pseudo)"),
        "ret": DocEntry("ret", "Return from subroutine (pseudo: jalr x0, 0(ra))"),
        "beq": DocEntry("beq rs1, rs2, <label>", "Branch if rs1 == rs2"),
        "bne": DocEntry("bne rs1, rs2, <label>", "Branch if rs1 != rs2"),
        "blt": DocEntry("blt rs1, rs2, <label>", "Branch if signed rs1 < rs2"),
        "bge": DocEntry("bge rs1, rs2, <label>", "Branch if signed rs1 >= rs2"),
        "bltu": DocEntry("bltu rs1, rs2, <label>", "Branch if unsigned rs1 < rs2"),
        "bgeu": DocEntry("bgeu rs1, rs2, <label>", "Branch if unsigned rs1 >= rs2"),
        "beqz": DocEntry("beqz rs, <label>", "Branch if rs == 0 (pseudo)"),
        "bnez": DocEntry("bnez rs, <label>", "Branch if rs != 0 (pseudo)"),
        "blez": DocEntry("blez rs, <label>", "Branch if signed rs <= 0 (pseudo)"),
        "bgez": DocEntry("bgez rs, <label>", "Branch if signed rs >= 0 (pseudo)"),
        "bltz": DocEntry("bltz rs, <label>", "Branch if signed rs < 0 (pseudo)"),
        "bgtz": DocEntry("bgtz rs, <label>", "Branch if signed rs > 0 (pseudo)"),
        "bgt": DocEntry("bgt rs1, rs2, <label>", "Branch if signed rs1 > rs2 (pseudo)"),
        "ble": DocEntry("ble rs1, rs2, <label>", "Branch if signed rs1 <= rs2 (pseudo)"),

        // System, CSR & Barriers
        "fence": DocEntry("fence pred, succ", "Memory ordering fence"),
        "fence.i": DocEntry("fence.i", "Synchronize instruction and data streams"),
        "sfence.vma": DocEntry("sfence.vma {rs1, rs2}", "Supervisor TLB flush / virtual-memory fence"),
        "ecall": DocEntry("ecall", "Environment call (syscall / trap to higher privilege mode)"),
        "ebreak": DocEntry("ebreak", "Software breakpoint trap"),
        "mret": DocEntry("mret", "Return from Machine-mode trap handler"),
        "sret": DocEntry("sret", "Return from Supervisor-mode trap handler"),
        "wfi": DocEntry("wfi", "Wait For Interrupt (low-power idle)"),
        "csrrw": DocEntry("csrrw rd, csr, rs1", "Atomic read and write Control/Status Register"),
        "csrrs": DocEntry("csrrs rd, csr, rs1", "Atomic read and set bits in CSR"),
        "csrrc": DocEntry("csrrc rd, csr, rs1", "Atomic read and clear bits in CSR"),
        "csrr": DocEntry("csrr rd, csr", "Read Control/Status Register (pseudo)"),
        "csrw": DocEntry("csrw csr, rs", "Write Control/Status Register (pseudo)"),
        "csrs": DocEntry("csrs csr, rs", "Set bits in Control/Status Register (pseudo)"),
        "csrc": DocEntry("csrc csr, rs", "Clear bits in Control/Status Register (pseudo)")
    ]

    // MARK: - ARM32 Instruction Table

    private static let arm32Table: [String: DocEntry] = [
        "mov": DocEntry("mov Rd, op2", "Copy register or immediate into Rd"),
        "mvn": DocEntry("mvn Rd, op2", "Bitwise NOT of op2 into Rd"),
        "add": DocEntry("add Rd, Rn, op2", "Add Rn and op2 into Rd"),
        "sub": DocEntry("sub Rd, Rn, op2", "Subtract op2 from Rn into Rd"),
        "rsb": DocEntry("rsb Rd, Rn, op2", "Reverse subtract: Rd = op2 - Rn"),
        "mul": DocEntry("mul Rd, Rn, Rm", "Multiply registers: Rd = Rn * Rm"),
        "and": DocEntry("and Rd, Rn, op2", "Bitwise AND"),
        "orr": DocEntry("orr Rd, Rn, op2", "Bitwise OR"),
        "eor": DocEntry("eor Rd, Rn, op2", "Bitwise XOR"),
        "bic": DocEntry("bic Rd, Rn, op2", "Bitwise bit clear: Rd = Rn & ~op2"),
        "cmp": DocEntry("cmp Rn, op2", "Compare Rn - op2 and update CPSR flags"),
        "cmn": DocEntry("cmn Rn, op2", "Compare Rn + op2 and update CPSR flags"),
        "tst": DocEntry("tst Rn, op2", "Bitwise test Rn & op2 and update CPSR flags"),
        "teq": DocEntry("teq Rn, op2", "Bitwise equivalence Rn ^ op2 and update CPSR flags"),
        "ldr": DocEntry("ldr Rt, [Rn{, #off}]", "Load 32-bit word from memory"),
        "ldrb": DocEntry("ldrb Rt, [Rn{, #off}]", "Load unsigned byte from memory"),
        "ldrh": DocEntry("ldrh Rt, [Rn{, #off}]", "Load unsigned halfword from memory"),
        "str": DocEntry("str Rt, [Rn{, #off}]", "Store 32-bit word to memory"),
        "strb": DocEntry("strb Rt, [Rn{, #off}]", "Store byte to memory"),
        "strh": DocEntry("strh Rt, [Rn{, #off}]", "Store halfword to memory"),
        "ldm": DocEntry("ldm Rn{!}, {reglist}", "Load multiple registers from memory"),
        "stm": DocEntry("stm Rn{!}, {reglist}", "Store multiple registers to memory"),
        "push": DocEntry("push {reglist}", "Push registers onto stack (decrement SP)"),
        "pop": DocEntry("pop {reglist}", "Pop registers from stack (increment SP)"),
        "b": DocEntry("b <label>", "Branch to label"),
        "bl": DocEntry("bl <label>", "Branch with link (call subroutine; saves PC in LR)"),
        "bx": DocEntry("bx Rm", "Branch and exchange instruction set (ARM/Thumb)"),
        "blx": DocEntry("blx Rm|<label>", "Branch with link and exchange instruction set"),
        "cbz": DocEntry("cbz Rn, <label>", "Compare and branch if zero (Thumb-2)"),
        "cbnz": DocEntry("cbnz Rn, <label>", "Compare and branch if non-zero (Thumb-2)"),
        "svc": DocEntry("svc #imm", "Supervisor call (software interrupt)"),
        "mrs": DocEntry("mrs Rd, CPSR|SPSR", "Move status register to general-purpose register"),
        "msr": DocEntry("msr CPSR|SPSR, Rm", "Move general-purpose register to status register"),
        "nop": DocEntry("nop", "No operation"),
        "dsb": DocEntry("dsb {<option>}", "Data Synchronization Barrier"),
        "dmb": DocEntry("dmb {<option>}", "Data Memory Barrier"),
        "isb": DocEntry("isb {<option>}", "Instruction Synchronization Barrier"),
        "wfi": DocEntry("wfi", "Wait For Interrupt"),
        "wfe": DocEntry("wfe", "Wait For Event")
    ]
}
