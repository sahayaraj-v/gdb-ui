import Foundation

/// A normalized 64-bit target memory address.
public struct Address: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UInt64

    public init(_ rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public init?(hexString: String) {
        var cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("0x") || cleaned.hasPrefix("0X") {
            cleaned.removeFirst(2)
        }
        guard !cleaned.isEmpty, let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        self.rawValue = value
    }

    public static func < (lhs: Address, rhs: Address) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public func adding(_ offset: Int64) -> Address {
        Address(UInt64(bitPattern: Int64(bitPattern: rawValue) &+ offset))
    }

    public func formattedHex(width: Int = 16, prefix: Bool = true) -> String {
        let hex = String(rawValue, radix: 16, uppercase: false)
        let padded = hex.count < width ? String(repeating: "0", count: width - hex.count) + hex : hex
        return prefix ? "0x\(padded)" : padded
    }

    public var shortHex: String {
        "0x" + String(rawValue, radix: 16, uppercase: false)
    }

    public var description: String {
        formattedHex()
    }
}

public enum TargetArchitecture: String, CaseIterable, Codable, Sendable, Identifiable {
    case aarch64 = "aarch64"
    case x86_64 = "i386:x86-64"
    case x86_32 = "i386"
    case x86_16 = "i8086"
    case riscv64 = "riscv:rv64"
    case arm32 = "arm"
    case jvm = "jvm"
    case unknown = "unknown"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .aarch64: return "AArch64"
        case .x86_64: return "x86-64 (Long)"
        case .x86_32: return "x86-32 (Protected)"
        case .x86_16: return "x86-16 (Real)"
        case .riscv64: return "RISC-V 64"
        case .arm32: return "ARM32"
        case .jvm: return "JVM Bytecode"
        case .unknown: return "Auto"
        }
    }

    public var pointerWidthBytes: Int {
        switch self {
        case .aarch64, .x86_64, .riscv64, .unknown: return 8
        case .x86_32, .arm32: return 4
        case .x86_16, .jvm: return 2
        }
    }

    public var hexAddressWidth: Int {
        pointerWidthBytes * 2
    }

    public var programCounterRegister: String {
        switch self {
        case .aarch64, .riscv64, .arm32: return "pc"
        case .x86_64: return "rip"
        case .x86_32: return "eip"
        case .x86_16: return "ip"
        case .jvm: return "bci"
        case .unknown: return "pc"
        }
    }

    public var stackPointerRegister: String {
        switch self {
        case .aarch64, .riscv64, .arm32: return "sp"
        case .x86_64: return "rsp"
        case .x86_32: return "esp"
        case .x86_16, .jvm: return "sp"
        case .unknown: return "sp"
        }
    }

    public static func fromGDBString(_ raw: String) -> TargetArchitecture {
        let lower = raw.lowercased()
        if lower.contains("aarch64") || lower.contains("arm64") { return .aarch64 }
        if lower.contains("x86-64") || lower.contains("x86_64") { return .x86_64 }
        if lower.contains("i8086") { return .x86_16 }
        if lower.contains("i386") { return .x86_32 }
        if lower.contains("riscv") { return .riscv64 }
        if lower.contains("arm") { return .arm32 }
        if lower.contains("jvm") || lower.contains("java") { return .jvm }
        return .unknown
    }
}

public enum MemorySpace: String, CaseIterable, Codable, Sendable, Identifiable {
    case virtual = "Virtual"
    case physical = "Physical"

    public var id: String { rawValue }
}

public enum StepGranularity: String, Codable, Hashable, Sendable {
    case sourceLine
    case instruction
}

public enum DisassemblyMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case assemblyOnly = "Disassembly"
    case mixedSourceAndAssembly = "Mixed"

    public var id: String { rawValue }
}

public enum DisassemblySyntax: String, CaseIterable, Codable, Sendable, Identifiable {
    case intel = "intel"
    case att = "att"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .intel: return "Intel"
        case .att: return "AT&T"
        }
    }
}

public enum DisassemblyRange: Codable, Equatable, Sendable {
    case aroundAddress(Address, bytesBefore: UInt64, bytesAfter: UInt64)
    case addressRange(start: Address, end: Address)
    case sourceFile(path: String, line: Int, instructionLimit: Int)
}
