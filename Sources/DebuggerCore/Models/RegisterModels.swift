import Foundation

public enum RegisterGroup: String, CaseIterable, Codable, Sendable, Identifiable {
    case general = "General"
    case flags = "Flags"
    case system = "System / Control"
    case simd = "FP / SIMD"
    case segment = "Segments"

    public var id: String { rawValue }
}

public struct FlagBit: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let bitIndex: Int
    public let isSet: Bool
    public let description: String

    public init(name: String, bitIndex: Int, isSet: Bool, description: String) {
        self.id = "\(name)_\(bitIndex)"
        self.name = name
        self.bitIndex = bitIndex
        self.isSet = isSet
        self.description = description
    }
}

public struct RegisterValue: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let number: Int
    public let name: String
    public let rawHex: String
    public let numericValue: UInt64?
    public let group: RegisterGroup
    public let annotation: String?

    public init(
        number: Int,
        name: String,
        rawHex: String,
        numericValue: UInt64? = nil,
        group: RegisterGroup = .general,
        annotation: String? = nil
    ) {
        self.id = name
        self.number = number
        self.name = name
        self.rawHex = rawHex
        self.numericValue = numericValue ?? Address(hexString: rawHex)?.rawValue
        self.group = group
        self.annotation = annotation
    }

    public func formattedValue(pointerWidthBytes: Int = 8) -> String {
        if let val = numericValue {
            return Address(val).formattedHex(width: pointerWidthBytes * 2)
        }
        if rawHex.count > 48 {
            // Compact verbose GDB SIMD structs like "{v8_float = ..., v2_int128 = {0x0, 0x0}}"
            for key in ["uint128 = ", "v2_int128 = ", "v4_int64 = ", "v2_int64 = "] {
                if let range = rawHex.range(of: key) {
                    let tail = rawHex[range.upperBound...]
                    if let end = tail.firstIndex(of: "}") {
                        let slice = tail.hasPrefix("{") ? tail[...end] : tail[..<end]
                        return String(slice).trimmingCharacters(in: .whitespaces)
                    }
                    return String(tail).trimmingCharacters(in: .whitespaces)
                }
            }
            return String(rawHex.prefix(44)) + "…"
        }
        return rawHex
    }
}

/// Classifies architecture registers into ergonomic banks and decodes CPU status flags.
public enum RegisterClassifier {
    public static func classify(name: String, architecture: TargetArchitecture) -> RegisterGroup {
        let lower = name.lowercased()

        if lower == "eflags" || lower == "rflags" || lower == "cpsr" || lower == "pstate" || lower == "spsr_el1" {
            return .flags
        }

        if lower.hasPrefix("xmm") || lower.hasPrefix("ymm") || lower.hasPrefix("zmm")
            || lower.hasPrefix("st") && lower.count <= 3
            || lower.hasPrefix("v") && Int(lower.dropFirst()) != nil
            || lower.hasPrefix("q") && Int(lower.dropFirst()) != nil
            || lower.hasPrefix("d") && Int(lower.dropFirst()) != nil
            || lower == "fpsr" || lower == "fpcr" || lower == "mxcsr"
        {
            return .simd
        }

        if ["cs", "ds", "es", "fs", "gs", "ss", "fs_base", "gs_base"].contains(lower) {
            return .segment
        }

        if lower.hasPrefix("cr") || lower.hasPrefix("dr") || lower.hasPrefix("msr")
            || lower.contains("_el") || lower == "efer" || lower == "gdtr" || lower == "idtr"
            || lower == "tr" || lower == "ldtr" || lower == "mstatus" || lower == "satp"
            || lower == "mtvec" || lower == "mepc" || lower == "mcause"
        {
            return .system
        }

        return .general
    }

    /// Decodes x86 RFLAGS/EFLAGS or AArch64 CPSR/PSTATE into clickable flag bits.
    public static func decodeFlags(value: UInt64, architecture: TargetArchitecture) -> [FlagBit] {
        switch architecture {
        case .x86_64, .x86_32, .x86_16:
            return [
                FlagBit(name: "CF", bitIndex: 0, isSet: (value & (1 << 0)) != 0, description: "Carry Flag"),
                FlagBit(name: "PF", bitIndex: 2, isSet: (value & (1 << 2)) != 0, description: "Parity Flag"),
                FlagBit(name: "AF", bitIndex: 4, isSet: (value & (1 << 4)) != 0, description: "Auxiliary Carry"),
                FlagBit(name: "ZF", bitIndex: 6, isSet: (value & (1 << 6)) != 0, description: "Zero Flag"),
                FlagBit(name: "SF", bitIndex: 7, isSet: (value & (1 << 7)) != 0, description: "Sign Flag"),
                FlagBit(name: "TF", bitIndex: 8, isSet: (value & (1 << 8)) != 0, description: "Trap Flag"),
                FlagBit(name: "IF", bitIndex: 9, isSet: (value & (1 << 9)) != 0, description: "Interrupt Enable"),
                FlagBit(name: "DF", bitIndex: 10, isSet: (value & (1 << 10)) != 0, description: "Direction Flag"),
                FlagBit(name: "OF", bitIndex: 11, isSet: (value & (1 << 11)) != 0, description: "Overflow Flag")
            ]
        case .aarch64:
            return [
                FlagBit(name: "N", bitIndex: 31, isSet: (value & (1 << 31)) != 0, description: "Negative Condition"),
                FlagBit(name: "Z", bitIndex: 30, isSet: (value & (1 << 30)) != 0, description: "Zero Condition"),
                FlagBit(name: "C", bitIndex: 29, isSet: (value & (1 << 29)) != 0, description: "Carry Condition"),
                FlagBit(name: "V", bitIndex: 28, isSet: (value & (1 << 28)) != 0, description: "Overflow Condition"),
                FlagBit(name: "D", bitIndex: 9, isSet: (value & (1 << 9)) != 0, description: "Debug Exception Mask"),
                FlagBit(name: "A", bitIndex: 8, isSet: (value & (1 << 8)) != 0, description: "SError Interrupt Mask"),
                FlagBit(name: "I", bitIndex: 7, isSet: (value & (1 << 7)) != 0, description: "IRQ Interrupt Mask"),
                FlagBit(name: "F", bitIndex: 6, isSet: (value & (1 << 6)) != 0, description: "FIQ Interrupt Mask")
            ]
        default:
            return []
        }
    }

    /// Extracts AArch64 Exception Level (EL0..EL3) from CPSR/PSTATE bits [3:2].
    public static func decodeAArch64ExceptionLevel(cpsr: UInt64) -> String {
        let el = (cpsr >> 2) & 0x3
        let spSel = (cpsr & 0x1) == 0 ? "t" : "h"
        return "EL\(el)\(spSel)"
    }
}
