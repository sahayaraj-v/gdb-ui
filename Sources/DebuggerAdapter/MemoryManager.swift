import Foundation
import DebuggerCore

/// Adapter-owned memory map cache, dynamic hex anchor selector, diff engine, stack preview, and LE value inspector.
public actor MemoryManager {
    private var regions: [MemoryRegion] = []
    private var hasFetchedRegions: Bool = false
    private var activeSpace: MemorySpace = .virtual
    private var selectedAddress: Address = Address(0)
    private var hasExplicitSelection: Bool = false
    private var currentChunk: MemoryChunk?
    private var previousChunk: MemoryChunk?
    private var changedHexOffsets: Set<Int> = []
    private var stackChunk: MemoryChunk?
    private var valueInspector: ValueInspectorSnapshot?
    private var windowSize: Int = 256

    public init() {}

    public struct Snapshot: Sendable {
        public let regions: [MemoryRegion]
        public let chunk: MemoryChunk?
        public let changedHexOffsets: Set<Int>
        public let stackChunk: MemoryChunk?
        public let selectedAddress: Address
        public let activeSpace: MemorySpace
        public let inspector: ValueInspectorSnapshot?
    }

    public func snapshot() -> Snapshot {
        Snapshot(
            regions: regions,
            chunk: currentChunk,
            changedHexOffsets: changedHexOffsets,
            stackChunk: stackChunk,
            selectedAddress: selectedAddress,
            activeSpace: activeSpace,
            inspector: valueInspector
        )
    }

    public func reset() {
        regions.removeAll()
        hasFetchedRegions = false
        activeSpace = .virtual
        selectedAddress = Address(0)
        hasExplicitSelection = false
        currentChunk = nil
        previousChunk = nil
        changedHexOffsets.removeAll()
        stackChunk = nil
        valueInspector = nil
    }

    public func initializeAnchor(from info: SessionInfo) -> Snapshot {
        if !hasExplicitSelection {
            if let pc = info.initialPC, pc.rawValue != 0 {
                selectedAddress = pc
            }
        }
        return snapshot()
    }

    public func setRegions(_ newRegions: [MemoryRegion]) -> Snapshot {
        regions = newRegions
        hasFetchedRegions = true
        if !hasExplicitSelection && selectedAddress.rawValue == 0,
           let readable = newRegions.first(where: { $0.permissions.contains(.read) }) ?? newRegions.first {
            selectedAddress = readable.start
        }
        return snapshot()
    }

    public func setActiveSpace(_ space: MemorySpace, capabilities: SessionCapabilities) -> Snapshot {
        if space == .physical && !capabilities.supportsMemorySpaces {
            activeSpace = .virtual
        } else {
            activeSpace = space
        }
        return snapshot()
    }

    public func selectAddress(_ address: Address) -> Snapshot {
        selectedAddress = address
        hasExplicitSelection = true
        return snapshot()
    }

    public func inspectValue(label: String, address: Address?, bytes: Data) -> Snapshot {
        if let address {
            selectedAddress = address
            hasExplicitSelection = true
        }
        valueInspector = ValueInspectorSnapshot(
            label: label,
            address: address,
            space: activeSpace,
            bytes: bytes
        )
        return snapshot()
    }

    public func refreshIfNeeded(
        using driver: any DebuggerDriver,
        capabilities: SessionCapabilities,
        fallbackSP: Address?,
        fallbackPC: Address?,
        forceMapReload: Bool = false
    ) async -> Snapshot {
        if !hasFetchedRegions || forceMapReload {
            if let fetchedRegions = try? await driver.fetchMemoryRegions() {
                _ = setRegions(fetchedRegions)
            } else {
                hasFetchedRegions = true
            }
        }

        guard capabilities.canReadMemory else {
            return snapshot()
        }

        if let sp = fallbackSP, sp.rawValue != 0 {
            stackChunk = try? await driver.readMemory(address: sp, count: 128, space: .virtual)
        }

        if !hasExplicitSelection && selectedAddress.rawValue == 0 {
            if let sp = fallbackSP, sp.rawValue != 0 {
                selectedAddress = sp
            } else if let rwRegion = regions.first(where: { $0.permissions.contains(.write) && $0.permissions.contains(.read) }) ?? regions.first {
                selectedAddress = rwRegion.start
            } else if let pc = fallbackPC, pc.rawValue != 0 {
                selectedAddress = pc
            }
        }

        let anchor = selectedAddress
        let space = capabilities.supportsMemorySpaces ? activeSpace : .virtual
        let count = windowSize

        guard anchor.rawValue != 0 else {
            return snapshot()
        }

        if let chunk = try? await driver.readMemory(address: anchor, count: count, space: space) {
            updateChunk(chunk)
            let first8 = Data(chunk.bytes.prefix(8))
            if !first8.isEmpty && valueInspector == nil {
                valueInspector = ValueInspectorSnapshot(
                    label: anchor.formattedHex(),
                    address: anchor,
                    space: space,
                    bytes: first8
                )
            }
        }

        return snapshot()
    }

    public func readWindow(
        address: Address,
        count: Int,
        space: MemorySpace,
        capabilities: SessionCapabilities,
        using driver: any DebuggerDriver
    ) async throws -> Snapshot {
        guard capabilities.canReadMemory else {
            throw BackendError.unsupportedCapability("memory reading")
        }
        let effectiveSpace: MemorySpace = (space == .physical && !capabilities.supportsMemorySpaces) ? .virtual : space
        let clampedCount = max(16, min(count, 4096))

        let chunk = try await driver.readMemory(address: address, count: clampedCount, space: effectiveSpace)
        selectedAddress = address
        hasExplicitSelection = true
        activeSpace = effectiveSpace
        windowSize = clampedCount
        updateChunk(chunk)
        let preview = Data(chunk.bytes.prefix(8))
        if !preview.isEmpty {
            valueInspector = ValueInspectorSnapshot(
                label: address.formattedHex(),
                address: address,
                space: effectiveSpace,
                bytes: preview
            )
        }
        return snapshot()
    }

    public func writeMemory(
        address: Address,
        bytes: Data,
        capabilities: SessionCapabilities,
        using driver: any DebuggerDriver
    ) async throws -> Snapshot {
        guard capabilities.canWriteMemory else {
            throw BackendError.unsupportedCapability("memory writing")
        }
        try await driver.writeMemory(address: address, bytes: bytes)
        let currentAddr = selectedAddress.rawValue == 0 ? address : selectedAddress
        return try await readWindow(
            address: currentAddr,
            count: windowSize,
            space: activeSpace,
            capabilities: capabilities,
            using: driver
        )
    }

    private func updateChunk(_ chunk: MemoryChunk) {
        changedHexOffsets = DiffEngine.changedMemoryOffsets(previous: previousChunk, current: chunk)
        previousChunk = chunk
        currentChunk = chunk
    }
}
