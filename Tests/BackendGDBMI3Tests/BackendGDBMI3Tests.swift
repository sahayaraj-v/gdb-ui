import XCTest
@testable import BackendGDBMI3
import DebuggerCore

final class BackendGDBMI3Tests: XCTestCase {
    let parser = MI3Parser()

    func testParseStoppedExecAsyncRecord() {
        let wire = #"*stopped,reason="breakpoint-hit",disp="keep",bkptno="1",frame={addr="0x0000555555555153",func="main",args=[],file="/tmp/test.c",fullname="/tmp/test.c",line="2",arch="i386:x86-64"},thread-id="1",stopped-threads="all",core="1""#
        let record = parser.parseLine(wire)
        guard case .execAsync(let token, let cls, let results) = record else {
            return XCTFail("Expected execAsync record")
        }
        XCTAssertNil(token)
        XCTAssertEqual(cls, "stopped")
        XCTAssertEqual(results["reason"]?.stringValue, "breakpoint-hit")
        XCTAssertEqual(results["bkptno"]?.stringValue, "1")
        XCTAssertEqual(results["frame"]?["func"]?.stringValue, "main")
        XCTAssertEqual(results["frame"]?["addr"]?.stringValue, "0x0000555555555153")
    }

    func testParseMixedDisassemblyNamedList() {
        let wire = #"4^done,asm_insns=[src_and_asm_line={line="2",file="/tmp/test.c",fullname="/tmp/test.c",line_asm_insn=[{address="0x000055555555514b",func-name="main",offset="4",opcodes="55",inst="push   %rbp"},{address="0x000055555555514c",func-name="main",offset="5",opcodes="48 89 e5",inst="mov    %rsp,%rbp"}]}]"#
        let record = parser.parseLine(wire)
        guard case .result(let token, let cls, let results) = record else {
            return XCTFail("Expected result record")
        }
        XCTAssertEqual(token, 4)
        XCTAssertEqual(cls, "done")
        let named = results["asm_insns"]?.namedListValue
        XCTAssertEqual(named?.count, 1)
        let insns = named?.first?.1["line_asm_insn"]?.listValue
        XCTAssertEqual(insns?.count, 2)
        XCTAssertEqual(insns?.first?["opcodes"]?.stringValue, "55")
        XCTAssertEqual(insns?.last?["inst"]?.stringValue, "mov    %rsp,%rbp")
    }

    func testParseMemoryBytesAndConsoleStreamEscapes() {
        let memWire = #"7^done,memory=[{begin="0x00007fffffffe260",offset="0x0000000000000000",end="0x00007fffffffe270",contents="50e3ffffff7f0000"}]"#
        guard case .result(let tok, _, let res) = parser.parseLine(memWire) else {
            return XCTFail("Expected result")
        }
        XCTAssertEqual(tok, 7)
        XCTAssertEqual(res["memory"]?.listValue?.first?["contents"]?.stringValue, "50e3ffffff7f0000")

        let streamWire = #"~"Breakpoint 1, \"main\" ()\n""#
        guard case .consoleStream(let text) = parser.parseLine(streamWire) else {
            return XCTFail("Expected console stream")
        }
        XCTAssertEqual(text, "Breakpoint 1, \"main\" ()\n")
    }

    func testConnectionReportsMissingGDBBinary() async {
        let backend = GDBMI3Backend()
        let config = TargetConnectionConfig(
            backendID: "gdb-mi3",
            transport: .remoteTCP,
            gdbBinaryPath: "/nonexistent/path/to/gdb"
        )
        let result = await backend.testConnection(config: config)
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.checks.first?.label, "GDB Binary")
        XCTAssertEqual(result.checks.first?.passed, false)
    }

    func testParseMemoryMapFormats() {
        let infoFiles = """
        \t0x0000555555555040 - 0x000055555555516a is .text
        \t0x0000555555558000 - 0x0000555555558010 is .data in /tmp/kernel.elf
        """
        let elfRegions = GDBMI3Backend.parseInfoFilesRegions(infoFiles)
        XCTAssertEqual(elfRegions.count, 2)
        XCTAssertEqual(elfRegions[0].start, Address(0x0000555555555040))
        XCTAssertTrue(elfRegions[0].permissions.contains(.execute))
        XCTAssertTrue(elfRegions[1].permissions.contains(.write))

        let procMappings = """
              0x555555555000     0x555555556000     0x1000     0x1000  r-xp   /tmp/test
              0x7ffffffde000     0x7ffffffff000    0x21000        0x0  rw-p   [stack]
        """
        let procRegions = GDBMI3Backend.parseInfoProcMappings(procMappings)
        XCTAssertEqual(procRegions.count, 2)
        XCTAssertEqual(procRegions[0].name, "/tmp/test")
        XCTAssertTrue(procRegions[0].permissions.contains(.execute))
        XCTAssertEqual(procRegions[1].name, "[stack]")
        XCTAssertTrue(procRegions[1].permissions.contains(.write))

        let qemuMem = """
        ffff800000100000-ffff800000120000 0000000000020000 r-x
        ffff800000208000-ffff800000210000 0000000000008000 -rw
        """
        let mmuRegions = GDBMI3Backend.parseQEMUInfoMem(qemuMem)
        XCTAssertEqual(mmuRegions.count, 2)
        XCTAssertEqual(mmuRegions[0].start, Address(0xffff800000100000))
        XCTAssertTrue(mmuRegions[1].permissions.contains(.write))
    }

    func testParseHeterogeneousDisassemblyAndLargeRegisters() {
        let mixedWire = #"5^done,asm_insns=[{address="0x0000555555555040",func-name="_start",offset="0",opcodes="f3 0f 1e fa",inst="endbr64"},src_and_asm_line={line="10",file="kernel.c",fullname="/tmp/kernel.c",line_asm_insn=[{address="0x000055555555516c",func-name="main",offset="12",opcodes="be 14 00 00 00",inst="mov $0x14,%esi"}]}]"#
        guard case .result(_, "done", let res) = parser.parseLine(mixedWire),
              let named = res["asm_insns"]?.namedListValue else {
            return XCTFail("Expected mixed namedList for heterogeneous asm_insns")
        }
        XCTAssertEqual(named.count, 2)
        XCTAssertEqual(named[0].0, "")
        XCTAssertEqual(named[0].1["address"]?.stringValue, "0x0000555555555040")
        XCTAssertEqual(named[1].0, "src_and_asm_line")

        let simdReg = RegisterValue(
            number: 40,
            name: "xmm0",
            rawHex: "{v4_float = {0x0, 0x0, 0x0, 0x0}, v2_double = {0x0, 0x0}, uint128 = 0x00000000000000000000000000000000}",
            group: .simd
        )
        XCTAssertEqual(simdReg.formattedValue(), "0x00000000000000000000000000000000")
    }

    func testDriverProfileAndTypedWireTraceFormatting() {
        let profile = GDBMI3Backend.descriptor.profile
        XCTAssertEqual(profile.id, "gdb-mi3")
        XCTAssertEqual(profile.defaultTransport, .localProcess)
        XCTAssertTrue(profile.supportedTransports.contains(where: { $0.transport == .sshRemote }))

        let cfg = profile.buildConnectionConfig(transport: .sshRemote, values: [
            AdapterDriverProfile.FieldKey.sshTarget: .string("dev@buildbox"),
            AdapterDriverProfile.FieldKey.host: .string("127.0.0.1"),
            AdapterDriverProfile.FieldKey.port: .int(2345),
            AdapterDriverProfile.FieldKey.useExtendedRemote: .bool(true),
            AdapterDriverProfile.FieldKey.executableArgs: .string("--verbose --count=4"),
            AdapterDriverProfile.FieldKey.symbolTextOffset: .string("0xffff800000100000"),
            AdapterDriverProfile.FieldKey.disassemblySyntax: .string(DisassemblySyntax.att.rawValue)
        ])
        XCTAssertEqual(cfg.transport, .sshRemote)
        XCTAssertEqual(cfg.sshTarget, "dev@buildbox")
        XCTAssertEqual(cfg.port, 2345)
        XCTAssertTrue(cfg.useExtendedRemote)
        XCTAssertEqual(cfg.executableArgs, "--verbose --count=4")
        XCTAssertEqual(cfg.symbolTextOffset, Address(0xffff800000100000))
        XCTAssertEqual(cfg.disassemblySyntax, .att)

        let trace = WireTraceRecord(
            wireProtocol: .gdbMI3,
            direction: .inbound,
            summary: #"4^done,value="42""#,
            rawPayload: #"4^done,value="42""#
        )
        let spans = LogPrettyFormatter.formatWireTrace(trace, prettyPrint: true)
        XCTAssertTrue(LogPrettyFormatter.renderPlain(spans).contains("[GDB/MI3]"))
    }
}
