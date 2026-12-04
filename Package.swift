// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "gdb-ui",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "DebuggerCore", targets: ["DebuggerCore"]),
        .library(name: "DebuggerAdapter", targets: ["DebuggerAdapter"]),
        .library(name: "BackendMock", targets: ["BackendMock"]),
        .library(name: "BackendGDBMI3", targets: ["BackendGDBMI3"]),
        .library(name: "BackendLLDB", targets: ["BackendLLDB"]),
        .library(name: "BackendJDWP", targets: ["BackendJDWP"]),
        .library(name: "DebuggerUI", targets: ["DebuggerUI"]),
        .executable(name: "GDBUI", targets: ["GDBUI"])
    ],
    targets: [
        // Pure Swift protocol, immutable models, diff engine, branch analyzer (no UI, no GDB specifics)
        .target(
            name: "DebuggerCore",
            path: "Sources/DebuggerCore"
        ),

        // Stateful session coordinator, caching, enrichment, capability normalization, and UI contract engine
        .target(
            name: "DebuggerAdapter",
            dependencies: ["DebuggerCore"],
            path: "Sources/DebuggerAdapter"
        ),

        // Deterministic mock driver with AArch64 & x86_64 kernel fixtures for UI development
        .target(
            name: "BackendMock",
            dependencies: ["DebuggerCore"],
            path: "Sources/BackendMock"
        ),

        // GDB/MI3 driver for QEMU, OSDev, embedded, and remote/cross GDB targets
        .target(
            name: "BackendGDBMI3",
            dependencies: ["DebuggerCore"],
            path: "Sources/BackendGDBMI3"
        ),

        // Native macOS LLDB driver (via lldb-dap) for Mach-O arm64 & x86_64 executables
        .target(
            name: "BackendLLDB",
            dependencies: ["DebuggerCore"],
            path: "Sources/BackendLLDB"
        ),

        // Java Debug Wire Protocol (JDWP) driver for local/remote JVM debugging
        .target(
            name: "BackendJDWP",
            dependencies: ["DebuggerCore"],
            path: "Sources/BackendJDWP"
        ),

        // Native macOS SwiftUI shell + AppKit (NSView/CoreText/CoreGraphics) high-density canvases
        .target(
            name: "DebuggerUI",
            dependencies: ["DebuggerCore", "DebuggerAdapter"],
            path: "Sources/DebuggerUI"
        ),

        // Native macOS executable wiring DebuggerUI + DebuggerAdapter with pluggable drivers
        .executableTarget(
            name: "GDBUI",
            dependencies: [
                "DebuggerCore",
                "DebuggerAdapter",
                "DebuggerUI",
                "BackendMock",
                "BackendGDBMI3",
                "BackendLLDB",
                "BackendJDWP"
            ],
            path: "Sources/GDBUI",
            resources: [
                .process("Resources")
            ]
        ),

        // Unit test suites
        .testTarget(
            name: "DebuggerCoreTests",
            dependencies: ["DebuggerCore"],
            path: "Tests/DebuggerCoreTests"
        ),
        .testTarget(
            name: "DebuggerAdapterTests",
            dependencies: ["DebuggerAdapter", "DebuggerCore", "BackendMock"],
            path: "Tests/DebuggerAdapterTests"
        ),
        .testTarget(
            name: "BackendGDBMI3Tests",
            dependencies: ["BackendGDBMI3", "DebuggerCore"],
            path: "Tests/BackendGDBMI3Tests"
        ),
        .testTarget(
            name: "BackendMockTests",
            dependencies: ["BackendMock", "DebuggerCore"],
            path: "Tests/BackendMockTests"
        ),
        .testTarget(
            name: "BackendJDWPTests",
            dependencies: ["BackendJDWP", "DebuggerCore"],
            path: "Tests/BackendJDWPTests"
        ),
        .testTarget(
            name: "BackendIntegrationTests",
            dependencies: [
                "DebuggerCore",
                "DebuggerAdapter",
                "DebuggerUI",
                "BackendMock",
                "BackendGDBMI3",
                "BackendLLDB",
                "BackendJDWP"
            ],
            path: "Tests/BackendIntegrationTests",
            resources: [
                .copy("Fixtures")
            ]
        )
    ]
)
