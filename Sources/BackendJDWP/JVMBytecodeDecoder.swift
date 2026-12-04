import Foundation
import DebuggerCore

/// Lightweight JVM bytecode decoder (similar to `javap -c`) turning raw `Method.Bytecodes` bytes
/// into `DisassemblyInstruction` rows with jump target offsets and source line mappings.
public enum JVMBytecodeDecoder {
    public static func decode(
        bytes: Data,
        functionName: String?,
        sourceFile: String?,
        lineByBCI: [Int: Int]
    ) -> [DisassemblyInstruction] {
        var result: [DisassemblyInstruction] = []
        let n = bytes.count
        var i = 0
        var currentLine: Int? = nil

        func u8(_ idx: Int) -> UInt8 { bytes[bytes.startIndex + idx] }
        func s8(_ idx: Int) -> Int8 { Int8(bitPattern: u8(idx)) }
        func u16(_ idx: Int) -> UInt16 { (UInt16(u8(idx)) << 8) | UInt16(u8(idx + 1)) }
        func s16(_ idx: Int) -> Int16 { Int16(bitPattern: u16(idx)) }
        func s32(_ idx: Int) -> Int32 {
            var v: UInt32 = 0
            for k in 0..<4 { v = (v << 8) | UInt32(u8(idx + k)) }
            return Int32(bitPattern: v)
        }

        while i < n {
            if let mapped = lineByBCI[i] {
                currentLine = mapped
            }
            let start = i
            let op = u8(i)
            let (mnemonic, operands, length) = decodeOne(op: op, at: i, count: n, u8: u8, s8: s8, u16: u16, s16: s16, s32: s32)
            let safeLen = max(1, min(length, n - start))
            let opHex = (start..<(start + safeLen))
                .map { String(format: "%02x", u8($0)) }
                .joined(separator: " ")
            let fullText = operands.isEmpty ? mnemonic : "\(mnemonic) \(operands)"

            result.append(DisassemblyInstruction(
                address: Address(UInt64(start)),
                opcodes: opHex,
                fullText: fullText,
                functionName: functionName,
                functionOffset: start,
                sourceFile: sourceFile,
                sourceLine: currentLine
            ))
            i += safeLen
        }

        return result
    }

    private static func decodeOne(
        op: UInt8,
        at i: Int,
        count n: Int,
        u8: (Int) -> UInt8,
        s8: (Int) -> Int8,
        u16: (Int) -> UInt16,
        s16: (Int) -> Int16,
        s32: (Int) -> Int32
    ) -> (mnemonic: String, operands: String, length: Int) {
        func targetHex(_ delta: Int) -> String {
            let target = max(0, i + delta)
            return String(format: "0x%x", target)
        }

        switch op {
        case 0x00: return ("nop", "", 1)
        case 0x01: return ("aconst_null", "", 1)
        case 0x02: return ("iconst_m1", "", 1)
        case 0x03: return ("iconst_0", "", 1)
        case 0x04: return ("iconst_1", "", 1)
        case 0x05: return ("iconst_2", "", 1)
        case 0x06: return ("iconst_3", "", 1)
        case 0x07: return ("iconst_4", "", 1)
        case 0x08: return ("iconst_5", "", 1)
        case 0x09: return ("lconst_0", "", 1)
        case 0x0a: return ("lconst_1", "", 1)
        case 0x0b: return ("fconst_0", "", 1)
        case 0x0c: return ("fconst_1", "", 1)
        case 0x0d: return ("fconst_2", "", 1)
        case 0x0e: return ("dconst_0", "", 1)
        case 0x0f: return ("dconst_1", "", 1)
        case 0x10: return ("bipush", i + 1 < n ? "\(s8(i + 1))" : "?", 2)
        case 0x11: return ("sipush", i + 2 < n ? "\(s16(i + 1))" : "?", 3)
        case 0x12: return ("ldc", i + 1 < n ? "#\(u8(i + 1))" : "?", 2)
        case 0x13: return ("ldc_w", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0x14: return ("ldc2_w", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0x15: return ("iload", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0x16: return ("lload", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0x17: return ("fload", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0x18: return ("dload", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0x19: return ("aload", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0x1a...0x1d: return ("iload_\(op - 0x1a)", "", 1)
        case 0x1e...0x21: return ("lload_\(op - 0x1e)", "", 1)
        case 0x22...0x25: return ("fload_\(op - 0x22)", "", 1)
        case 0x26...0x29: return ("dload_\(op - 0x26)", "", 1)
        case 0x2a...0x2d: return ("aload_\(op - 0x2a)", "", 1)
        case 0x2e: return ("iaload", "", 1)
        case 0x2f: return ("laload", "", 1)
        case 0x30: return ("faload", "", 1)
        case 0x31: return ("daload", "", 1)
        case 0x32: return ("aaload", "", 1)
        case 0x33: return ("baload", "", 1)
        case 0x34: return ("caload", "", 1)
        case 0x35: return ("saload", "", 1)
        case 0x36: return ("istore", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0x37: return ("lstore", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0x38: return ("fstore", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0x39: return ("dstore", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0x3a: return ("astore", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0x3b...0x3e: return ("istore_\(op - 0x3b)", "", 1)
        case 0x3f...0x42: return ("lstore_\(op - 0x3f)", "", 1)
        case 0x43...0x46: return ("fstore_\(op - 0x43)", "", 1)
        case 0x47...0x4a: return ("dstore_\(op - 0x47)", "", 1)
        case 0x4b...0x4e: return ("astore_\(op - 0x4b)", "", 1)
        case 0x4f: return ("iastore", "", 1)
        case 0x50: return ("lastore", "", 1)
        case 0x51: return ("fastore", "", 1)
        case 0x52: return ("dastore", "", 1)
        case 0x53: return ("aastore", "", 1)
        case 0x54: return ("bastore", "", 1)
        case 0x55: return ("castore", "", 1)
        case 0x56: return ("sastore", "", 1)
        case 0x57: return ("pop", "", 1)
        case 0x58: return ("pop2", "", 1)
        case 0x59: return ("dup", "", 1)
        case 0x5a: return ("dup_x1", "", 1)
        case 0x5b: return ("dup_x2", "", 1)
        case 0x5c: return ("dup2", "", 1)
        case 0x5f: return ("swap", "", 1)
        case 0x60: return ("iadd", "", 1)
        case 0x61: return ("ladd", "", 1)
        case 0x62: return ("fadd", "", 1)
        case 0x63: return ("dadd", "", 1)
        case 0x64: return ("isub", "", 1)
        case 0x65: return ("lsub", "", 1)
        case 0x68: return ("imul", "", 1)
        case 0x69: return ("lmul", "", 1)
        case 0x6c: return ("idiv", "", 1)
        case 0x6d: return ("ldiv", "", 1)
        case 0x70: return ("irem", "", 1)
        case 0x74: return ("ineg", "", 1)
        case 0x84: return ("iinc", i + 2 < n ? "\(u8(i + 1)), \(s8(i + 2))" : "?", 3)
        case 0x85: return ("i2l", "", 1)
        case 0x86: return ("i2f", "", 1)
        case 0x87: return ("i2d", "", 1)
        case 0x88: return ("l2i", "", 1)
        case 0x94: return ("lcmp", "", 1)
        case 0x99: return ("ifeq", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0x9a: return ("ifne", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0x9b: return ("iflt", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0x9c: return ("ifge", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0x9d: return ("ifgt", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0x9e: return ("ifle", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0x9f: return ("if_icmpeq", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xa0: return ("if_icmpne", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xa1: return ("if_icmplt", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xa2: return ("if_icmpge", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xa3: return ("if_icmpgt", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xa4: return ("if_icmple", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xa5: return ("if_acmpeq", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xa6: return ("if_acmpne", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xa7: return ("goto", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xa8: return ("jsr", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xa9: return ("ret", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0xaa: // tableswitch
            let pad = (4 - ((i + 1) % 4)) % 4
            let base = i + 1 + pad
            guard base + 12 <= n else { return ("tableswitch", "", 1) }
            let low = s32(base + 4)
            let high = s32(base + 8)
            let count = max(0, Int(high) - Int(low) + 1)
            return ("tableswitch", "\(low)..\(high)", 1 + pad + 12 + count * 4)
        case 0xab: // lookupswitch
            let pad = (4 - ((i + 1) % 4)) % 4
            let base = i + 1 + pad
            guard base + 8 <= n else { return ("lookupswitch", "", 1) }
            let npairs = max(0, Int(s32(base + 4)))
            return ("lookupswitch", "\(npairs) pairs", 1 + pad + 8 + npairs * 8)
        case 0xac: return ("ireturn", "", 1)
        case 0xad: return ("lreturn", "", 1)
        case 0xae: return ("freturn", "", 1)
        case 0xaf: return ("dreturn", "", 1)
        case 0xb0: return ("areturn", "", 1)
        case 0xb1: return ("return", "", 1)
        case 0xb2: return ("getstatic", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0xb3: return ("putstatic", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0xb4: return ("getfield", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0xb5: return ("putfield", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0xb6: return ("invokevirtual", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0xb7: return ("invokespecial", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0xb8: return ("invokestatic", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0xb9: return ("invokeinterface", i + 2 < n ? "#\(u16(i + 1))" : "?", 5)
        case 0xba: return ("invokedynamic", i + 2 < n ? "#\(u16(i + 1))" : "?", 5)
        case 0xbb: return ("new", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0xbc: return ("newarray", i + 1 < n ? "\(u8(i + 1))" : "?", 2)
        case 0xbd: return ("anewarray", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0xbe: return ("arraylength", "", 1)
        case 0xbf: return ("athrow", "", 1)
        case 0xc0: return ("checkcast", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0xc1: return ("instanceof", i + 2 < n ? "#\(u16(i + 1))" : "?", 3)
        case 0xc2: return ("monitorenter", "", 1)
        case 0xc3: return ("monitorexit", "", 1)
        case 0xc6: return ("ifnull", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xc7: return ("ifnonnull", i + 2 < n ? targetHex(Int(s16(i + 1))) : "?", 3)
        case 0xc8: return ("goto_w", i + 4 < n ? targetHex(Int(s32(i + 1))) : "?", 5)
        case 0xc9: return ("jsr_w", i + 4 < n ? targetHex(Int(s32(i + 1))) : "?", 5)
        default:
            return (String(format: "op_0x%02x", op), "", 1)
        }
    }
}
