import Codec
import Foundation
import Utils

public struct ServiceAccountDetails: Sendable, Equatable, Codable {
    @CodingAs<Compact<UInt8>> public var version: UInt8

    /// c
    public var codeHash: Data32

    /// u
    public var supervisor: ServiceIndex

    /// d
    public var supervisorCreationSlot: TimeslotIndex

    /// b
    public var balance: Balance

    /// x
    public var supervisorBalance: Balance

    /// g
    public var minItemGas: Gas

    /// m
    public var minDeferredTransferGas: Gas

    // o: the total number of octets used in storage
    public var totalByteLength: UInt64

    /// f
    public var gratisStorage: Balance

    // i: number of items in storage
    public var itemsCount: UInt32

    /// r
    public var createdAt: TimeslotIndex

    /// a
    public var lastAccAt: TimeslotIndex

    /// p
    public var parentService: ServiceIndex

    public var totalBalance: Balance {
        balance + supervisorBalance
    }

    /// An ejected supervisor loses its role even if its service index is reused.
    func effectiveSupervisor(of index: ServiceIndex, in accounts: ServiceAccounts) async throws -> ServiceIndex {
        guard supervisor != index,
              try await accounts.get(serviceAccount: supervisor)?.createdAt == supervisorCreationSlot
        else {
            return index
        }
        return supervisor
    }

    func permits(
        _ caller: ServiceIndex,
        for index: ServiceIndex,
        in accounts: ServiceAccounts,
        supervisorOnly: Bool = false,
    ) async throws -> Bool {
        if caller == index, !supervisorOnly {
            return true
        }
        guard caller == supervisor || caller == index else {
            return false
        }

        return try await effectiveSupervisor(of: index, in: accounts) == caller
    }

    mutating func debit(_ amount: Balance, protected: Bool) -> Bool {
        if protected {
            guard supervisorBalance >= amount else {
                return false
            }
            supervisorBalance -= amount
        } else {
            guard balance >= amount else {
                return false
            }
            balance -= amount
        }
        return true
    }

    // t: the minimum, or threshold, balance needed for any given service account in terms of its storage footprint
    public func thresholdBalance(config: ProtocolConfigRef) -> Balance {
        let base = Balance(config.value.serviceMinBalance)
        let items = Balance(config.value.additionalMinBalancePerStateItem) * Balance(itemsCount)
        let bytes = Balance(config.value.additionalMinBalancePerStateByte) * Balance(totalByteLength)
        return max(Balance(0), base + items + bytes - gratisStorage)
    }

    @discardableResult
    public mutating func updateFootprintStorage(key: Data, oldValue: Data?, newValue: Data?) -> Bool {
        let overhead = 34 + UInt64(key.count)
        let removed = oldValue.map { overhead + UInt64($0.count) } ?? 0
        let added = newValue.map { overhead + UInt64($0.count) } ?? 0
        let remaining = totalByteLength - min(removed, totalByteLength)
        let (bytes, overflow) = remaining.addingReportingOverflow(added)
        guard !overflow else {
            return false
        }

        if oldValue == nil, newValue != nil {
            guard itemsCount < .max else {
                return false
            }
            itemsCount += 1
        } else if oldValue != nil, newValue == nil, itemsCount > 0 {
            itemsCount -= 1
        }
        totalByteLength = bytes
        return true
    }

    @discardableResult
    public mutating func updateFootprintPreimage(
        oldValue: StateKeys.ServiceAccountLookupKey.Value?,
        newValue: StateKeys.ServiceAccountLookupKey.Value?,
        length: UInt32,
    ) -> Bool {
        let bytes = 81 + UInt64(length)
        if oldValue != nil, newValue == nil {
            itemsCount -= min(itemsCount, 2)
            totalByteLength -= min(totalByteLength, bytes)
        } else if oldValue == nil, newValue != nil {
            guard itemsCount <= .max - 2, totalByteLength <= .max - bytes else {
                return false
            }
            itemsCount += 2
            totalByteLength += bytes
        }
        return true
    }
}

public struct ServiceAccount: Sendable, Equatable, Codable {
    /// v
    @CodingAs<Compact<UInt8>> public var version: UInt8

    /// s
    public var storage: [Data: Data]

    /// p
    public var preimages: [Data32: Data]

    /// l
    public var lookup: [
        HashAndLength: LimitedSizeArray<TimeslotIndex, ConstInt0, ConstInt3>
    ]

    /// c
    public var codeHash: Data32

    /// u
    public var supervisor: ServiceIndex

    /// d
    public var supervisorCreationSlot: TimeslotIndex

    /// b
    public var balance: Balance

    /// x
    public var supervisorBalance: Balance

    /// g
    public var minItemGas: Gas

    /// m
    public var minDeferredTransferGas: Gas

    /// f
    public var gratisStorage: Balance

    /// r
    public var createdAt: TimeslotIndex

    /// a
    public var lastAccAt: TimeslotIndex

    /// p
    public var parentService: ServiceIndex

    public init(
        version: UInt8,
        storage: [Data: Data],
        preimages: [Data32: Data],
        lookup: [HashAndLength: LimitedSizeArray<TimeslotIndex, ConstInt0, ConstInt3>],
        codeHash: Data32,
        supervisor: ServiceIndex,
        supervisorCreationSlot: TimeslotIndex,
        balance: Balance,
        supervisorBalance: Balance,
        minItemGas: Gas,
        minDeferredTransferGas: Gas,
        gratisStorage: Balance,
        createdAt: TimeslotIndex,
        lastAccAt: TimeslotIndex,
        parentService: ServiceIndex,
    ) {
        self.version = version
        self.storage = storage
        self.preimages = preimages
        self.lookup = lookup
        self.codeHash = codeHash
        self.supervisor = supervisor
        self.supervisorCreationSlot = supervisorCreationSlot
        self.balance = balance
        self.supervisorBalance = supervisorBalance
        self.minItemGas = minItemGas
        self.minDeferredTransferGas = minDeferredTransferGas
        self.gratisStorage = gratisStorage
        self.createdAt = createdAt
        self.lastAccAt = lastAccAt
        self.parentService = parentService
    }

    public func toDetails() -> ServiceAccountDetails {
        ServiceAccountDetails(
            version: version,
            codeHash: codeHash,
            supervisor: supervisor,
            supervisorCreationSlot: supervisorCreationSlot,
            balance: balance,
            supervisorBalance: supervisorBalance,
            minItemGas: minItemGas,
            minDeferredTransferGas: minDeferredTransferGas,
            totalByteLength: totalByteLength,
            gratisStorage: gratisStorage,
            itemsCount: itemsCount,
            createdAt: createdAt,
            lastAccAt: lastAccAt,
            parentService: parentService,
        )
    }
}

extension ServiceAccount: Dummy {
    public typealias Config = ProtocolConfigRef
    public static func dummy(config _: Config) -> ServiceAccount {
        ServiceAccount(
            version: 0,
            storage: [:],
            preimages: [:],
            lookup: [:],
            codeHash: Data32(),
            supervisor: 0,
            supervisorCreationSlot: 0,
            balance: Balance(0),
            supervisorBalance: Balance(0),
            minItemGas: Gas(0),
            minDeferredTransferGas: Gas(0),
            gratisStorage: Balance(0),
            createdAt: TimeslotIndex(0),
            lastAccAt: TimeslotIndex(0),
            parentService: ServiceIndex(0),
        )
    }
}

extension ServiceAccount {
    // i: number of items in storage
    public var itemsCount: UInt32 {
        UInt32(2 * lookup.count + storage.count)
    }

    // o: the total number of octets used in storage
    public var totalByteLength: UInt64 {
        let lookupBytes = lookup.keys.reduce(into: UInt64(0)) { $0 += 81 + UInt64($1.length) }
        let storageBytes = storage.enumerated().reduce(into: 0) { $0 += 34 + $1.element.key.count + $1.element.value.count }
        return UInt64(lookupBytes) + UInt64(storageBytes)
    }

    // t: the minimum, or threshold, balance needed for any given service account in terms of its storage footprint
    public func thresholdBalance(config: ProtocolConfigRef) -> Balance {
        let base = Balance(config.value.serviceMinBalance)
        let items = Balance(config.value.additionalMinBalancePerStateItem) * Balance(itemsCount)
        let bytes = Balance(config.value.additionalMinBalancePerStateByte) * Balance(totalByteLength)
        return max(Balance(0), base + items + bytes - gratisStorage)
    }
}
