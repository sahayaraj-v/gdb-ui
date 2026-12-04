import XCTest
import DebuggerCore
@testable import BackendJDWP

final class BackendJDWPTests: XCTestCase {

    func testWriterReaderRoundTrip() throws {
        var writer = JDWPWriter()
        writer.writeByte(0x7F)
        writer.writeInt16(-42)
        writer.writeUInt16(0xCAFE)
        writer.writeInt32(-123456)
        writer.writeUInt32(0xDEAD_BEEF)
        writer.writeUInt64(0x0123_4567_89AB_CDEF)
        writer.writeID(0x0011_2233, size: 4)
        writer.writeID(0x1122_3344_5566_7788, size: 8)
        writer.writeString("Lcom/example/Main;")

        var reader = JDWPReader(writer.data)
        XCTAssertEqual(try reader.readByte(), 0x7F)
        XCTAssertEqual(try reader.readInt16(), -42)
        XCTAssertEqual(try reader.readUInt16(), 0xCAFE)
        XCTAssertEqual(try reader.readInt32(), -123456)
        XCTAssertEqual(try reader.readUInt32(), 0xDEAD_BEEF)
        XCTAssertEqual(try reader.readUInt64(), 0x0123_4567_89AB_CDEF)
        XCTAssertEqual(try reader.readID(size: 4), 0x0011_2233)
        XCTAssertEqual(try reader.readID(size: 8), 0x1122_3344_5566_7788)
        XCTAssertEqual(try reader.readString(), "Lcom/example/Main;")
        XCTAssertEqual(reader.remaining, 0)
    }

    func testCommandAndReplyPacketRoundTrip() throws {
        var payload = JDWPWriter()
        payload.writeString("Ljava/lang/String;")
        let cmd = JDWPPacket(id: 7, commandSet: 1, command: 2, payload: payload.data)
        let encoded = cmd.encode()
        let decoded = try JDWPPacket.decode(from: encoded)

        XCTAssertEqual(decoded, cmd)
        XCTAssertFalse(decoded.isReply)
        XCTAssertEqual(decoded.id, 7)
        XCTAssertEqual(decoded.commandSet, 1)
        XCTAssertEqual(decoded.command, 2)

        let reply = JDWPPacket(id: 7, errorCode: 20, payload: Data([0x01, 0x02]))
        let decodedReply = try JDWPPacket.decode(from: reply.encode())
        XCTAssertEqual(decodedReply, reply)
        XCTAssertTrue(decodedReply.isReply)
        XCTAssertEqual(decodedReply.errorCode, 20)
        XCTAssertEqual(decodedReply.payload, Data([0x01, 0x02]))
    }

    func testJVMBytecodeDecoderAndBranchAnalyzer() {
        // 0: iconst_0         (0x03)
        // 1: istore_1         (0x3c)
        // 2: iload_0          (0x1a)
        // 3: ifeq 0x09        (0x99, +6 -> 3+6 = 9)
        // 6: goto 0x0a        (0xa7, +4 -> 6+4 = 10)
        // 9: iconst_1         (0x04)
        // 10: ireturn         (0xac)
        let bytes: [UInt8] = [
            0x03,
            0x3c,
            0x1a,
            0x99, 0x00, 0x06,
            0xa7, 0x00, 0x04,
            0x04,
            0xac
        ]
        let decoded = JVMBytecodeDecoder.decode(
            bytes: bytes,
            methodName: "com.example.Main.check",
            sourceFile: "Main.java",
            lineByBCI: [0: 10, 2: 11, 9: 13]
        )

        XCTAssertEqual(decoded.count, 7)
        XCTAssertEqual(decoded[0].address, Address(0))
        XCTAssertEqual(decoded[0].mnemonic, "iconst_0")
        XCTAssertEqual(decoded[0].sourceLine, 10)

        XCTAssertEqual(decoded[3].address, Address(3))
        XCTAssertEqual(decoded[3].mnemonic, "ifeq")
        XCTAssertEqual(decoded[3].operands, "0x0009")
        XCTAssertEqual(decoded[3].sourceLine, 11)

        XCTAssertEqual(decoded[4].address, Address(6))
        XCTAssertEqual(decoded[4].mnemonic, "goto")
        XCTAssertEqual(decoded[4].operands, "0x000a")

        XCTAssertEqual(decoded[5].address, Address(9))
        XCTAssertEqual(decoded[5].sourceLine, 13)
        XCTAssertEqual(decoded[6].mnemonic, "ireturn")

        let items = decoded.map { DisassemblyItem(instruction: $0) }
        let arrows = BranchAnalyzer.analyze(
            items: items,
            architecture: .jvm,
            activePC: Address(3),
            registers: []
        )
        XCTAssertEqual(arrows.count, 2)
        XCTAssertTrue(arrows.contains { $0.sourceAddress == Address(3) && $0.targetAddress == Address(9) && $0.kind == .conditional })
        XCTAssertTrue(arrows.contains { $0.sourceAddress == Address(6) && $0.targetAddress == Address(10) && $0.kind == .unconditional })
    }

    func testDescriptorDefaults() {
        let desc = JDWPBackend.descriptor
        XCTAssertEqual(desc.id, "jdwp")
        XCTAssertEqual(desc.profile.iconSystemName, "cup.and.saucer")
        XCTAssertEqual(desc.profile.defaultTransport, .remoteTCP)
        let portField = desc.profile.fields.first { $0.id == AdapterDriverProfile.FieldKey.port }
        XCTAssertEqual(portField?.defaultValue, .int(5005))
        let caps = desc.capabilities
        XCTAssertFalse(caps.supportsHardwareBreakpoints)
        XCTAssertNil(caps.secondaryConsole)
        XCTAssertFalse(caps.supportsRegisters)
        XCTAssertFalse(caps.supportsReadMemory)
        XCTAssertTrue(caps.supportsDisassembly)
        XCTAssertTrue(caps.usesBytecodeAddressing)
        XCTAssertTrue(caps.prefersSourceFilesBrowser)
        XCTAssertTrue(caps.supportsClassPrepareEvents)
        XCTAssertEqual(caps.breakpointModel, .bytecodeLocation)
    }

    func testProtocolDescriberForRequestReplyAndEvent() {
        let req = JDWPPacket(id: 5, commandSet: 11, command: 6, payload: Data([0x01, 0x02]))
        let reqJSON = JDWPProtocolDescriber.packetJSON(packet: req, commandInfo: (11, 6))
        XCTAssertTrue(reqJSON.contains("\"ThreadReference.Frames\""))
        XCTAssertTrue(reqJSON.contains("\"type\":\"request\""))
        XCTAssertTrue(reqJSON.contains("\"01 02\""))

        let reply = JDWPPacket(id: 5, errorCode: 503, payload: Data())
        let replyJSON = JDWPProtocolDescriber.packetJSON(packet: reply, commandInfo: (11, 6))
        XCTAssertTrue(replyJSON.contains("\"type\":\"reply\""))
        XCTAssertTrue(replyJSON.contains("\"error\":503"))
        XCTAssertTrue(replyJSON.contains("\"INVALID_INDEX\""))

        var evtPayload = JDWPWriter()
        evtPayload.writeByte(2) // suspendAll
        evtPayload.writeInt32(1)
        evtPayload.writeByte(2) // BREAKPOINT
        let evt = JDWPPacket(id: 0, commandSet: 64, command: 100, payload: evtPayload.data)
        let evtJSON = JDWPProtocolDescriber.packetJSON(packet: evt, commandInfo: (64, 100))
        XCTAssertTrue(evtJSON.contains("\"type\":\"event\""))
        XCTAssertTrue(evtJSON.contains("BREAKPOINT"))
    }

    func testAllClassesPayloadParsingAndLargeListSourceInference() throws {
        var signatures: [String] = [
            "Ljava/lang/Object;",
            "[Ljava/lang/String;",
            "Ljdk/internal/misc/Unsafe;"
        ]
        for i in 0..<500 {
            signatures.append("Lcom/vendor/Lib\(i);")
        }
        signatures.append("Lcom/app/MainApp$Inner;")
        signatures.append("LQuickSort;")
        signatures.append("Lcom/app/OrderController;")

        var w = JDWPWriter()
        w.writeInt32(Int32(signatures.count))
        for (idx, sig) in signatures.enumerated() {
            w.writeByte(1) // CLASS
            w.writeID(UInt64(idx + 1), size: 8)
            w.writeString(sig)
            w.writeInt32(7) // VERIFIED | PREPARED | INITIALIZED
        }

        let entries = try JDWPBackend.parseAllClassesPayload(w.data, referenceTypeIDSize: 8)
        XCTAssertEqual(entries.count, signatures.count)

        let inferred = entries.compactMap { JDWPBackend.inferredSourcePath(fromSignature: $0.signature) }
        XCTAssertFalse(inferred.contains("java/lang/Object.java"))
        XCTAssertFalse(inferred.contains("com/app/MainApp$Inner.java"))
        XCTAssertTrue(inferred.contains("QuickSort.java"))
        XCTAssertTrue(inferred.contains("com/app/OrderController.java"))
        XCTAssertTrue(inferred.contains("com/vendor/Lib499.java"))
    }

    func testAllClassesPackagePaths4ByteIDsAndVendorInference() throws {
        let signatures = [
            "Ljava/lang/String;",
            "Lsun/misc/Unsafe;",
            "[Lcom/acme/app/OrderService;",
            "Lcom/acme/app/OrderService$Builder;",
            "Lcom/acme/app/OrderService$$Lambda$1;",
            "Lcom/acme/app/OrderService;",
            "Lorg/springframework/boot/SpringApplication;",
            "Lcom/google/common/collect/ImmutableList;",
            "LQuickSort;"
        ]

        var w = JDWPWriter()
        w.writeInt32(Int32(signatures.count))
        for (idx, sig) in signatures.enumerated() {
            w.writeByte(1)
            w.writeID(UInt64(idx + 100), size: 4)
            w.writeString(sig)
            w.writeInt32(7)
        }

        let entries = try JDWPBackend.parseAllClassesPayload(w.data, referenceTypeIDSize: 4)
        XCTAssertEqual(entries.count, signatures.count)
        XCTAssertEqual(entries[5].classID, 105)
        XCTAssertEqual(JDWPBackend.packagePath(fromSignature: "Lcom/acme/app/OrderService;"), "com/acme/app")
        XCTAssertEqual(JDWPBackend.packagePath(fromSignature: "LQuickSort;"), "")

        let inferred = entries.compactMap { JDWPBackend.inferredSourcePath(fromSignature: $0.signature) }
        XCTAssertFalse(inferred.contains("java/lang/String.java"))
        XCTAssertFalse(inferred.contains("sun/misc/Unsafe.java"))
        XCTAssertFalse(inferred.contains("com/acme/app/OrderService$Builder.java"))
        XCTAssertFalse(inferred.contains("com/acme/app/OrderService$$Lambda$1.java"))
        XCTAssertTrue(inferred.contains("com/acme/app/OrderService.java"))
        XCTAssertTrue(inferred.contains("org/springframework/boot/SpringApplication.java"))
        XCTAssertTrue(inferred.contains("com/google/common/collect/ImmutableList.java"))
        XCTAssertTrue(inferred.contains("QuickSort.java"))
    }
}
