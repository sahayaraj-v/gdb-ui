# `gdb-ui` — UI-Backend Adapter Architecture & Protocol Specification

**Status:** Architectural Research & Design Proposal  
**Target Platform:** macOS 14+ (Sonoma+), Swift 5.10 / Swift 6 Concurrency  
**Scope:** Introducing a dedicated **`DebuggerAdapter`** layer between **`DebuggerUI`** and pluggable protocol drivers (**`BackendGDBMI3`**, **`BackendLLDB`**, **`BackendJDWP`**, **`BackendMock`**)

---

## 1. Executive Summary & Target Three-Layer Architecture

Today, `gdb-ui` uses a **two-layer** boundary (`DebuggerUI` ↔ `DebuggerBackend` in [`DebuggerCore`](../Sources/DebuggerCore/Protocol/DebuggerBackend.swift)), with [`DebugStore`](../Sources/DebuggerUI/State/DebugStore.swift) acting simultaneously as a SwiftUI `@Observable` state container and an ad-hoc orchestration controller. Across four fundamentally different debugger protocols (**GDB/MI3**, **LLDB/DAP**, **JDWP**, and **Mock**), that missing middle layer forces:
- Individual drivers to duplicate UI policy (`managedBreakpoints`, frame caches, bytecode decoding, console REPL parsing, class/source throttling), often introducing actor-reentrancy and caching bugs.
- [`DebugStore`](../Sources/DebuggerUI/State/DebugStore.swift) and SwiftUI views to leak backend-specific assumptions (`architecture == .jvm`, `memoryRegions.isEmpty`, C syntax `&expr`/`*expr` hover queries, GDB `"*0x..."` / `"file:line"` strings, QEMU monitor commands, and `[MI3 >>>]`/`[DAP >>>]`/`[JDWP >>>]` log-prefix sniffing).

Introducing a dedicated **`DebuggerAdapter`** layer establishes strict separation of concerns:

1. **`DebuggerUI` (Presentation Layer — Thin `@Observable` Bindings + AppKit Canvases)**  
   Renders normalized UI snapshots and dispatches high-level **User Intents** (`toggleSourceBreakpoint`, `selectFrame`, `evaluateHover`, `inspectMemory`). Zero knowledge of GDB/MI3 tokens, DAP `variablesReference` integers, JDWP bytecode indices (BCIs), or target language pointer syntax.
2. **`DebuggerAdapter` (New Orchestration, Normalization & UI-Contract Layer)**  
   Defines the **UI Contract** (push snapshots/deltas, typed events, separated wire telemetry, and semantic intents) and owns cross-backend orchestration: monotonic **stop epochs**, coalesced 2-tier hydration, unified `CodeLocation` identity, `BreakpointCoordinator`, `VariableManager`, `DisassemblyEnricher`, `SourceResolver`, `MemoryCache`, and `DynamicCapabilities`.
3. **Backend Drivers (`BackendGDBMI3`, `BackendLLDB`, `BackendJDWP`, `BackendMock`)**  
   Slim protocol translators implementing a low-level **`DebuggerDriver`** SPI (Service Provider Interface) that bridges the Adapter to raw GDB/MI3, LLDB/DAP, JDWP TCP packets, or in-memory Mock fixtures.

```mermaid
flowchart TB
    subgraph AppRoot["GDBUI (Composition Root)"]
        Entry["GDBUIApp / LaunchArguments\nRegisters drivers · Mounts MainWindowView"]
    end

    subgraph UI["DebuggerUI (Pure Presentation Layer)"]
        Store["DebugViewModel (@Observable @MainActor)\nThin binding to Adapter UI Contract"]
        Shell["SwiftUI Shell\nMainWindow · Toolbar · ConnectionView · CommandPalette"]
        Panels["Inspector Panels\nRegisters · Variables · CallStack · Stack · Breakpoints · Console · Footer"]
        Canvases["AppKit Virtualized Canvases\nSourceCanvasView · DisassemblyCanvasView · HexGridView"]
    end

    subgraph Adapter["DebuggerAdapter (New Bridge & UI Contract Owner)"]
        UICon["Adapter UI Contract\nAdapterSession · UISnapshot/UIPatch · UserIntent · UIEvent"]
        StateMachine["Stop-Epoch State Machine\nCoalesced Hydration · Anti-Flicker · Cancellation"]
        BPCoord["BreakpointCoordinator\nUnified IDs · Pending Queue · Client Conditions"]
        VarMgr["VariableManager & Diffing\nScope Cursor · Expand Tree Retention · Watch Cleanup"]
        DisEnrich["Disassembly & Reg Enricher\nCodeLocation · JVM Bytecode Decode · BranchAnalyzer · Docs"]
        SrcRes["SourceResolver\nSearch Roots · Path Map · AllClasses · Virtual Source"]
        MemMgr["MemoryCache & Inspector\nPage Cache · Diffs · LE/BE Value Decoder"]
        Telemetry["Telemetry & Console Pipeline\nTyped WireTrace · ActivityStatus · Filtered Console"]
    end

    subgraph DriverSPI["DebuggerCore / Driver SPI"]
        Proto["DebuggerDriver (Actor SPI)\nDriverCapabilities · DriverEvent · Raw Models"]
    end

    subgraph Drivers["Thin Backend Drivers"]
        MI3["BackendGDBMI3\nMI3 Parser + Pipe/SSH"]
        LLDB["BackendLLDB\nDAP Framing + CLI Fallbacks"]
        JDWP["BackendJDWP\nJDWP Wire + Packet Dispatch"]
        Mock["BackendMock\nDeterministic Kernel Fixtures"]
    end

    Entry --> UI
    Entry --> Adapter
    Entry --> Drivers
    UI <-->|"Intents up / UIState + Deltas down"| UICon
    UICon --> StateMachine
    StateMachine --> BPCoord
    StateMachine --> VarMgr
    StateMachine --> DisEnrich
    StateMachine --> SrcRes
    StateMachine --> MemMgr
    Adapter --> Telemetry
    Adapter -->|"Atomic Driver RPCs"| Proto
    Proto -.->|"Raw DriverEvents & WireTrace"| Adapter
    MI3 -.->|"conforms to"| Proto
    LLDB -.->|"conforms to"| Proto
    JDWP -.->|"conforms to"| Proto
    Mock -.->|"conforms to"| Proto
```

---

## 2. Research Findings: Impedance Gaps in the Current Codebase

A full audit across `Sources/DebuggerCore/`, `Sources/DebuggerUI/`, and all four `Sources/Backend*/` modules surfaced concrete architectural gaps that justify inserting the Adapter:

| Area | Current Behavior in Codebase | Root Problem Caused by Missing Adapter |
| :--- | :--- | :--- |
| **Stop Hydration & Cancellation** | [`DebugStore.refreshAll`](../Sources/DebuggerUI/State/DebugStore.swift#L1026-L1187) runs ~9 sequential `await backend.*` RPCs. [`handleEvent(.stopped)`](../Sources/DebuggerUI/State/DebugStore.swift#L1644-L1662) spawns an unstructured `Task` while [`connect`](../Sources/DebuggerUI/State/DebugStore.swift#L546) awaits `refreshAll` directly. | Overlapping refreshes on startup or rapid stepping; [`selectFrame`](../Sources/DebuggerUI/State/DebugStore.swift#L743-L770) marks `registersStale = true` without refreshing registers; [`refreshDisassembly`](../Sources/DebuggerUI/State/DebugStore.swift#L1263-L1331) has no cancellation token and overwrites `disassemblyItems` twice. |
| **Full-Refresh Heuristic (`memoryRegions.isEmpty`)** | `DebugStore` triggers `forceFull` whenever `memoryRegions.isEmpty` (`L1659`) and re-queries source files when `availableSourceFiles.isEmpty` or `architecture == .jvm && availableSourceFiles.count <= openSourceTabs.count` (`L1115`). | Because JDWP returns `[]` for `fetchMemoryRegions`, **every** JVM stop forces `forceFull = true` (including `AllClasses` queries). UI state leaks JVM lifecycle heuristics directly into `DebugStore`. |
| **Address vs. JVM Bytecode Index (BCI)** | [`Address`](../Sources/DebuggerCore/Models/Address.swift#L4-L43) models a flat 64-bit pointer, yet [`JDWPBackend`](../Sources/BackendJDWP/JDWPBackend.swift#L758) and [`JVMBytecodeDecoder`](../Sources/BackendJDWP/JVMBytecodeDecoder.swift#L42) store 0-based method-local BCIs inside `Address`. | Multiple Java methods collide at `0x0`, breaking [`DisassemblyInstruction.id`](../Sources/DebuggerCore/Models/DisassemblyModels.swift#L4), [`NavigationHistory`](../Sources/DebuggerCore/Engine/DiffEngine.swift#L68-L104), and breakpoint address sets (`Set(store.breakpoints.compactMap(\.address))` in [`MainWindowView`](../Sources/DebuggerUI/Shell/MainWindowView.swift#L804)). |
| **Driver Reentrancy & Breakpoint Divergence** | GDB uses imperative IDs (`-bkptno`); LLDB DAP uses declarative replace-all buckets (`setBreakpoints`, `setFunctionBreakpoints`, `setInstructionBreakpoints`); JDWP uses `LocationOnly` + `CLASS_PREPARE` + client-side conditions; Mock emits `.breakpointsChanged` while GDB/LLDB do not. | Both [`LLDBBackend`](../Sources/BackendLLDB/LLDBBackend.swift#L937-L1041) and [`JDWPBackend`](../Sources/BackendJDWP/JDWPBackend.swift#L520-L538) capture array indices into `managedBreakpoints` across `await` suspension points, risking index corruption on concurrent edits. `DebugStore` must re-poll `listBreakpoints()` after mutations. |
| **Variable Lifecycles & Broken Nested Diffs** | GDB mixes `"local:\(frameIndex):\(name)"` strings with `-var-create` handles; LLDB uses stop-ephemeral `variablesReference` ints; JDWP uses `"obj:<id>"`/`"arr:<id>"`. [`DebugStore.removeWatch`](../Sources/DebuggerUI/State/DebugStore.swift#L853-L855) has no backend teardown API. | Expanded local subtrees are wiped on every step; [`DiffEngine.changedVariables`](../Sources/DebuggerCore/Engine/DiffEngine.swift#L37-L64) keys children by `"parent.child"` while [`LocalsAndWatchesPanel`](../Sources/DebuggerUI/Panels/InspectorPanels.swift#L282) checks `node.name` (`"child"`), so nested changes never highlight. Deleted watches leak MI varobjs in GDB. |
| **Hardcoded Syntax, IDs & Commands in UI/Core** | [`BackendDescriptor.init`](../Sources/DebuggerCore/Protocol/DebuggerBackend.swift#L136-L185) & [`SessionInfo.init`](../Sources/DebuggerCore/Models/TargetConfig.swift#L205-L222) switch on `"mock"`, `"lldb-dap"`, `"jdwp"`, `"gdb-mi3"`. `MainWindowView` / `InspectorPanels` embed `(add-symbol-file)`, `(-data-write-memory-bytes)`, `QEMU Monitor`, `info mem`, `system_reset`, and `DebugStore.evaluateHover` builds `"&(\(expr))"` and `"*(\(expr))"`. | Adding a new debugger (e.g., `rr`, OpenOCD, Go `delve`, `debugpy`) requires editing `DebuggerCore` and `DebuggerUI` instead of registering a driver descriptor. Hover crashes/errors on non-C targets unless `architecture != .jvm` guards it. |
| **Inconsistent Scoping Rules** | `fetchStackFrames`/`fetchRegisters`/`fetchLocals` take `threadID`, while `evaluateExpression`/`createWatch`/`disassemble`/`step*` do not. GDB forbids `--frame` without `--thread`. | [`GDBMI3Backend.evaluateExpression`](../Sources/BackendGDBMI3/GDBMI3Backend.swift#L743-L761) mutates global frame selection; `expandVariable("local:...")` hardcodes `frameIndex: 0` (`L713`); [`JDWPBackend.disassemble`](../Sources/BackendJDWP/JDWPBackend.swift#L825) fails if `fetchStackFrames` has not populated `cachedFrames`. |
| **Console Stream Pollution & Log Sniffing** | [`MI3Transport`](../Sources/BackendGDBMI3/MI3Transport.swift) emits `~` output even when `captureConsole: true`; drivers emit `"[MI3 >>>]"`, `"[DAP >>>]"`, `"[JDWP >>>]"` into the text log stream. | Internal polling commands (`info proc mappings`, `monitor info mem`, `xp`, `list`) leak into the user Console. [`DebugStore.appendConsole`](../Sources/DebuggerUI/State/DebugStore.swift#L1680-L1687) parses string prefixes to blink TX/RX LEDs. |
| **Static & Unchecked Capabilities** | `BackendCapabilities` is `nonisolated` static, yet LLDB learns `supportsWriteMemoryRequest` dynamically on `initialize` (crashing Xcode `lldb-dap` if raw `writeMemory` is called). Five capability flags (`.mixedDisassembly`, `.registerWrite`, `.rawConsole`, `.addressBreakpoints`, `.reverseExecution`) are unchecked by UI. | UI exposes editable register popovers, Mixed toggles, or Hex actions for backends that reject or silently ignore them (`JDWPBackend.readMemory` returns empty `Data()` instead of failing; `LLDBBackend.setArchitecture` is a silent local mutation). |

---

## 3. Adapter → UI Contract (`DebuggerAdapter` ↔ `DebuggerUI`)

The Adapter exposes **one bidirectional contract** to `DebuggerUI`:
1. **Control Interface (`DebugAdapterClient`)**: Commands / user intents sent from UI to Adapter (returning updated state or streaming asynchronously).
2. **State & Stream Output (`AdapterOutput`)**: Pre-normalized, **stop-epoch-stamped** UI state snapshots, surgical patch updates, transient error/notification banners, and separated telemetry/console items.

### 3.1 Behavioral Contract (Swift Protocol Shape)

`DebuggerUI` binds to an `@Observable @MainActor` UI state mirror fed by the `DebuggerAdapter` actor, so SwiftUI views and AppKit canvases only observe the exact slice they render without launching ad-hoc `Task` waterfalls:

```swift
public protocol DebugAdapterClient: Actor {
    /// Discovery & connection metadata for ConnectionView (replaces hardcoded switch statements)
    nonisolated var availableProfiles: [AdapterDriverProfile] { get }
    func testConnection(profileID: String, fields: [String: ConfigFieldValue]) async -> ConnectionTestResult

    /// Lifecycle
    func connect(profileID: String, fields: [String: ConfigFieldValue]) async throws -> UIInitialSession
    func disconnect(killTarget: Bool) async

    /// Stream of immutable epoch-stamped UI updates + separated wire telemetry
    nonisolated var uiUpdates: AsyncStream<UIAdapterEnvelope> { get }

    /// Dispatch high-level user intent (Adapter routes to Driver & updates/emits resulting UI state)
    func dispatch(_ intent: UIUserIntent) async
}
```

### 3.2 Canonical Message Envelope & Wire/Snapshot Format (JSON Schema)

Whether hosted **in-process** (Swift structs implementing `Codable, Sendable`) or **out-of-process** (IPC / XPC / WebSocket headless adapter daemon), every message from Adapter to UI uses a single versioned envelope carrying a monotonic sequence number (`seq`) and causal **`stopEpoch`** so stale async updates from cancelled stops are discarded deterministically:

```json
{
  "schemaVersion": "1.0",
  "sessionID": "7c9b4d12-3f10-4b22-a6b1-901a7e2c1104",
  "seq": 148,
  "stopEpoch": 12,
  "timestamp": "2026-12-04T17:46:47.120Z",
  "kind": "ui.snapshot",
  "payload": { }
}
```

| `kind` | Frequency | Purpose & Target UI Surface |
| :--- | :--- | :--- |
| `ui.session.ready` | On connect / capability change | Delivers `SessionDescriptor`, dynamic `SessionCapabilities`, toolbar custom actions, supported perspectives/tabs, and source path policy. |
| `ui.status.changed` | On run/pause/exit/error | Updates toolbar state badge, run/pause/step button enablement, and crash/exception alert banners (with anti-flicker debounce support). |
| `ui.snapshot` | On stop / thread switch / full resync | Delivers coherent atomic Tier-1 (or full) state for an exact `stopEpoch` (active `CodeLocation`, source, disassembly + arrows + docs, registers + decoded flags, threads, frames, variables, breakpoints, memory). |
| `ui.patch` | Tier-2 completion / frame switch / var expansion / scroll | Surgical delta keyed by `stopEpoch` updating only changed sections (`variables`, `memoryWindow`, `stackSlice`, `disassembly`, `sourceFiles`, `breakpoints`) so UI state never flickers or clears expanded nodes. |
| `ui.hover.result` | On source/operand hover | Returns `HoverInspectionPayload` correlated by `requestID` and `stopEpoch`. |
| `ui.console.batch` | Batched (~50ms / 24 items) | Delivers pre-styled `ConsoleEntry` rows (`debugger`, `target`, `customAction`, `diagnostic`) — **excluding** internal adapter RPC echoes. |
| `ui.telemetry.wire` | Real-time edge pulse & wire pane | Typed `WireTraceEvent` driving toolbar `TX`/`RX` indicators and raw protocol inspector panes without prefix matching. |
| `ui.activity` | Start/end of async adapter ops | Drives toolbar spinner (`activeLabel`, `progress`, `completedFlash`) and popover loading indicators (`isRefreshingSourceFiles`). |
| `ui.error` | Recoverable operational failures | Surfaces typed `UIErrorNotice` (`severity`, `scope`, `title`, `detail`, `suggestedAction`) directly in the relevant panel/banner instead of hiding errors in log text. |

### 3.3 Dynamic Driver Profile & Connection Schema (Replaces Fixed `ConnectionFormKind`)

Instead of [`ConnectionView.swift`](../Sources/DebuggerUI/Shell/ConnectionView.swift#L240-L382) switching on 4 hardcoded `.mockFixture` / `.jdwpRemote` / `.lldbLocal` / `.gdbRemote` enum cases, each driver registers a **declarative `AdapterDriverProfile`** via the Adapter:

```json
{
  "id": "jdwp",
  "displayName": "Java (JDWP)",
  "subtitle": "Attach to any JVM via JDWP TCP socket",
  "iconSystemName": "cup.and.saucer",
  "defaultPerspective": "sourceFirst",
  "defaultBottomTab": "console",
  "fields": [
    { "key": "host", "label": "JVM Host", "kind": "text", "defaultValue": "127.0.0.1", "monospace": true },
    { "key": "port", "label": "JDWP Port", "kind": "port", "defaultValue": 5005 },
    { "key": "workingDirectory", "label": "Java Source Root", "kind": "directoryPicker", "optional": true }
  ],
  "helpBanner": "Start target JVM with: java -agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=*:5005 Main"
}
```

`FieldKind` supports: `text`, `port`, `filePicker`, `executablePicker`, `directoryPicker`, `boolean`, `enumPicker(options)`, `hexAddress`, `conditionalGroup(whenKey:equals:, fields:)`, and `detectedBinaryPicker(candidates)` (moving `GDBPathDetector` / `LLDBPathDetector` discovery cleanly into driver registration / adapter helpers).

### 3.4 Required Data Format per UI Component

Below is the canonical data model & JSON payload structure required to populate **every UI panel, popover, toolbar, and AppKit canvas** without UI-side heuristics.

#### A. Unified `CodeLocation` & Dynamic Capabilities
Eliminates overloaded flat `Address` collisions on JVM bytecode indices (`bci`):

```json
{
  "codeLocation": {
    "kind": "virtualAddress",
    "address": "0xffff800000102420",
    "space": "virtual",
    "displayAddress": "ffff800000102420",
    "functionName": "mmu_map_range",
    "functionOffset": 32
  }
}
```
For JVM or stack-based VM runtimes:
```json
{
  "codeLocation": {
    "kind": "bytecodeOffset",
    "scopeID": "com.acme.app.DemoMain.onReady:(I)I",
    "bci": 14,
    "displayAddress": "000e",
    "functionName": "DemoMain.onReady",
    "functionOffset": 14
  }
}
```

And **`SessionCapabilities`** replaces static flags + hardcoded backend ID switches:
```json
{
  "sessionCapabilities": {
    "supportedPerspectives": ["sourceFirst", "hybrid", "reversing"],
    "supportedBottomTabs": ["hex", "stack", "console", "breakpoints", "memoryMap"],
    "supportedBreakpointKinds": ["software", "hardware", "watchWrite", "watchRead", "watchAccess", "logpoint"],
    "supportedDisassemblyModes": ["disassembly", "mixed"],
    "supportedDisassemblySyntaxes": ["intel", "att"],
    "supportedMemorySpaces": ["virtual", "physical"],
    "canReadRegisters": true,
    "canWriteRegisters": true,
    "canToggleFlagBits": true,
    "canReadMemory": true,
    "canWriteMemory": true,
    "canSetProgramCounter": true,
    "canAddressBreakpoint": true,
    "canRelocateSymbols": true,
    "canSwitchArchitecture": true,
    "selectableArchitectures": ["aarch64", "x86_64", "x86_32", "x86_16", "riscv64", "arm32"],
    "supportsRawConsole": true,
    "consolePrompt": "(gdb)",
    "consoleTitle": "GDB Console",
    "customToolActions": [
      { "id": "qemu.monitor.info_mem", "title": "QEMU Monitor: info mem", "subtitle": "Dump live MMU page tables", "group": "monitor" },
      { "id": "qemu.monitor.reset", "title": "QEMU Monitor: system_reset", "subtitle": "Reset virtual machine", "group": "monitor" }
    ],
    "secondaryConsole": {
      "id": "monitor",
      "title": "QEMU Monitor",
      "prompt": "(qemu)",
      "placeholder": "Enter QEMU monitor command…",
      "quickButtons": [
        { "id": "qemu.monitor.info_mem", "label": "info mem", "command": "info mem" },
        { "id": "qemu.monitor.info_regs", "label": "info registers", "command": "info registers" },
        { "id": "qemu.monitor.reset", "label": "system_reset", "command": "system_reset" }
      ]
    }
  }
}
```
Notice how `SecondaryConsoleConfig` and `CustomToolActionDescriptor` remove every hardcoded `"QEMU Monitor"`, `"(qemu)"`, `"system_reset"`, `"info mem"`, `"(add-symbol-file)"`, and `"(-data-write-memory-bytes)"` string from `DebuggerUI`.

---

#### B. Session Status, Navigation & Activity (`MainWindowView` Toolbar & Status Pill)

```json
{
  "status": {
    "state": "paused",
    "targetTitle": "kernel.elf (127.0.0.1:1234)",
    "architecture": {
      "id": "aarch64",
      "displayName": "AArch64",
      "hexAddressWidth": 16,
      "pointerWidthBytes": 8,
      "pcRegisterName": "pc",
      "spRegisterName": "sp"
    },
    "stop": {
      "reason": "breakpointHit",
      "badgeLabel": "Breakpoint",
      "severity": "warning",
      "threadID": "1",
      "breakpointID": "bp-1",
      "signalName": null,
      "signalMeaning": null,
      "location": { "kind": "virtualAddress", "address": "0xffff800000102420", "displayAddress": "ffff800000102420" }
    },
    "controls": {
      "canContinue": true,
      "canRestart": false,
      "canPause": false,
      "canStop": true,
      "canStepSource": true,
      "canStepInstruction": true,
      "canStepOut": true,
      "stepInstructionUnitLabel": "machine instruction"
    },
    "navigation": {
      "canGoBack": true,
      "canGoForward": false
    }
  }
}
```
- **When `reason == "signalReceived"`**, `severity` is `"error"` and `badgeLabel` formats `"\(signalName) (\(signalMeaning))"`.
- **When `architecture == "jvm"`**, the Adapter provides `"stepInstructionUnitLabel": "bytecode instruction"` so [`CommandPaletteOverlay`](../Sources/DebuggerUI/Shell/MainWindowView.swift#L1010) never needs `architecture == .jvm`.

---

#### C. Source Pane, Files Browser, Inline Annotations & Hover (`SourceCanvasView` & `SourceFilesBrowserPopover`)

The Adapter resolves local disks paths, search roots, Java/Kotlin sub-roots (`src/main/java`, etc.), `AllClasses` caches, and `fetchVirtualSource` centrally, delivering ready-to-render tabs and catalog entries:

```json
{
  "source": {
    "activeTabID": "src:/proj/src/com/acme/app/DemoMain.java",
    "pcLocation": { "tabID": "src:/proj/src/com/acme/app/DemoMain.java", "line": 42 },
    "highlightedLine": 42,
    "missingSourceBanner": null,
    "tabs": [
      {
        "tabID": "src:/proj/src/com/acme/app/DemoMain.java",
        "displayName": "DemoMain.java",
        "fullPath": "/proj/src/com/acme/app/DemoMain.java",
        "origin": "localFile",
        "language": "java",
        "hasBreakpoint": true,
        "breakpointLines": [42, 58],
        "inlineAnnotations": {
          "42": "sum = 595, count = 35"
        },
        "lines": [ "package com.acme.app;", "..." ]
      }
    ],
    "browser": {
      "isRefreshing": false,
      "errorMessage": null,
      "emptyStateHint": null,
      "searchRoots": ["/proj/src"],
      "files": [
        {
          "id": "src:/proj/src/com/acme/app/DemoMain.java",
          "displayName": "DemoMain.java",
          "displayPath": "/proj/src/com/acme/app/DemoMain.java",
          "origin": "localFile",
          "isOpen": true,
          "groupLabel": "com.acme.app"
        },
        {
          "id": "rel:com/vendor/lib/VendorLib.java",
          "displayName": "VendorLib.java",
          "displayPath": "com/vendor/lib/VendorLib.java",
          "origin": "inferredPackagePath",
          "isOpen": false,
          "groupLabel": "com.vendor.lib"
        }
      ]
    }
  }
}
```
- **Hover DataTip Response (`ui.hover.result`)**:
  The Adapter determines the language-valid expression (or accepts the token/range from `SourceHoverExpression`), evaluates it, and *only when supported by target language & capabilities* (`canDereferencePointers`) queries `&expr` and `*expr` behind the Adapter boundary:
  ```json
  {
    "requestID": "hover-91",
    "stopEpoch": 12,
    "expression": "ctx->hdr",
    "value": "0xffff800000208000",
    "typeName": "Header *",
    "address": "0xffff8000001f0fe0",
    "dereferencedValue": "{ len = 42, flags = 0x4 }"
  }
  ```

---

#### D. Disassembly Pane (`DisassemblyCanvasView` & `DisassemblyPane` Header)

The Adapter handles alignment (`& ~3` on RISC vs x86), mixed mode line headers, JVM bytecode decoding, target context prefetching (missing branch targets), `BranchAnalyzer` lane allocation, and `InstructionDocumentationProvider` lookups:

```json
{
  "disassembly": {
    "scopeKey": "0xffff800000102400..0xffff8000001025c0",
    "activeFunctionName": "mmu_map_range",
    "mode": "mixedSourceAndAssembly",
    "syntax": "intel",
    "includeRelatedContext": true,
    "activeLocation": { "kind": "virtualAddress", "address": "0xffff800000102420" },
    "selectedLocation": { "kind": "virtualAddress", "address": "0xffff800000102420" },
    "highlightedSourceLine": 88,
    "highlightedToken": "x1",
    "breakpointLocations": [
      { "kind": "virtualAddress", "address": "0xffff800000102420" }
    ],
    "rows": [
      {
        "rowID": "src:kernel/mmu.c:88",
        "kind": "sourceHeader",
        "file": "kernel/mmu.c",
        "line": 88,
        "sourceText": "if (n > limit) {"
      },
      {
        "rowID": "ins:0xffff800000102420",
        "kind": "instruction",
        "codeLocation": { "kind": "virtualAddress", "address": "0xffff800000102420", "displayAddress": "ffff800000102420" },
        "opcodes": "eb02003f",
        "mnemonic": "cmp",
        "operands": "x1, x2",
        "operandTokens": [
          { "text": "x1", "kind": "register", "canonicalRegister": "x1" },
          { "text": ", ", "kind": "punctuation" },
          { "text": "x2", "kind": "register", "canonicalRegister": "x2" }
        ],
        "functionName": "mmu_map_range",
        "functionOffset": 32,
        "sourceFile": "kernel/mmu.c",
        "sourceLine": 88,
        "documentation": {
          "mnemonic": "CMP",
          "syntax": "cmp Xn, Xm|#imm",
          "summary": "Compare operands (computes Xn - op, sets NZCV flags)",
          "details": "Alias for SUBS XZR, Xn, op."
        },
        "branchEvaluation": "unknown",
        "comment": null
      }
    ],
    "branchArrows": [
      {
        "id": "0xffff800000102424->0xffff800000102410",
        "sourceRow": 3,
        "targetRow": 0,
        "sourceLocation": { "kind": "virtualAddress", "address": "0xffff800000102424" },
        "targetLocation": { "kind": "virtualAddress", "address": "0xffff800000102410" },
        "lane": 0,
        "kind": "conditional",
        "isBackward": true,
        "evaluation": "taken"
      }
    ]
  }
}
```
Notice:
- Because each operand token can carry `canonicalRegister` (e.g. `w0 -> x0`, `fp -> x29`, `lr -> x30`, `eax -> rax`), `DisassemblyCanvasView` no longer hardcodes register alias tables locally.
- Because `rowID` uses normalized `CodeLocation`, two JVM methods both starting at bytecode index `0x0` use distinct `scopeID`s (`DemoMain.main` vs `DemoMain.onReady`) and never collide!

---

#### E. Registers & Decoded Flags (`RegistersPanel`)

```json
{
  "registers": {
    "scopeThreadID": "1",
    "scopeFrameIndex": 0,
    "flagBar": {
      "registerName": "cpsr",
      "rawHex": "0x800003c5",
      "badge": "EL1h",
      "isWritable": true,
      "bits": [
        { "name": "N", "bitIndex": 31, "isSet": true, "description": "Negative Condition" },
        { "name": "Z", "bitIndex": 30, "isSet": false, "description": "Zero Condition" }
      ]
    },
    "items": [
      {
        "id": "x0",
        "name": "x0",
        "rawHex": "0x0000000040100000",
        "formattedValue": "0x0000000040100000",
        "numericValue": 1074790400,
        "group": "general",
        "annotation": null,
        "isChanged": true,
        "isWritable": true,
        "followableAddress": "0x40100000"
      },
      {
        "id": "x29",
        "name": "x29",
        "rawHex": "0xffff8000001f0fc0",
        "formattedValue": "0xffff8000001f0fc0",
        "numericValue": 18446603336223231936,
        "group": "general",
        "annotation": "FP",
        "isChanged": false,
        "isWritable": true,
        "followableAddress": "0xffff8000001f0fc0"
      }
    ]
  }
}
```
Notice how `isChanged` is computed by the Adapter **only across consecutive stops on the same `(threadID, frameIndex)`**, eliminating false diff highlights when switching threads or panes.

---

#### F. Threads, Call Stack & Dynamic Stack (`CallStackAndCoresPanel`, `StackViewPanel`)

```json
{
  "execution": {
    "currentThreadID": "1",
    "selectedFrameIndex": 0,
    "threads": [
      {
        "id": "1",
        "name": "CPU 0 (BSP)",
        "targetID": "Thread 1 (CPU#0)",
        "state": "stopped",
        "core": "0",
        "pcDisplay": "0xffff800000102420",
        "functionName": "mmu_map_range",
        "isCurrent": true
      }
    ],
    "frames": [
      {
        "level": 0,
        "frameKey": "t1:f0",
        "functionName": "mmu_map_range",
        "codeLocation": { "kind": "virtualAddress", "address": "0xffff800000102420", "displayAddress": "ffff800000102420" },
        "sourceDisplay": "mmu.c:88",
        "sourceTabID": "src:/proj/kernel/mmu.c",
        "sourceLine": 88
      }
    ],
    "totalFrames": 3,
    "hasMoreFrames": false,
    "stackDump": {
      "spRegisterLabel": "SP",
      "spAddress": "0xffff8000001f0f80",
      "pointerWidthBytes": 8,
      "slots": [
        {
          "index": 0,
          "offsetLabel": "SP→",
          "slotAddress": "0xffff8000001f0f80",
          "valueHex": "0x0000000040100000",
          "rawValue": 1074790400,
          "annotation": null,
          "followableAddress": "0x40100000"
        }
      ]
    }
  }
}
```
Notice `StackViewPanel` previously relied on `registers` already containing `"sp"`/`"rsp"`. In the Adapter, `stackDump` is hydrated cleanly from the driver's frame/register SP regardless of whether `RegistersPanel` is visible (`sourceFirst` vs `hybrid` vs `reversing`)!

---

#### G. Locals, Watches & Expression Evaluator (`LocalsAndWatchesPanel`)

```json
{
  "variables": {
    "scopeThreadID": "1",
    "scopeFrameIndex": 0,
    "locals": [
      {
        "id": "t1:f0:local:l3_table",
        "name": "l3_table",
        "expression": "l3_table",
        "typeName": "uint64_t *",
        "value": "0xffff800000208000",
        "isExpandable": true,
        "childCount": 4,
        "isExpanded": true,
        "isChanged": false,
        "children": [
          {
            "id": "t1:f0:local:l3_table.[1]",
            "name": "[1]",
            "expression": "l3_table[1]",
            "typeName": "uint64_t",
            "value": "0x40101403",
            "isExpandable": false,
            "childCount": 0,
            "isExpanded": false,
            "isChanged": true,
            "children": null
          }
        ]
      }
    ],
    "watches": [
      {
        "id": "watch:1",
        "name": "page_count * 4096",
        "expression": "page_count * 4096",
        "typeName": "uint64_t",
        "value": "16384",
        "isExpandable": false,
        "childCount": 0,
        "isExpanded": false,
        "isChanged": false,
        "children": null
      }
    ]
  }
}
```
Key fixes over current `DebugStore`:
- `isChanged` lives **directly on each node** (matched by `node.id` in the Adapter), so nested children highlight accurately and never collide between `locals` and `watches`.
- The Adapter preserves `isExpanded` across steps and re-expands visible nodes automatically.
- `UIUserIntent.removeWatch(id)` instructs the Adapter to release any underlying MI `-var-delete` / handle in the driver!

---

#### H. Breakpoints & Watchpoints (`BreakpointsPanel`)

```json
{
  "breakpoints": [
    {
      "id": "bp-1",
      "kind": "software",
      "resolutionState": "resolved",
      "enabled": true,
      "displayLabel": "DemoMain.java:8",
      "codeLocation": { "kind": "bytecodeOffset", "scopeID": "com.acme.app.DemoMain.onReady:(I)I", "bci": 0, "displayAddress": "0000" },
      "sourceTabID": "src:/proj/src/com/acme/app/DemoMain.java",
      "sourceLine": 8,
      "condition": "total > 10",
      "logMessage": null,
      "hitCount": 1
    },
    {
      "id": "bp-2",
      "kind": "software",
      "resolutionState": "pending",
      "enabled": true,
      "displayLabel": "LazyWorker.java:24",
      "codeLocation": null,
      "sourceTabID": null,
      "sourceLine": 24,
      "condition": null,
      "logMessage": null,
      "hitCount": 0
    }
  ]
}
```

---

#### I. Hex Memory Window, Memory Map & Value Inspector Footer (`HexGridView`, `MemoryMapPanel`, `ValueInspectorFooter`)

```json
{
  "memory": {
    "activeWindow": {
      "baseAddress": "0xffff800000208000",
      "space": "virtual",
      "lockExpression": "x1",
      "addressWidth": 16,
      "byteCount": 256,
      "bytesBase64": "AAAAAP...",
      "unreadableOffsets": [],
      "changedOffsets": [8, 9, 10, 11],
      "errorMessage": null
    },
    "regions": [
      {
        "id": "0xffff800000100000-0xffff800000120000-.text",
        "startAddress": "0xffff800000100000",
        "endAddress": "0xffff800000120000",
        "permissionsBadge": "R-X",
        "canExecute": true,
        "canWrite": false,
        "name": ".text",
        "physicalBase": "0x40100000"
      }
    ]
  },
  "valueInspector": {
    "label": "x0",
    "hex": "0x40100000",
    "u64": "1074790400",
    "i64": "1074790400",
    "f32": "0.0",
    "f64": "5.310170147e-315",
    "bin16": "0000000000000000",
    "ascii": "....",
    "activePCDisplay": "0xffff800000102420",
    "architectureLabel": "AArch64"
  }
}
```

---

#### J. Separated Console & Wire Telemetry (`ConsolePanel` & Toolbar TX/RX)

Wire traffic is **physically separated** from user console output so `DebugStore`/`ConsolePanel` never scans strings for `[MI3 >>>]` prefixes:

```json
{
  "consoleEntry": {
    "id": "c-902",
    "timestamp": "2026-12-04T17:46:47.120Z",
    "stream": "target",
    "prettySpans": [
      { "text": "17:46:47.120 ", "kind": "timestamp" },
      { "text": "[OUT] ", "kind": "badgeTarget" },
      { "text": "Total: 595", "kind": "string" }
    ],
    "compactSpans": [
      { "text": "17:46:47.120 ", "kind": "timestamp" },
      { "text": "[OUT] ", "kind": "badgeTarget" },
      { "text": "Total: 595", "kind": "string" }
    ]
  },
  "wireTelemetry": {
    "protocol": "jdwp",
    "direction": "in",
    "summary": "VirtualMachine.AllClasses (1,3) OK [21279B]",
    "prettySpans": [],
    "compactSpans": []
  }
}
```
Notice `wireTelemetry.direction` (`"out"` / `"in"` / `"error"`) drives the toolbar `TX`/`RX` indicators cleanly, while `ConsolePanel`'s `"Wire / Logs"` filter subscribes to `wireTelemetry` + diagnostic entries, completely isolated from `debugger` CLI and `target` stdout!

---

#### K. High-Level UI Intents (`UIUserIntent`)

Instead of calling 37 scattered RPCs, `DebuggerUI` sends declarative intents to `DebugAdapterClient.dispatch(_:)`:

| Category | `UIUserIntent` Cases |
| :--- | :--- |
| **Execution** | `.continueOrRestart`, `.interrupt`, `.stepOver(StepGranularity)`, `.stepInto(StepGranularity)`, `.stepOut`, `.runToLocation(CodeLocation)`, `.setProgramCounter(CodeLocation)` |
| **Targets & View Policy** | `.setArchitecture(TargetArchitecture)`, `.setDisassemblyMode(DisassemblyMode)`, `.setDisassemblySyntax(DisassemblySyntax)`, `.setVisibleContext(perspective: WorkspacePerspective, bottomTab: BottomDrawerTab, includeRelatedDisasm: Bool)`, `.loadSymbols(path: String, textOffset: UInt64?)` |
| **Navigation** | `.navigateBack`, `.navigateForward`, `.followInDisassembly(CodeLocation)`, `.selectDisassemblyRow(CodeLocation)`, `.selectSourceLine(tabID: String, line: Int)`, `.highlightToken(String?)` |
| **Threads & Frames** | `.selectThread(id: String)`, `.selectFrame(level: Int)` |
| **Source Files** | `.refreshSourceFiles`, `.openSourceFile(idOrPath: String, line: Int?)`, `.selectSourceTab(tabID: String)`, `.closeSourceTab(tabID: String)`, `.addSourceSearchRoot(String)`, `.evaluateHover(requestID: String, tabID: String, line: Int, utf16Offset: Int, rawExpressionOverride: String?)` |
| **Breakpoints** | `.toggleSourceBreakpoint(tabID: String, line: Int)`, `.toggleCodeBreakpoint(CodeLocation)`, `.addBreakpoint(kind: BreakpointKind, query: String, condition: String?, temporary: Bool, logMessage: String?)`, `.setBreakpointEnabled(id: String, enabled: Bool)`, `.setBreakpointCondition(id: String, condition: String?)`, `.removeBreakpoint(id: String)` |
| **Registers & Variables** | `.writeRegister(name: String, rawHex: String)`, `.toggleFlagBit(registerName: String, bitIndex: Int)`, `.expandVariable(nodeID: String)`, `.addWatch(expression: String)`, `.removeWatch(nodeID: String)` |
| **Memory & Inspector** | `.followInHex(address: UInt64, space: MemorySpace?)`, `.setHexLockExpression(String)`, `.setHexMemorySpace(MemorySpace)`, `.writeMemory(address: UInt64, space: MemorySpace, bytes: Data)`, `.inspectBytes(label: String, bytes: Data)` |
| **Console & Tools** | `.executeConsoleCommand(consoleID: String, command: String)`, `.invokeCustomAction(actionID: String)` |

---

## 4. UI Component → Adapter Protocol Population Matrix

| UI View / Component | Subscribed Adapter State (`uiUpdates` / Snapshot) | Dispatched `UIUserIntent`s |
| :--- | :--- | :--- |
| **`StartupConnectionView` & `ConnectionSheet`** ([`ConnectionView.swift`](../Sources/DebuggerUI/Shell/ConnectionView.swift)) | `availableProfiles` (schema-driven fields), `connectionError`, `isTestingConnection`, `lastTestResult` | `testConnection`, `connect`, `disconnect` |
| **Toolbar Execution & Status** ([`MainWindowView.swift`](../Sources/DebuggerUI/Shell/MainWindowView.swift#L40-L288)) | `status`, `sessionCapabilities`, `status.controls`, `status.navigation`, `ui.activity`, `ui.telemetry.wire` (`TX`/`RX`) | `.continueOrRestart`, `.interrupt`, `.stepOver`, `.stepInto`, `.stepOut`, `.navigateBack`, `.navigateForward`, `.setArchitecture`, `.loadSymbols` |
| **`SourceFilesBrowserPopover`** ([`MainWindowView.swift`](../Sources/DebuggerUI/Shell/MainWindowView.swift#L549-L704)) | `source.browser` (`files`, `isRefreshing`, `errorMessage`, `emptyStateHint`) | `.refreshSourceFiles`, `.addSourceSearchRoot`, `.openSourceFile` |
| **`SourceCanvasView`** ([`SourceCanvasView.swift`](../Sources/DebuggerUI/Canvases/SourceCanvasView.swift)) | `source.tabs`, `source.activeTabID`, `source.pcLocation`, `source.highlightedLine`, `tabs[].breakpointLines`, `tabs[].inlineAnnotations`, `ui.hover.result` | `.toggleSourceBreakpoint`, `.selectSourceLine`, `.evaluateHover`, `.addWatch` |
| **`DisassemblyCanvasView`** ([`DisassemblyCanvasView.swift`](../Sources/DebuggerUI/Canvases/DisassemblyCanvasView.swift)) | `disassembly.rows`, `disassembly.branchArrows`, `disassembly.activeLocation`, `disassembly.selectedLocation`, `disassembly.highlightedSourceLine`, `disassembly.highlightedToken`, `disassembly.breakpointLocations`, `registers.items` | `.selectDisassemblyRow`, `.toggleCodeBreakpoint`, `.highlightToken`, `.followInDisassembly`, `.runToLocation`, `.setProgramCounter`, `.followInHex` |
| **`RegistersPanel`** ([`InspectorPanels.swift`](../Sources/DebuggerUI/Panels/InspectorPanels.swift#L7-L165)) | `registers.flagBar`, `registers.items`, `status.architecture.pointerWidthBytes` | `.toggleFlagBit`, `.writeRegister`, `.inspectBytes`, `.highlightToken`, `.followInHex` |
| **`LocalsAndWatchesPanel`** ([`InspectorPanels.swift`](../Sources/DebuggerUI/Panels/InspectorPanels.swift#L169-L324)) | `variables.locals`, `variables.watches`, `status.controls`, `ui.hover.result` (for Evaluate box) | `.expandVariable`, `.addWatch`, `.removeWatch`, `.evaluateHover` |
| **`CallStackAndCoresPanel`** ([`InspectorPanels.swift`](../Sources/DebuggerUI/Panels/InspectorPanels.swift#L328-L407)) | `execution.threads`, `execution.frames`, `execution.selectedFrameIndex` | `.selectThread`, `.selectFrame` |
| **`StackViewPanel`** ([`InspectorPanels.swift`](../Sources/DebuggerUI/Panels/InspectorPanels.swift#L411-L487)) | `execution.stackDump` | `.followInHex` |
| **`BreakpointsPanel`** ([`InspectorPanels.swift`](../Sources/DebuggerUI/Panels/InspectorPanels.swift#L491-L661)) | `breakpoints`, `sessionCapabilities.supportedBreakpointKinds` | `.addBreakpoint`, `.setBreakpointEnabled`, `.setBreakpointCondition`, `.removeBreakpoint` |
| **`MemoryMapPanel`** ([`InspectorPanels.swift`](../Sources/DebuggerUI/Panels/InspectorPanels.swift#L663-L703)) | `memory.regions` | `.followInHex`, `.followInDisassembly` |
| **`HexGridView` & Hex Header** ([`HexGridView.swift`](../Sources/DebuggerUI/Canvases/HexGridView.swift)) | `memory.activeWindow`, `sessionCapabilities.canWriteMemory`, `sessionCapabilities.supportedMemorySpaces` | `.followInHex`, `.setHexLockExpression`, `.setHexMemorySpace`, `.writeMemory`, `.inspectBytes` |
| **`ConsolePanel`** ([`InspectorPanels.swift`](../Sources/DebuggerUI/Panels/InspectorPanels.swift#L707-L911)) | `sessionCapabilities.consolePrompt`/`consoleTitle`/`secondaryConsole`/`supportsRawConsole`, `consoleEntry` stream, `wireTelemetry` | `.executeConsoleCommand`, `.invokeCustomAction` |
| **`ValueInspectorFooter`** ([`InspectorPanels.swift`](../Sources/DebuggerUI/Panels/InspectorPanels.swift#L915-L962)) | `valueInspector`, `disassembly.highlightedToken` | `.highlightToken(nil)` |
| **`CommandPaletteOverlay`** ([`MainWindowView.swift`](../Sources/DebuggerUI/Shell/MainWindowView.swift#L994-L1118)) | `sessionCapabilities` (custom actions, disasm modes, archs), `status.controls.stepInstructionUnitLabel` | `.setVisibleContext`, `.stepOver`, `.stepInto`, `.followInDisassembly`, `.followInHex`, `.invokeCustomAction` |

---

## 5. Adapter ↔ Backend Driver SPI (`DebuggerDriver`)

While the UI talks to `DebuggerAdapter`, **GDB/MI3**, **LLDB/DAP**, **JDWP**, and **Mock** implement a stripped-down, stateless-where-possible **`DebuggerDriver`** protocol. Drivers focus purely on wire translation and atomic primitives—leaving breakpoint bookkeeping, JVM decoding orchestration, variable tree retention, and source resolution to the Adapter.

### 5.1 Driver SPI Responsibilities vs. Adapter Responsibilities

| Concern | Driver Owns (Raw Wire Bridge) | Adapter Owns (Normalized Bridge) |
| :--- | :--- | :--- |
| **Connection & Handshake** | Process/SSH/TCP launch, `"JDWP-Handshake"` / DAP `initialize` / GDB `-gdb-set`, returning **`DriverSessionCapabilities`** (discovered dynamically!). | Session config persistence, probe aggregation, `SessionDescriptor` construction. |
| **Telemetry & Streams** | Emits separate `DriverEvent.wireTrace(WireTraceRecord)` and `DriverEvent.consoleOutput(ConsoleStream, String)` (with internal probe output filtered out of `.debugger`). | Formats spans (`LogPrettyFormatter`), batches off-MainActor (`ConsoleLogPipeline`), pulses UI `TX`/`RX`. |
| **Stop & Run Semantics** | Declares `emitsAsyncLifecycleEvents: Bool`; translates raw stops (`*stopped`, DAP `stopped`, JDWP `Event.Composite`) or confirms sync stops. | Coalesces run/stop states, bumps `stopEpoch`, hydrates missing stop PCs/frames (for LLDB/JDWP), auto-resumes internal stops cleanly. |
| **Breakpoints** | Exposes declared mode: imperative (`insertBreakpoint` / `deleteBreakpoint`) OR declarative batch (`syncSourceBreakpoints` / `syncFunctionBreakpoints` / `syncInstructionBreakpoints`) + optional `watchClassLoad` (JDWP `CLASS_PREPARE`). | **`BreakpointCoordinator`**: assigns stable IDs, guards async races via serialized coordinator state, diffs declarative buckets, resolves pending `CLASS_PREPARE` hooks, runs client-side condition/logpoint eval when driver lacks server conditions. |
| **Disassembly** | Returns either **`DriverDisassembly.native([RawInstruction])`** (MI3/DAP) or **`DriverDisassembly.bytecode(scopeID, bytes: Data, lineTable: ...)`** (JDWP). | Invokes `JVMBytecodeDecoder` for bytecode blobs, runs `BranchAnalyzer`, attaches `InstructionDocumentationProvider`, merges related target blocks cleanly. |
| **Registers & Memory** | Raw register tuples (`readRegisters(threadID:frameHandle:)`) + optional raw alias/bank metadata; raw `readMemory`/`writeMemory` (using CLI fallback in Apple `lldb-dap`). | Canonicalizes aliases (`fp`->`x29`, `lr`->`x30`), decodes flags/EL, maintains diff snapshots per `(threadID, frameIndex)`, caches/anchors hex pages. |
| **Variables & Expressions** | Raw frame locals (`frameHandle`), single expansion by driver handle, single `evaluateExpression(expr, frameHandle:)` (plus optional `updateWatchedHandles` / `releaseHandle` when supported). | **`VariableManager`**: tracks stable UI IDs, preserves expanded nodes, computes child diffs by ID, cleans up deleted handles, performs C `&expr`/`*expr` hover only when language & driver support it. |
| **Source Discovery** | Emits `DriverEvent.moduleOrClassLoaded`, answers raw `listBackendSourceEntries()` (GDB `-file-list-exec-source-files`, JDWP `AllClasses` raw entries) and `readVirtualSource(path:)`. | **`SourceResolver`**: deduplicates relative/package/local paths, throttles/falls back `SourceFile` RPCs, scans `sourceSearchRoots` + Maven/Gradle sub-roots, caches file lines. |

### 5.2 Per-Driver Mapping Through the SPI

| Driver | Native Protocol Behind Driver | Driver Primitives Emitted to Adapter | Adapter Compensation Applied |
| :--- | :--- | :--- | :--- |
| **`BackendGDBMI3`** | `gdb --interpreter=mi3` over local pipe or `/usr/bin/ssh`; RSP downstream (`QEMU`, `gdbserver`, `OpenOCD`) | Imperative BPs (SW/HW/Watch) + server logpoints; `-thread-info`; `-stack-list-frames`; `-data-list-register-*`; `-data-disassemble -- 5/2`; `-data-read/write-memory-bytes`; `monitor xp` / `info mem` / `info proc mappings`; `-var-*` updates; console `list` | Serialized MI3 queue awareness; `--thread` + `--frame` scoping (eliminating ad-hoc `-stack-select-frame` races); explicit `-var-delete` on `removeWatch`; suppression of internal command console echoes (`info proc mappings`, `xp`, `list`). |
| **`BackendLLDB`** | `xcrun lldb-dap --repl-mode command` (`Content-Length` JSON-RPC) | Declarative source/function/instruction BP buckets; REPL watchpoints; dynamic `supportsWriteMemory` (CLI `memory write` fallback); `scopes`->`variables` register banks; `disassemble` with sticky line tracking; CLI `memory region --all` | Hydrates PC/location via Tier-1 `stackFrames` on every DAP `stopped` event;Adapter owns BP array diffing for `syncSourceBreakpoints` (eliminating `managedBreakpoints[idx]` async index races); expression re-eval fallback when `updateVariables` unsupported; `fp`/`lr` canonicalization. |
| **`BackendJDWP`** | Big-endian JDWP TCP socket (`JDWP-Handshake` + CommandSets `1,2,3,6,9,10,11,13,15,16,64`) | Synthesized run/pause confirmations; `AllThreads` + `ThreadReference.FrameCount`/`Frames`; `Method.Bytecodes` + `LineTable` raw blobs; `StackFrame.Values` / `ObjectReference` / `ArrayReference` tagged values; `AllClasses` raw class list + `CLASS_PREPARE` events | Distinct `CodeLocation.bytecodeOffset` (no `Address` `0x0` collisions); centralized `JVMBytecodeDecoder`; Adapter client-side condition/logpoint evaluation; bounded `SourceFile` lookup + signature inference; disabled memory/register panels via `SessionCapabilities`; disables C `&expr`/`*expr` hover queries. |
| **`BackendMock`** | Deterministic in-memory `MockFixture` simulator (`aarch64KernelBoot`, `x86_64KernelPaging`) | Pure fixture step/register/memory transitions + synthetic interrupts/breakpoints | Shares the exact same `BreakpointCoordinator`, `DiffEngine`, `BranchAnalyzer`, and `SourceResolver` pipelines as production drivers; eliminates duplicated step/var/BP bookkeeping in `MockBackend`. |

---

## 6. Key Normalized Runtime Flows

### 6.1 Coalesced Stop → Hydration → Epoch-Safe UI Painting

```mermaid
sequenceDiagram
    participant UI as DebuggerUI
    participant Adapter as DebuggerAdapter
    participant BP as BreakpointCoordinator
    participant Driver as BackendDriver (MI3 / DAP / JDWP)
    participant Wire as GDB / LLDB / JVM

    UI->>Adapter: dispatch(.stepOver(.instruction))
    Adapter->>Driver: stepOver(threadID, .instruction)
    Driver->>Wire: -exec-next-instruction / DAP next / JDWP SINGLE_STEP
    Wire-->>Driver: running event (or ack)
    Driver-->>Adapter: DriverEvent.running(threadID)
    Adapter-->>UI: ui.status.changed (state=.running, debounced 80ms)

    Wire-->>Driver: stopped event (may omit PC/location in DAP)
    Driver-->>Adapter: DriverEvent.stopped(rawStop)
    Note over Adapter: Bump stopEpoch += 1 · Cancel prior Tier-1/Tier-2 tasks

    alt Condition / Logpoint Check (if driver lacks server-side eval, e.g. JDWP)
        Adapter->>Driver: fetchTopFrame & evaluateExpression
        Adapter->>Driver: resume() & return if false/logpoint
    end

    par Tier 1 — Immediate Paint (Bounded to stopEpoch)
        Adapter->>Driver: fetchThreads + fetchFrames(0..32) + fetchRegisters + disassembleRaw
        Adapter->>Adapter: Decode JVM bytecodes (if bytecode) · BranchAnalyzer · Docs · Reg Diff
    end
    Adapter-->>UI: ui.snapshot (stopEpoch, source, disasm+arrows, regs, threads, frames)

    par Tier 2 — Secondary & Visible Context (Cancellable on next step)
        Adapter->>Driver: fetchLocals + update/eval Watches + expand previously open nodes
        Adapter->>Driver: readMemory(activeHex) + readMemory(SP) + fetchMemoryRegions (once if supported)
        Adapter->>Adapter: Diff nodes by nodeID · Diff memory offsets · Decode ValueInspector
    end
    Adapter-->>UI: ui.patch (stopEpoch, variables, stackDump, hexWindow, memoryMap)
```

### 6.2 JDWP `VirtualMachine.AllClasses` & Deferred Breakpoints Flow

```mermaid
sequenceDiagram
    participant User
    participant UI as SourceFilesBrowserPopover
    participant Adapter as DebuggerAdapter (SourceResolver + BPCoord)
    participant Driver as JDWPDriver

    User->>UI: Click "Files" / Stop at Breakpoint
    UI->>Adapter: dispatch(.refreshSourceFiles)
    Adapter-->>UI: ui.activity(isRefreshingSourceFiles: true)
    Adapter->>Driver: listAllLoadedClasses()
    Driver-->>Adapter: [LoadedClassEntry] from VirtualMachine.AllClasses (1,3)
    Adapter->>Adapter: Classify JDK/system vs user vs vendor classes
    Adapter->>Driver: Bounded batch ReferenceType.SourceFile (<=30 RPCs, <=1.5s budget)
    Adapter->>Adapter: Infer remaining paths + merge local searchRoots + deduplicate
    Adapter-->>UI: ui.patch (source.browser.files, isRefreshing: false)
```

---

## 7. Proposed Package Structure & Migration Strategy

### 7.1 Target SwiftPM Package Graph (`Package.swift`)

```text
gdb-ui/
├── Sources/
│   ├── DebuggerCore/        # Pure Swift models (CodeLocation, SourceOrigin, Console, Architecture) + Driver SPI (DebuggerDriver) + pure engines (DiffEngine, BranchAnalyzer, InstructionDocs, SourceHighlighter, JVMBytecodeDecoder)
│   ├── DebuggerAdapter/     # NEW: DebuggerSessionAdapter (UI Contract owner, StopEpoch controller, BreakpointCoordinator, VariableManager, DisassemblyEnricher, SourceResolver, TelemetryPipeline)
│   ├── BackendGDBMI3/       # Thin GDBMI3Driver + MI3Parser + MI3Transport
│   ├── BackendLLDB/         # Thin LLDBDriver + DAPTransport
│   ├── BackendJDWP/         # Thin JDWPDriver + JDWPTransport (pure wire + packets; bytecode decode shared via Adapter/Core)
│   ├── BackendMock/         # Thin MockDriver + MockKernelFixtures
│   ├── DebuggerUI/          # Thin @Observable UIStateMirror + SwiftUI Shell/Panels + AppKit Canvases (depends ONLY on Adapter UI Contract + Core models)
│   └── GDBUI/               # App entrypoint: registers drivers into DebuggerAdapterFactory, mounts MainWindowView
```

### 7.2 Phased Non-Breaking Migration Path

1. **Phase 1 — Define Adapter UI Models & Separate Telemetry (No Wire Changes Required)**  
   - Add `CodeLocation`, `SessionCapabilities`, `UIUserIntent`, `UIAdapterEnvelope`, and `WireTraceRecord` inside a new **`DebuggerAdapter`** target (or `DebuggerCore` -> `DebuggerAdapter` split).
   - Introduce `TelemetryPipeline` so transports emit typed `WireTraceRecord` instead of `"[MI3 >>>]"` string prefixes, and fix [`MI3Transport`](../Sources/BackendGDBMI3/MI3Transport.swift) `captureConsole` leaking internal commands (`info proc mappings`, `xp`, `list`) into user console output.
2. **Phase 2 — Extract `DebugStore` Orchestration into `DebuggerAdapter`**  
   - Move Tier-1 / Tier-2 refresh, cancellation, stop-epoch guarding, `evaluateHover` language guards, `SourceFileCache` / `SourceResolver`, `BranchAnalyzer` / `applyDisassemblyWithContext`, and `DiffEngine` coordination out of [`DebugStore`](../Sources/DebuggerUI/State/DebugStore.swift) into `DebuggerAdapter`.
   - Shrink `DebugStore` (or `DebugViewModel`) to a pure `@Observable @MainActor` UI state mirror consuming `UIAdapterEnvelope` streams and dispatching `UIUserIntent`. Replace hardcoded `"QEMU Monitor"`, `"info mem"`, and `architecture == .jvm` UI checks with `SessionCapabilities` fields.
3. **Phase 3 — Narrow Drivers from `DebuggerBackend` to `DebuggerDriver` SPI**  
   - Centralize `BreakpointCoordinator` inside `DebuggerAdapter`, removing duplicate `managedBreakpoints` index bookkeeping from [`LLDBBackend`](../Sources/BackendLLDB/LLDBBackend.swift) and [`JDWPBackend`](../Sources/BackendJDWP/JDWPBackend.swift) (fixing async index reentrancy bugs cleanly).
   - Move [`JVMBytecodeDecoder`](../Sources/BackendJDWP/JVMBytecodeDecoder.swift) invocation and client-side JDWP condition/logpoint evaluation to Adapter services, emit native vs raw bytecode `DriverDisassembly`, add explicit `releaseVariableHandle` to clean up GDB MI varobjs, and remove hardcoded backend ID switches from `DebuggerCore`.
   - Update [`BackendContractSuite`](../Tests/BackendIntegrationTests/Harness/BackendContractSuite.swift) to test both the thin `DebuggerDriver` contract and the full end-to-end `DebuggerAdapter` UI snapshot guarantees.
