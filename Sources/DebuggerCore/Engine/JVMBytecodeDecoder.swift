import Foundation

/// Decodes raw JVM method bytecode (`Code` attribute bytes returned by JDWP `Method.Bytecodes`)
/// into `DisassemblyInstruction` entries annotated with `CodeLocation.bytecodeOffset`, operands,
/// resolved local variable / constant hints, and `LineNumberTable` mappings so `DisassemblyCanvasView`
/// and `BranchAnalyzer` work seamlessly for JVM targets.
public enum JVMBytecodeDecoder {
    public static func decode(
        bytes: [UInt8],
        scopeID: UInt64 = 0,
        methodName: String,
        sourceFile: String?,
        lineByBCI: [Int: Int] = [:],
        baseVirtualAddress: UInt64 = 0
    ) -> [DisassemblyInstruction] {
        var result: [DisassemblyInstruction] = []
        result.reserveCapacity(bytes.count / 2 + 1)

        var pc = 0
        var activeLine: Int? = lineByBCI[0]
        var wideNext = false

        while pc < bytes.count {
            if let line = lineByBCI[pc] {
                activeLine = line
            }
            let bci = pc
            let opcode = bytes[pc]
            let (mnemonic, operands, comment, nextPC) = decodeOne(
                bytes: bytes,
                pc: pc,
                baseVirtualAddress: baseVirtualAddress,
                wide: wideNext
            )
            wideNext = (opcode == 0xC4) // `wide` modifies only the immediately following instruction

            let opHex = bytes[pc..<min(nextPC, bytes.count)]
                .map { String(format: "%02x", $0) }
                .joined(separator: " ")

            let full = operands.isEmpty ? mnemonic : "\(mnemonic) \(operands)"
            let bciAddr = Address(baseVirtualAddress &+ UInt64(bci))

            result.append(DisassemblyInstruction(
                address: bciAddr,
                location: .bytecodeOffset(scopeID: scopeID, bci: UInt32(bci), methodName: methodName),
                opcodes: opHex,
                fullText: full,
                functionName: methodName,
                functionOffset: bci,
                sourceFile: sourceFile,
                sourceLine: activeLine,
                comment: comment
            ))
            pc = max(pc + 1, nextPC)
        }

        return result
    }

    // MARK: - Single Opcode Decoder

    private static func decodeOne(
        bytes: [UInt8],
        pc: Int,
        baseVirtualAddress: UInt64,
        wide: Bool
    ) -> (mnemonic: String, operands: String, comment: String?, nextPC: Int) {
        let op = bytes[pc]

        func u8(_ off: Int) -> UInt8? {
            guard pc + off < bytes.count else { return nil }
            return bytes[pc + off]
        }
        func i8(_ off: Int) -> Int? {
            u8(off).map { Int(Int8(bitPattern: $0)) }
        }
        func u16(_ off: Int) -> UInt16? {
            guard pc + off + 1 < bytes.count else { return nil }
            return (UInt16(bytes[pc + off]) << 8) | UInt16(bytes[pc + off + 1])
        }
        func i16(_ off: Int) -> Int? {
            u16(off).map { Int(Int16(bitPattern: $0)) }
        }
        func i32(_ off: Int) -> Int? {
            guard pc + off + 3 < bytes.count else { return nil }
            let u = (UInt32(bytes[pc + off]) << 24)
                | (UInt32(bytes[pc + off + 1]) << 16)
                | (UInt32(bytes[pc + off + 2]) << 8)
                | UInt32(bytes[pc + off + 3])
            return Int(Int32(bitPattern: u))
        }
        func branchTarget(_ off16: Int?) -> (String, String?) {
            guard let off = off16 else { return ("?", nil) }
            let targetBCI = max(0, pc + off)
            let addr = Address(baseVirtualAddress &+ UInt64(targetBCI))
            return (addr.formattedHex(width: 4), String(format: "bci +%04d (rel %+d)", targetBCI, off))
        }

        switch op {
        case 0x00: return ("nop", "", nil, pc + 1)
        case 0x01: return ("aconst_null", "", "push null", pc + 1)
        case 0x02: return ("iconst_m1", "", "push -1", pc + 1)
        case 0x03...0x08: return ("iconst_\(Int(op) - 0x03)", "", nil, pc + 1)
        case 0x09: return ("lconst_0", "", nil, pc + 1)
        case 0x0A: return ("lconst_1", "", nil, pc + 1)
        case 0x0B: return ("fconst_0", "", nil, pc + 1)
        case 0x0C: return ("fconst_1", "", nil, pc + 1)
        case 0x0D: return ("fconst_2", "", nil, pc + 1)
        case 0x0E: return ("dconst_0", "", nil, pc + 1)
        case 0x0F: return ("dconst_1", "", nil, pc + 1)
        case 0x10:
            let v = i8(1).map(String.init) ?? "?"
            return ("bipush", "#\(v)", nil, pc + 2)
        case 0x11:
            let v = i16(1).map(String.init) ?? "?"
            return ("sipush", "#\(v)", nil, pc + 3)
        case 0x12:
            let idx = u8(1).map { "#\($0)" } ?? "?"
            return ("ldc", idx, "constant pool", pc + 2)
        case 0x13:
            let idx = u16(1).map { "#\($0)" } ?? "?"
            return ("ldc_w", idx, "constant pool", pc + 3)
        case 0x14:
            let idx = u16(1).map { "#\($0)" } ?? "?"
            return ("ldc2_w", idx, "wide constant", pc + 3)
        case 0x15...0x19:
            let base = ["iload", "lload", "fload", "dload", "aload"][Int(op - 0x15)]
            if wide {
                let idx = u16(1).map { "slot_\($0)" } ?? "?"
                return (base, idx, "wide local", pc + 3)
            }
            let idx = u8(1).map { "slot_\($0)" } ?? "?"
            return (base, idx, nil, pc + 2)
        case 0x1A...0x1D: return ("iload_\(Int(op - 0x1A))", "", nil, pc + 1)
        case 0x1E...0x21: return ("lload_\(Int(op - 0x1E))", "", nil, pc + 1)
        case 0x22...0x25: return ("fload_\(Int(op - 0x22))", "", nil, pc + 1)
        case 0x26...0x29: return ("dload_\(Int(op - 0x26))", "", nil, pc + 1)
        case 0x2A...0x2D: return ("aload_\(Int(op - 0x2A))", "", "local 0 = this", pc + 1)
        case 0x2E...0x35:
            let names = ["iaload", "laload", "faload", "daload", "aaload", "baload", "caload", "saload"]
            return (names[Int(op - 0x2E)], "", "array load", pc + 1)
        case 0x36...0x3A:
            let base = ["istore", "lstore", "fstore", "dstore", "astore"][Int(op - 0x36)]
            if wide {
                let idx = u16(1).map { "slot_\($0)" } ?? "?"
                return (base, idx, "wide local", pc + 3)
            }
            let idx = u8(1).map { "slot_\($0)" } ?? "?"
            return (base, idx, nil, pc + 2)
        case 0x3B...0x3E: return ("istore_\(Int(op - 0x3B))", "", nil, pc + 1)
        case 0x3F...0x42: return ("lstore_\(Int(op - 0x3F))", "", nil, pc + 1)
        case 0x43...0x46: return ("fstore_\(Int(op - 0x43))", "", nil, pc + 1)
        case 0x47...0x4A: return ("dstore_\(Int(op - 0x47))", "", nil, pc + 1)
        case 0x4B...0x4E: return ("astore_\(Int(op - 0x4B))", "", nil, pc + 1)
        case 0x4F...0x56:
            let names = ["iastore", "lastore", "fastore", "dastore", "aastore", "bastore", "castore", "sastore"]
            return (names[Int(op - 0x4F)], "", "array store", pc + 1)
        case 0x57: return ("pop", "", nil, pc + 1)
        case 0x58: return ("pop2", "", nil, pc + 1)
        case 0x59: return ("dup", "", nil, pc + 1)
        case 0x5A: return ("dup_x1", "", nil, pc + 1)
        case 0x5B: return ("dup_x2", "", nil, pc + 1)
        case 0x5C: return ("dup2", "", nil, pc + 1)
        case 0x5D: return ("dup2_x1", "", nil, pc + 1)
        case 0x5E: return ("dup2_x2", "", nil, pc + 1)
        case 0x5F: return ("swap", "", nil, pc + 1)
        case 0x60...0x83:
            let math: [String] = [
                "iadd", "ladd", "fadd", "dadd", "isub", "lsub", "fsub", "dsub",
                "imul", "lmul", "fmul", "dmul", "idiv", "ldiv", "fdiv", "ddiv",
                "irem", "lrem", "frem", "drem", "ineg", "lneg", "fneg", "dneg",
                "ishl", "lshl", "ishr", "lshr", "iushr", "lushr", "iand", "land",
                "ior", "lor", "ixor", "lxor"
            ]
            return (math[Int(op - 0x60)], "", nil, pc + 1)
        case 0x84:
            if wide {
                let idx = u16(1).map { "slot_\($0)" } ?? "?"
                let delta = i16(3).map { "#\($0)" } ?? "?"
                return ("iinc", "\(idx), \(delta)", "wide increment", pc + 5)
            }
            let idx = u8(1).map { "slot_\($0)" } ?? "?"
            let delta = i8(2).map { "#\($0)" } ?? "?"
            return ("iinc", "\(idx), \(delta)", nil, pc + 3)
        case 0x85...0x93:
            let conv = [
                "i2l", "i2f", "i2d", "l2i", "l2f", "l2d", "f2i", "f2l",
                "f2d", "d2i", "d2l", "d2f", "i2b", "i2c", "i2s"
            ]
            return (conv[Int(op - 0x85)], "", nil, pc + 1)
        case 0x94: return ("lcmp", "", nil, pc + 1)
        case 0x95: return ("fcmpl", "", nil, pc + 1)
        case 0x96: return ("fcmpg", "", nil, pc + 1)
        case 0x97: return ("dcmpl", "", nil, pc + 1)
        case 0x98: return ("dcmpg", "", nil, pc + 1)
        case 0x99...0xA6:
            let conds = [
                "ifeq", "ifne", "iflt", "ifge", "ifgt", "ifle",
                "if_icmpeq", "if_icmpne", "if_icmplt", "if_icmpge",
                "if_icmpgt", "if_icmple", "if_acmpeq", "if_acmpne"
            ]
            let (target, note) = branchTarget(i16(1))
            return (conds[Int(op - 0x99)], target, note, pc + 3)
        case 0xA7:
            let (target, note) = branchTarget(i16(1))
            return ("goto", target, note, pc + 3)
        case 0xA8:
            let (target, note) = branchTarget(i16(1))
            return ("jsr", target, note, pc + 3)
        case 0xA9:
            if wide {
                let idx = u16(1).map { "slot_\($0)" } ?? "?"
                return ("ret", idx, "wide subroutine return", pc + 3)
            }
            let idx = u8(1).map { "slot_\($0)" } ?? "?"
            return ("ret", idx, "subroutine return", pc + 2)
        case 0xAA: // tableswitch
            let pad = (4 - ((pc + 1) % 4)) % 4
            let base = 1 + pad
            let defOff = i32(base) ?? 0
            let low = i32(base + 4) ?? 0
            let high = i32(base + 8) ?? low - 1
            let count = max(0, high - low + 1)
            let len = base + 12 + count * 4
            let target = Address(baseVirtualAddress &+ UInt64(max(0, pc + defOff))).formattedHex(width: 4)
            return ("tableswitch", "\(low)...\(high) -> \(target)", "\(count) cases", pc + len)
        case 0xAB: // lookupswitch
            let pad = (4 - ((pc + 1) % 4)) % 4
            let base = 1 + pad
            let defOff = i32(base) ?? 0
            let npairs = max(0, i32(base + 4) ?? 0)
            let len = base + 8 + npairs * 8
            let target = Address(baseVirtualAddress &+ UInt64(max(0, pc + defOff))).formattedHex(width: 4)
            return ("lookupswitch", "\(npairs) pairs -> \(target)", nil, pc + len)
        case 0xAC...0xB1:
            let rets = ["ireturn", "lreturn", "freturn", "dreturn", "areturn", "return"]
            return (rets[Int(op - 0xAC)], "", nil, pc + 1)
        case 0xB2...0xB5:
            let names = ["getstatic", "putstatic", "getfield", "putfield"]
            let idx = u16(1).map { "#\($0)" } ?? "?"
            return (names[Int(op - 0xB2)], idx, "field ref", pc + 3)
        case 0xB6...0xB8:
            let names = ["invokevirtual", "invokespecial", "invokestatic"]
            let idx = u16(1).map { "#\($0)" } ?? "?"
            return (names[Int(op - 0xB6)], idx, "method ref", pc + 3)
        case 0xB9:
            let idx = u16(1).map { "#\($0)" } ?? "?"
            let count = u8(3).map { "args:\($0)" } ?? ""
            return ("invokeinterface", "\(idx) \(count)".trimmingCharacters(in: .whitespaces), "interface call", pc + 5)
        case 0xBA:
            let idx = u16(1).map { "#\($0)" } ?? "?"
            return ("invokedynamic", idx, "bootstrap call site", pc + 5)
        case 0xBB:
            let idx = u16(1).map { "#\($0)" } ?? "?"
            return ("new", idx, "allocate object", pc + 3)
        case 0xBC:
            let atype = u8(1).map(primitiveArrayName) ?? "?"
            return ("newarray", atype, nil, pc + 2)
        case 0xBD:
            let idx = u16(1).map { "#\($0)" } ?? "?"
            return ("anewarray", idx, nil, pc + 3)
        case 0xBE: return ("arraylength", "", nil, pc + 1)
        case 0xBF: return ("athrow", "", "throw exception", pc + 1)
        case 0xC0:
            let idx = u16(1).map { "#\($0)" } ?? "?"
            return ("checkcast", idx, nil, pc + 3)
        case 0xC1:
            let idx = u16(1).map { "#\($0)" } ?? "?"
            return ("instanceof", idx, nil, pc + 3)
        case 0xC2: return ("monitorenter", "", nil, pc + 1)
        case 0xC3: return ("monitorexit", "", nil, pc + 1)
        case 0xC4: return ("wide", "", "next index is 16-bit", pc + 1)
        case 0xC5:
            let idx = u16(1).map { "#\($0)" } ?? "?"
            let dims = u8(3).map { "dims:\($0)" } ?? ""
            return ("multianewarray", "\(idx) \(dims)".trimmingCharacters(in: .whitespaces), nil, pc + 4)
        case 0xC6:
            let (target, note) = branchTarget(i16(1))
            return ("ifnull", target, note, pc + 3)
        case 0xC7:
            let (target, note) = branchTarget(i16(1))
            return ("ifnonnull", target, note, pc + 3)
        case 0xC8:
            let targetBCI = max(0, pc + (i32(1) ?? 0))
            return ("goto_w", Address(baseVirtualAddress &+ UInt64(targetBCI)).formattedHex(width: 4), "bci +\(targetBCI)", pc + 5)
        case 0xC9:
            let targetBCI = max(0, pc + (i32(1) ?? 0))
            return ("jsr_w", Address(baseVirtualAddress &+ UInt64(targetBCI)).formattedHex(width: 4), "bci +\(targetBCI)", pc + 5)
        case 0xCA: return ("breakpoint", "", "reserved debug trap", pc + 1)
        default:
            return (String(format: "op_0x%02x", op), "", nil, pc + 1)
        }
    }

    private static func primitiveArrayName(_ code: UInt8) -> String {
        switch code {
        case 4: return "boolean[]"
        case 5: return "char[]"
        case 6: return "float[]"
        case 7: return "double[]"
        case 8: return "byte[]"
        case 9: return "short[]"
        case 10: return "int[]"
        case 11: return "long[]"
        default: return "type(\(code))[]"
        }
    }
}
