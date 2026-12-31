import Codec
import Foundation
import PolkaVM
import TracingUtils
import Utils

private let logger = Logger(label: "HostCalls.Accumulate")

// MARK: - Accumulate

/// Set privileged services details
public class Bless: HostCall {
    public static var identifier: UInt8 {
        16
    }

    public let x: AccumulateResultContext

    public init(x: AccumulateResultContext) {
        self.x = x
    }

    public func _callImpl(config _: ProtocolConfigRef, state: VMState) async throws {
        func readRole(_ register: UInt8, current: ServiceIndex) -> UInt64 {
            let value: UInt64 = state.readRegister(Registers.Index(raw: register))
            return value == UInt64.max ? UInt64(current) : value
        }

        let newManager = readRole(7, current: x.state.manager)
        let assignersAddr: UInt64 = state.readRegister(Registers.Index(raw: 8))
        let newDesignator = readRole(9, current: x.state.designator)
        let newRegistrar = readRole(10, current: x.state.registrar)
        let alwaysAccAddr: UInt64 = state.readRegister(Registers.Index(raw: 11))
        let count: UInt64 = state.readRegister(Registers.Index(raw: 12))

        var assigners = x.state.assigners
        var canChangeAssigners = true
        if assignersAddr != UInt64.max {
            let data = try state.hostData(address: assignersAddr, length: 4 * UInt64(assigners.count))
            for core in assigners.indices {
                let offset = 4 * core
                let assigner = data[relative: offset ..< offset + 4].decode(ServiceIndex.self)
                if assigner == ServiceIndex.max || assigner == assigners[core] {
                    continue
                }
                if x.serviceIndex != assigners[core] {
                    canChangeAssigners = false
                }
                assigners[core] = assigner
            }
        }

        guard let alwaysAcc = try readAlwaysAcc(state: state, address: alwaysAccAddr, count: count) else {
            state.hostResult(.HUH)
            return
        }

        // Only the manager can change roles held by other services.
        if x.serviceIndex != x.state.manager {
            guard newManager == x.state.manager,
                  canChangeAssigners,
                  newDesignator == x.state.designator || x.serviceIndex == x.state.designator,
                  newRegistrar == x.state.registrar || x.serviceIndex == x.state.registrar,
                  alwaysAcc == x.state.alwaysAcc
            else {
                state.hostResult(.HUH)
                return
            }
        }

        guard let manager = ServiceIndex(exactly: newManager),
              let designator = ServiceIndex(exactly: newDesignator),
              let registrar = ServiceIndex(exactly: newRegistrar)
        else {
            state.hostResult(.WHO)
            return
        }

        x.state.manager = manager
        x.state.assigners = assigners
        x.state.designator = designator
        x.state.registrar = registrar
        x.state.alwaysAcc = alwaysAcc
        state.hostResult(.OK)
    }

    private func readAlwaysAcc(state: VMState, address: UInt64, count: UInt64) throws -> [ServiceIndex: Gas]? {
        if address == UInt64.max {
            return x.state.alwaysAcc
        }

        // Each entry contains a 4-byte service index and an 8-byte gas limit.
        let (length, overflow) = count.multipliedReportingOverflow(by: 12)
        guard !overflow else {
            throw VMInvocationsError.panic
        }
        let data = try state.hostData(address: address, length: length)
        var alwaysAcc: [ServiceIndex: Gas] = [:]
        for i in stride(from: data.startIndex, to: data.endIndex, by: 12) {
            let serviceIndex = data[i ..< i + 4].decode(ServiceIndex.self)
            guard alwaysAcc[serviceIndex] == nil else {
                return nil
            }
            alwaysAcc[serviceIndex] = Gas(data[i + 4 ..< i + 12].decode(UInt64.self))
        }
        return alwaysAcc
    }
}

/// Assign the authorization queue for a core
public class Assign: HostCall {
    public static var identifier: UInt8 {
        17
    }

    public let x: AccumulateResultContext

    public init(x: AccumulateResultContext) {
        self.x = x
    }

    public func _callImpl(config: ProtocolConfigRef, state: VMState) async throws {
        let targetCoreIndex: UInt32 = state.readRegister(Registers.Index(raw: 7))
        let startAddr: UInt32 = state.readRegister(Registers.Index(raw: 8))
        let assigner: UInt64 = state.readRegister(Registers.Index(raw: 9))

        var authorizationQueue: [Data32]?
        let length = 32 * config.value.maxAuthorizationsQueueItems
        if state.isMemoryReadable(address: startAddr, length: length) {
            authorizationQueue = []
            let data = try state.readMemory(address: startAddr, length: length)
            for i in stride(from: 0, to: length, by: 32) {
                authorizationQueue!.append(Data32(data[i ..< i + 32])!)
            }
        }

        if authorizationQueue == nil {
            throw VMInvocationsError.panic
        } else if targetCoreIndex >= config.value.totalNumberOfCores {
            state.writeRegister(Registers.Index(raw: 7), HostCallResultCode.CORE.rawValue)
        } else if x.serviceIndex != x.state.assigners[targetCoreIndex] {
            state.writeRegister(Registers.Index(raw: 7), HostCallResultCode.HUH.rawValue)
        } else if assigner > UInt32.max {
            state.writeRegister(Registers.Index(raw: 7), HostCallResultCode.WHO.rawValue)
        } else {
            state.writeRegister(Registers.Index(raw: 7), HostCallResultCode.OK.rawValue)
            // update authorizationQueue
            var newAuthorizationQueue = x.state.authorizationQueue
            newAuthorizationQueue[targetCoreIndex] = try ConfigFixedSizeArray(config: config, array: authorizationQueue!)
            x.state.authorizationQueue = newAuthorizationQueue
            // update assigner
            x.state.assigners[targetCoreIndex] = UInt32(assigner)
        }
    }
}

/// Designate the new validator queue
public class Designate: HostCall {
    public static var identifier: UInt8 {
        18
    }

    public let x: AccumulateResultContext

    public init(x: AccumulateResultContext) {
        self.x = x
    }

    public func _callImpl(config: ProtocolConfigRef, state: VMState) async throws {
        let startAddr: UInt32 = state.readRegister(Registers.Index(raw: 7))

        var validatorQueue: [ValidatorKey]?
        let count: UInt64 = state.readRegister(Registers.Index(raw: 8))
        let (byteCount, overflow) = count.multipliedReportingOverflow(by: 336)
        guard !overflow, let length = Int(exactly: byteCount) else {
            throw VMInvocationsError.panic
        }
        if state.isMemoryReadable(address: startAddr, length: length) {
            validatorQueue = []
            let data = try state.readMemory(address: startAddr, length: length)
            for i in stride(from: 0, to: length, by: 336) {
                try validatorQueue!.append(ValidatorKey(data: Data(data[i ..< i + 336])))
            }
        }

        if validatorQueue == nil {
            throw VMInvocationsError.panic
        } else if count < 6 || count > UInt64(config.value.totalNumberOfCores * 3)
            || !count.isMultiple(of: 3) || x.serviceIndex != x.state.designator
        {
            logger.debug("Designate HUH: \(x.serviceIndex) != \(x.state.designator)")
            state.writeRegister(Registers.Index(raw: 7), HostCallResultCode.HUH.rawValue)
        } else {
            x.state.validatorQueue = try ValidatorKeys(config: config, array: validatorQueue!)
            state.writeRegister(Registers.Index(raw: 7), HostCallResultCode.OK.rawValue)
        }
    }
}

/// Save a checkpoint
public class Checkpoint: HostCall {
    public static var identifier: UInt8 {
        19
    }

    public let x: AccumulateResultContext
    public let y: AccumulateResultContext

    public init(x: AccumulateResultContext, y: AccumulateResultContext) {
        self.x = x
        self.y = y
    }

    public func _callImpl(config _: ProtocolConfigRef, state: VMState) async throws {
        state.writeRegister(Registers.Index(raw: 7), UInt64(bitPattern: state.getGas().value))

        y.serviceIndex = x.serviceIndex
        y.state = x.state.copy()
        y.nextAccountIndex = x.nextAccountIndex
        y.transfers = x.transfers
        y.yield = x.yield
        y.provide = x.provide
    }
}

/// Balance selection for new and transfer
private struct TransferMode {
    let fromSupervisorBalance: Bool
    let toSupervisorBalance: Bool

    init?(_ value: UInt64) {
        guard value <= 3 else {
            return nil
        }
        fromSupervisorBalance = value & 1 != 0
        toSupervisorBalance = value & 2 != 0
    }

    func credit(_ amount: Balance, to account: inout ServiceAccountDetails) {
        if toSupervisorBalance {
            account.supervisorBalance += amount
        } else {
            account.balance += amount
        }
    }
}

/// Create a new service account
public class New: HostCall {
    public static var identifier: UInt8 {
        20
    }

    public let x: AccumulateResultContext
    public let timeslot: TimeslotIndex

    public init(x: AccumulateResultContext, timeslot: TimeslotIndex) {
        self.x = x
        self.timeslot = timeslot
    }

    public func _callImpl(config: ProtocolConfigRef, state: VMState) async throws {
        let source = state.selectedService(7, caller: x.serviceIndex)
        let requestedIndex: UInt64 = state.readRegister(Registers.Index(raw: 8))
        let mode = TransferMode(state.readRegister(Registers.Index(raw: 9)))
        let address: UInt64 = state.readRegister(Registers.Index(raw: 10))

        let data = try state.hostData(address: address, length: 60)
        let codeLength = data[relative: 32 ..< 36].decode(UInt32.self)
        guard codeLength < UInt32.max - 1 else {
            state.hostResult(.HUH)
            return
        }

        let accounts = x.state.accounts
        guard let source, var payer = try await accounts.value.get(serviceAccount: source) else {
            state.hostResult(.WHO)
            return
        }

        let gratisStorage = Balance(data[relative: 52 ..< 60].decode(UInt64.self))
        guard let mode,
              gratisStorage == Balance(0) || x.serviceIndex == x.state.manager,
              try await payer.permits(x.serviceIndex, for: source, in: accounts.value, supervisorOnly: mode.fromSupervisorBalance)
        else {
            state.hostResult(.HUH)
            return
        }

        let creator = source == x.serviceIndex ? payer : try await accounts.value.get(serviceAccount: x.serviceIndex)
        guard let creator, let codeHash = Data32(data.prefix(32)) else {
            throw VMInvocationsError.panic
        }

        var newAccount = ServiceAccount(
            version: 0,
            storage: [:],
            preimages: [:],
            lookup: [HashAndLength(hash: codeHash, length: codeLength): []],
            codeHash: codeHash,
            supervisor: x.serviceIndex,
            supervisorCreationSlot: creator.createdAt,
            balance: Balance(0),
            supervisorBalance: Balance(0),
            minItemGas: Gas(data[relative: 36 ..< 44].decode(UInt64.self)),
            minDeferredTransferGas: Gas(data[relative: 44 ..< 52].decode(UInt64.self)),
            gratisStorage: gratisStorage,
            createdAt: timeslot,
            lastAccAt: 0,
            parentService: x.serviceIndex,
        )

        let deposit = newAccount.thresholdBalance(config: config)
        guard payer.debit(deposit, protected: mode.fromSupervisorBalance),
              payer.totalBalance >= payer.thresholdBalance(config: config)
        else {
            state.hostResult(.CASH)
            return
        }
        if mode.toSupervisorBalance {
            newAccount.supervisorBalance = deposit
        } else {
            newAccount.balance = deposit
        }

        let reserved = x.serviceIndex == x.state.registrar && requestedIndex < config.value.minPublicServiceIndex
        let index = reserved ? ServiceIndex(requestedIndex) : x.nextAccountIndex
        if reserved, try await accounts.value.get(serviceAccount: index) != nil {
            state.hostResult(.FULL)
            return
        }

        accounts.set(serviceAccount: source, account: payer)
        try await accounts.addNew(serviceAccount: index, account: newAccount)
        state.writeRegister(Registers.Index(raw: 7), index)

        if !reserved {
            let start = UInt32(config.value.minPublicServiceIndex)
            let publicIndexCount = UInt32.max - start - 255
            x.nextAccountIndex = try await AccumulateContext.check(
                i: start + (index - start + 42) % publicIndexCount,
                accounts: accounts.toRef(),
                config: config,
            )
        }
    }
}

/// Change the supervisor of a service account
public class Supervisor: HostCall {
    public static var identifier: UInt8 {
        29
    }

    public let x: AccumulateResultContext

    public init(x: AccumulateResultContext) {
        self.x = x
    }

    public func _callImpl(config _: ProtocolConfigRef, state: VMState) async throws {
        let index = state.selectedService(7, caller: x.serviceIndex)
        let supervisor = state.selectedService(8, caller: x.serviceIndex)

        let accounts = x.state.accounts
        guard let index, let supervisor,
              var account = try await accounts.value.get(serviceAccount: index),
              let newSupervisor = try await accounts.value.get(serviceAccount: supervisor)
        else {
            state.hostResult(.WHO)
            return
        }

        guard try await account.effectiveSupervisor(of: index, in: accounts.value) == x.serviceIndex else {
            state.hostResult(.HUH)
            return
        }

        account.supervisor = supervisor
        account.supervisorCreationSlot = newSupervisor.createdAt
        accounts.set(serviceAccount: index, account: account)
        state.hostResult(.OK)
    }
}

/// Upgrade a service account
public class Upgrade: HostCall {
    public static var identifier: UInt8 {
        21
    }

    public let x: AccumulateResultContext

    public init(x: AccumulateResultContext) {
        self.x = x
    }

    public func _callImpl(config _: ProtocolConfigRef, state: VMState) async throws {
        let index = state.selectedService(7, caller: x.serviceIndex)
        let address: UInt64 = state.readRegister(Registers.Index(raw: 8))
        let minItemGas: UInt64 = state.readRegister(Registers.Index(raw: 9))
        let minDeferredTransferGas: UInt64 = state.readRegister(Registers.Index(raw: 10))

        let codeHash = try state.hostData(address: address, length: 32)
        let accounts = x.state.accounts
        guard let index, var account = try await accounts.value.get(serviceAccount: index) else {
            state.hostResult(.WHO)
            return
        }

        if try await account.permits(x.serviceIndex, for: index, in: accounts.value) {
            account.codeHash = Data32(codeHash)!
            account.minItemGas = Gas(minItemGas)
            account.minDeferredTransferGas = Gas(minDeferredTransferGas)
            accounts.set(serviceAccount: index, account: account)
            state.hostResult(.OK)
        } else {
            state.hostResult(.HUH)
        }
    }
}

/// Make a transfer
public class Transfer: HostCall {
    public static var identifier: UInt8 {
        22
    }

    public let x: AccumulateResultContext

    public init(x: AccumulateResultContext) {
        self.x = x
    }

    /// A deferred transfer can run out of gas after the initial charge.
    public func call(config: ProtocolConfigRef, state: VMState) async -> ExecOutcome {
        state.consumeGas(gasCost(state: state))
        guard state.getGas() >= GasInt(0) else {
            return .exit(.outOfGas)
        }

        do {
            try await _callImpl(config: config, state: state)
            return state.getGas() < GasInt(0) ? .exit(.outOfGas) : .continued
        } catch {
            return .exit(.panic(.trap))
        }
    }

    public func _callImpl(config: ProtocolConfigRef, state: VMState) async throws {
        let source = state.selectedService(7, caller: x.serviceIndex)
        let destination = state.selectedService(8, caller: x.serviceIndex)
        let mode = TransferMode(state.readRegister(Registers.Index(raw: 9)))
        let amount = Balance(state.readRegister(Registers.Index(raw: 10)) as UInt64)
        let gasLimit = Gas(state.readRegister(Registers.Index(raw: 11)) as UInt64)
        let memoAddr: UInt64 = state.readRegister(Registers.Index(raw: 12))

        // A zero memo address requests an immediate transfer.
        var memo: Data?
        if memoAddr != 0 {
            memo = try state.hostData(address: memoAddr, length: UInt64(config.value.transferMemoSize))
        }

        let accounts = x.state.accounts
        guard let source, let destination,
              var sender = try await accounts.value.get(serviceAccount: source),
              var recipient = source == destination ? sender : try await accounts.value.get(serviceAccount: destination)
        else {
            state.hostResult(.WHO)
            return
        }
        guard let mode,
              try await sender.permits(x.serviceIndex, for: source, in: accounts.value, supervisorOnly: mode.fromSupervisorBalance)
        else {
            state.hostResult(.HUH)
            return
        }

        if memo == nil {
            guard source != destination || mode.fromSupervisorBalance != mode.toSupervisorBalance,
                  try await recipient.permits(x.serviceIndex, for: destination, in: accounts.value)
            else {
                state.hostResult(.HUH)
                return
            }
        } else if gasLimit < recipient.minDeferredTransferGas {
            state.hostResult(.LOW)
            return
        }

        guard sender.debit(amount, protected: mode.fromSupervisorBalance) else {
            state.hostResult(.CASH)
            return
        }

        // Credit a self-transfer before checking the sender's storage deposit.
        if memo == nil, source == destination {
            mode.credit(amount, to: &sender)
        }
        guard sender.totalBalance >= sender.thresholdBalance(config: config) else {
            state.hostResult(.CASH)
            return
        }

        if let memo {
            state.consumeGas(gasLimit)
            guard state.getGas() >= GasInt(0) else {
                return
            }

            x.transfers.append(DeferredTransfers(
                sender: source,
                destination: destination,
                destinationSupervisor: mode.toSupervisorBalance,
                amount: amount,
                memo: Data128(memo)!,
                gasLimit: gasLimit,
            ))
        } else if source != destination {
            mode.credit(amount, to: &recipient)
            accounts.set(serviceAccount: destination, account: recipient)
        }
        accounts.set(serviceAccount: source, account: sender)
        state.hostResult(.OK)
    }
}

/// Eject (remove) a service account
public class Eject: HostCall {
    public static var identifier: UInt8 {
        23
    }

    public let x: AccumulateResultContext
    public let timeslot: TimeslotIndex

    public init(x: AccumulateResultContext, timeslot: TimeslotIndex) {
        self.x = x
        self.timeslot = timeslot
    }

    public func _callImpl(config _: ProtocolConfigRef, state: VMState) async throws {
        let reg7: UInt64 = state.readRegister(Registers.Index(raw: 7))
        let accounts = x.state.accounts

        guard let index = ServiceIndex(exactly: reg7), let account = try await accounts.value.get(serviceAccount: index) else {
            state.hostResult(.WHO)
            return
        }

        guard index != x.serviceIndex,
              account.itemsCount == 0,
              account.createdAt != timeslot,
              account.supervisor == x.serviceIndex,
              var supervisor = try await accounts.value.get(serviceAccount: x.serviceIndex),
              account.supervisorCreationSlot == supervisor.createdAt
        else {
            state.hostResult(.HUH)
            return
        }

        supervisor.balance += account.totalBalance
        try await accounts.remove(serviceAccount: index)
        accounts.set(serviceAccount: x.serviceIndex, account: supervisor)
        state.hostResult(.OK)
    }
}

extension AccumulateResultContext {
    fileprivate func preimageRequest(state vm: VMState) async throws -> (
        index: ServiceIndex,
        account: ServiceAccountDetails,
        hash: Data32,
        length: UInt32,
    )? {
        let (address, length): (UInt64, UInt64) = vm.readRegister(Registers.Index(raw: 8), Registers.Index(raw: 9))

        // Check the length before reading the hash, even when the address is invalid.
        guard length < UInt32.max - 1 else {
            vm.hostResult(.HUH)
            return nil
        }
        let data = try vm.hostData(address: address, length: 32)
        guard let hash = Data32(data) else {
            throw VMInvocationsError.panic
        }

        guard let index = vm.selectedService(7, caller: serviceIndex),
              let account = try await state.accounts.value.get(serviceAccount: index)
        else {
            vm.hostResult(.WHO)
            return nil
        }

        return (index, account, hash, UInt32(length))
    }
}

/// Query preimage lookup history
public class Query: HostCall {
    public static var identifier: UInt8 {
        24
    }

    public let x: AccumulateResultContext

    public init(x: AccumulateResultContext) {
        self.x = x
    }

    public func _callImpl(config _: ProtocolConfigRef, state: VMState) async throws {
        guard let request = try await x.preimageRequest(state: state) else {
            return
        }

        let lookupHistory = try await x.state.accounts.value.get(
            serviceAccount: request.index,
            preimageHash: request.hash,
            length: request.length,
        )
        guard let lookupHistory else {
            state.writeRegister(Registers.Index(raw: 7), HostCallResultCode.NONE.rawValue)
            state.writeRegister(Registers.Index(raw: 8), 0)
            return
        }

        if lookupHistory.isEmpty {
            state.writeRegister(Registers.Index(raw: 7), 0)
            state.writeRegister(Registers.Index(raw: 8), 0)
        } else if lookupHistory.count == 1 {
            state.writeRegister(Registers.Index(raw: 7), 1 + (1 << 32) * UInt64(lookupHistory[0]))
            state.writeRegister(Registers.Index(raw: 8), 0)
        } else if lookupHistory.count == 2 {
            state.writeRegister(Registers.Index(raw: 7), 2 + (1 << 32) * UInt64(lookupHistory[0]))
            state.writeRegister(Registers.Index(raw: 8), UInt64(lookupHistory[1]))
        } else if lookupHistory.count == 3 {
            state.writeRegister(Registers.Index(raw: 7), 3 + (1 << 32) * UInt64(lookupHistory[0]))
            state.writeRegister(Registers.Index(raw: 8), UInt64(lookupHistory[1]) + (1 << 32) * UInt64(lookupHistory[2]))
        }
    }
}

/// Solicit data to be made available in-core (through preimage lookups)
public class Solicit: HostCall {
    public static var identifier: UInt8 {
        25
    }

    public let x: AccumulateResultContext
    public let timeslot: TimeslotIndex

    public init(x: AccumulateResultContext, timeslot: TimeslotIndex) {
        self.x = x
        self.timeslot = timeslot
    }

    public func _callImpl(config: ProtocolConfigRef, state: VMState) async throws {
        guard let (index, account, hash, length) = try await x.preimageRequest(state: state) else {
            return
        }

        let accounts = x.state.accounts
        guard try await account.permits(x.serviceIndex, for: index, in: accounts.value) else {
            state.hostResult(.HUH)
            return
        }

        let history = try await accounts.value.get(serviceAccount: index, preimageHash: hash, length: length)
        let newHistory: StateKeys.ServiceAccountLookupKey.Value
        if var history {
            guard history.count == 2 else {
                state.hostResult(.HUH)
                return
            }
            try history.append(timeslot)
            newHistory = history
        } else {
            newHistory = []
        }

        var updatedAccount = account
        guard updatedAccount.updateFootprintPreimage(oldValue: history, newValue: newHistory, length: length),
              updatedAccount.totalBalance >= updatedAccount.thresholdBalance(config: config)
        else {
            state.hostResult(.FULL)
            return
        }

        try await accounts.set(serviceAccount: index, preimageHash: hash, length: length, value: newHistory)
        state.hostResult(.OK)
    }
}

/// Cancel, mark unavailable, or expunge a preimage lookup
public class Forget: HostCall {
    public static var identifier: UInt8 {
        26
    }

    public let x: AccumulateResultContext
    public let timeslot: TimeslotIndex

    public init(x: AccumulateResultContext, timeslot: TimeslotIndex) {
        self.x = x
        self.timeslot = timeslot
    }

    public func _callImpl(config: ProtocolConfigRef, state: VMState) async throws {
        guard let (index, account, hash, length) = try await x.preimageRequest(state: state) else {
            return
        }

        let accounts = x.state.accounts
        guard try await account.permits(x.serviceIndex, for: index, in: accounts.value),
              let history = try await accounts.value.get(serviceAccount: index, preimageHash: hash, length: length)
        else {
            state.hostResult(.HUH)
            return
        }

        let minHoldSlot = Int(timeslot) - config.value.preimagePurgePeriod
        let newHistory: StateKeys.ServiceAccountLookupKey.Value?
        switch history.count {
        case 0:
            newHistory = nil
        case 1:
            newHistory = [history[0], timeslot]
        case 2 where history[1] < minHoldSlot:
            newHistory = nil
            accounts.set(serviceAccount: index, preimageHash: hash, value: nil)
        case 3 where history[1] < minHoldSlot:
            newHistory = [history[2], timeslot]
        default:
            state.hostResult(.HUH)
            return
        }

        try await accounts.set(serviceAccount: index, preimageHash: hash, length: length, value: newHistory)
        state.hostResult(.OK)
    }
}

/// Set the service's accumulation output hash
public class Yield: HostCall {
    public static var identifier: UInt8 {
        27
    }

    public let x: AccumulateResultContext

    public init(x: AccumulateResultContext) {
        self.x = x
    }

    public func _callImpl(config _: ProtocolConfigRef, state: VMState) async throws {
        let startAddr: UInt32 = state.readRegister(Registers.Index(raw: 7))
        let hash = try? state.readMemory(address: startAddr, length: 32)
        if let hash {
            state.writeRegister(Registers.Index(raw: 7), HostCallResultCode.OK.rawValue)
            x.yield = Data32(hash)!
        } else {
            throw VMInvocationsError.panic
        }
    }
}

/// Queue a requested preimage for integration after accumulation
public class Provide: HostCall {
    public static var identifier: UInt8 {
        28
    }

    public let x: AccumulateResultContext

    public init(x: AccumulateResultContext) {
        self.x = x
    }

    public func _callImpl(config _: ProtocolConfigRef, state: VMState) async throws {
        let (address, length): (UInt64, UInt64) = state.readRegister(Registers.Index(raw: 8), Registers.Index(raw: 9))
        guard length < UInt32.max - 1 else {
            state.hostResult(.HUH)
            return
        }

        let preimage = try state.hostData(address: address, length: length)
        let accounts = x.state.accounts.value
        guard let index = state.selectedService(7, caller: x.serviceIndex),
              try await accounts.get(serviceAccount: index) != nil
        else {
            state.hostResult(.WHO)
            return
        }

        let history = try await accounts.get(
            serviceAccount: index,
            preimageHash: Blake2b256.hash(preimage),
            length: UInt32(length),
        )
        guard let history, history.isEmpty else {
            state.hostResult(.HUH)
            return
        }

        let result = x.provide.insert(.init(service: index, preimage: preimage))
        state.hostResult(result.inserted ? .OK : .HUH)
    }
}
