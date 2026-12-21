// JIT Memory Layout
//
// Native code uses original guest addresses in a sparse mapping. The compact
// offsets describe the separate, contiguous representation used by translate().
import Foundation

struct JITMemoryLayout {
    /// A contiguous memory zone
    struct Zone {
        let baseOffset: UInt32 // Offset in contiguous buffer
        let originalBase: UInt32 // Original PolkaVM address
        let size: UInt32
        let data: Data
        let writable: Bool

        /// Check if an address belongs to this zone
        func contains(_ address: UInt32) -> Bool {
            address >= originalBase && address < (originalBase + size)
        }

        /// Translate PolkaVM address to contiguous offset
        func translate(_ address: UInt32) -> UInt32 {
            baseOffset + (address - originalBase)
        }
    }

    /// All zones in contiguous order
    let zones: [Zone]

    /// Total size of contiguous buffer
    let totalSize: UInt32

    /// Exclusive end of the sparse mapping used by native code at original guest addresses.
    let mappedSize: UInt32
    let memory: StandardMemory

    /// Create memory layout from StandardProgram
    ///
    /// - Parameter standardProgram: Program to extract memory layout from
    /// - Throws: If memory access fails or zones cannot be extracted
    init(standardProgram: StandardProgram) throws {
        let config = DefaultPvmConfig()

        // Access StandardMemory's zone information
        guard let memory = standardProgram.initialMemory as? StandardMemory else {
            throw JITMemoryLayoutError.memoryLayoutExtractionFailed("Not StandardMemory")
        }
        self.memory = memory

        var extractedZones: [Zone] = []
        var currentOffset: UInt32 = 0

        // Zone 1: Read-only zone
        let readOnlyInfo = memory.readOnlyZoneInfo
        let readOnlyZone = Zone(
            baseOffset: currentOffset,
            originalBase: readOnlyInfo.startAddress,
            size: readOnlyInfo.endAddress - readOnlyInfo.startAddress,
            data: readOnlyInfo.data,
            writable: false,
        )
        extractedZones.append(readOnlyZone)
        currentOffset = Self.alignToZoneSize(size: currentOffset + readOnlyZone.size, config: config)

        // Zone 2: Heap zone
        let heapInfo = memory.heapZoneInfo
        let heapZone = Zone(
            baseOffset: currentOffset,
            originalBase: heapInfo.startAddress,
            size: heapInfo.endAddress - heapInfo.startAddress,
            data: heapInfo.data,
            writable: true,
        )
        extractedZones.append(heapZone)
        currentOffset = Self.alignToZoneSize(size: currentOffset + heapZone.size, config: config)

        // Zone 3: Stack zone
        let stackInfo = memory.stackZoneInfo
        let stackZone = Zone(
            baseOffset: currentOffset,
            originalBase: stackInfo.startAddress,
            size: stackInfo.endAddress - stackInfo.startAddress,
            data: stackInfo.data,
            writable: true,
        )
        extractedZones.append(stackZone)
        currentOffset = Self.alignToZoneSize(size: currentOffset + stackZone.size, config: config)

        // Zone 4: Argument zone
        let argumentInfo = memory.argumentZoneInfo
        mappedSize = argumentInfo.data.isEmpty ? stackInfo.endAddress : argumentInfo.endAddress
        let argumentZone = Zone(
            baseOffset: currentOffset,
            originalBase: argumentInfo.startAddress,
            size: argumentInfo.endAddress - argumentInfo.startAddress,
            data: argumentInfo.data,
            writable: false,
        )
        extractedZones.append(argumentZone)

        // Calculate total size
        let calculatedTotalSize = Self.alignToZoneSize(size: currentOffset + argumentZone.size, config: config)

        // Initialize all stored properties
        zones = extractedZones
        totalSize = calculatedTotalSize
    }

    /// Translate PolkaVM address to contiguous buffer offset
    ///
    /// - Parameter address: Original PolkaVM address
    /// - Returns: Contiguous buffer offset, or nil if address not in any zone
    func translate(_ address: UInt32) -> UInt32? {
        for zone in zones where zone.contains(address) {
            return zone.translate(address)
        }
        return nil
    }

    /// Get zone containing an address
    ///
    /// - Parameter address: PolkaVM address
    /// - Returns: Zone containing the address, or nil if not found
    func zone(for address: UInt32) -> Zone? {
        zones.first { $0.contains(address) }
    }

    // MARK: - Private Helpers

    private static func alignToPageSize(size: UInt32, config: PvmConfig) -> UInt32 {
        StandardProgram.alignToPageSize(size: size, config: config)
    }

    private static func alignToZoneSize(size: UInt32, config: PvmConfig) -> UInt32 {
        StandardProgram.alignToZoneSize(size: size, config: config)
    }
}

// MARK: - Errors

enum JITMemoryLayoutError: Swift.Error {
    case memoryLayoutExtractionFailed(String)
    case addressTranslationFailed(UInt32)
    case zoneNotFound(UInt32)
}
