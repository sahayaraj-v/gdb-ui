# gdb-ui

> **Disclaimer:** This app is 100% vibecoded. Expect rough edges, experimental code, and rapid AI-assisted iteration.

A native **macOS 14+** graphical debugger frontend built with **SwiftUI + AppKit**, designed with a **source-first** workflow that drops effortlessly into a **low-level disassembly, register, and memory workspace**.

Built around a **pluggable `DebuggerBackend` architecture**:
- **`BackendGDBMI3`** — Remote & cross-target GDB over **GDB/MI3** (tuned for **QEMU / OSDev / Kernel** `aarch64` & `x86_64` ELF stubs, `gdbserver`, OpenOCD, and SSH GDB).
- **`BackendLLDB`** — Native macOS debugging via `lldb-dap` for local Apple Silicon / Intel Mach-O executables.
- **`BackendJDWP`** — Java / JVM debugging over **JDWP** TCP sockets (source stepping, breakpoints, locals/object inspection, and JVM bytecode disassembly).
- **`BackendMock`** — Built-in AArch64 & x86_64 kernel trace fixtures for instant UI ergonomics testing without launching QEMU.

## Quick Start (macOS 14+ / Xcode 15.3+)

```bash
# Open modular workspace directly in Xcode:
open Package.swift

# Or build & launch from Terminal:
swift run GDBUIApp

# Run headless unit tests (Core, MI3 Parser, JDWP, Mock Backend):
swift test
```

## Connecting to QEMU (AArch64 / x86_64 OSDev)

1. Start QEMU paused with its GDB stub:
   ```bash
   qemu-system-aarch64 -M virt -cpu cortex-a72 -kernel kernel.elf -nographic -s -S
   ```
2. In `gdb-ui`, open **Connect (`Cmd+Shift+C`)** → **GDB/MI3 Remote**, select your cross-GDB binary (e.g. `aarch64-elf-gdb`, `x86_64-elf-gdb`, or `gdb`), set `localhost:1234`, attach your `kernel.elf`, and connect.
3. Switch perspectives anytime:
   - `Cmd+1` — **Source-First**
   - `Cmd+2` — **Hybrid Source + Disassembly** (synced line ↔ instruction + jump arrows)
   - `Cmd+3` — **Low-Level / Reverse Engineering** (4-pane Disasm, Registers, Hex, Stack)
   - `Cmd+K` — **Command Palette** (jump to address/symbol, toggle modes, run QEMU `monitor` commands)

## Documentation
- [Roadmap & UI Ergonomics](docs/roadmap.md)
- [Technical Architecture & Protocol Spec](docs/architecture.md)
- [Debugger Features Research](docs/debugger_research.md)
