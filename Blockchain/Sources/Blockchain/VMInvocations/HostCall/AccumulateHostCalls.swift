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

    public func _callImpl(config: ProtocolConfigRef, state: VMState) async throws {
        let regs: [UInt64] = state.readRegisters(in: 7 ..< 13)
        let old = x.state
        let manager = regs[0] == .max ? UInt64(old.manager) : regs[0]
        let designator = regs[2] == .max ? UInt64(old.designator) : regs[2]
        let registrar = regs[3] == .max ? UInt64(old.registrar) : regs[3]
        var assigners = old.assigners
        var permitted = manager == old.manager && (designator == old.designator || x.serviceIndex == old.designator)
            && (registrar == old.registrar || x.serviceIndex == old.registrar)
        if regs[1] != .max {
            let data = try state.hostData(address: regs[1], length: UInt64(assigners.count) * 4)
            for core in assigners.indices {
                let offset = data.startIndex + 4 * core
                let id = data[offset ..< offset + 4].decode(UInt32.self)
                if id != .max, id != assigners[core] {
                    if x.serviceIndex != assigners[core] { permitted = false }
                    assigners[core] = id
                }
            }
        }
        var alwaysAcc = old.alwaysAcc
        if regs[4] != .max {
            let (length, overflow) = regs[5].multipliedReportingOverflow(by: 12)
            guard !overflow else { throw VMInvocationsError.panic }
            let data = try state.hostData(address: regs[4], length: length)
            alwaysAcc = [:]
            for i in stride(from: data.startIndex, to: data.endIndex, by: 12) {
                let service = data[i ..< i + 4].decode(UInt32.self)
                guard alwaysAcc[service] == nil else { return state.hostResult(.HUH) }
                alwaysAcc[service] = Gas(data[i + 4 ..< i + 12].decode(UInt64.self))
            }
            permitted = permitted && alwaysAcc == old.alwaysAcc
        }
        guard x.serviceIndex == old.manager || permitted else { return state.hostResult(.HUH) }
        guard let manager = ServiceIndex(exactly: manager), let designator = ServiceIndex(exactly: designator),
              let registrar = ServiceIndex(exactly: registrar) else { return state.hostResult(.WHO) }
        x.state.manager = manager
        x.state.assigners = assigners
        x.state.designator = designator
        x.state.registrar = registrar
        x.state.alwaysAcc = alwaysAcc
        state.hostResult(.OK)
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
        let regs: [UInt64] = state.readRegisters(in: 8 ..< 11)
        let (desired, mode) = (regs[0], regs[1])
        let data = try state.hostData(address: regs[2], length: 60)
        let offset = data.startIndex
        let length = data[offset + 32 ..< offset + 36].decode(UInt32.self)
        guard length < UInt32.max - 1 else { return state.hostResult(.HUH) }
        let accounts = x.state.accounts
        guard let source = state.selectedService(7, caller: x.serviceIndex),
              var payer = try await accounts.value.get(serviceAccount: source) else { return state.hostResult(.WHO) }
        let gratis = Balance(data.suffix(8).decode(UInt64.self))
        let protected = mode & 1 != 0
        guard mode <= 3, gratis == Balance(0) || x.serviceIndex == x.state.manager,
              try await payer.permits(x.serviceIndex, for: source, in: accounts.value, supervisorOnly: protected)
        else { return state.hostResult(.HUH) }
        let creator = source == x.serviceIndex ? payer : try await accounts.value.get(serviceAccount: x.serviceIndex)
        guard let creator, let hash = Data32(data.prefix(32)) else { throw VMInvocationsError.panic }
        var account = ServiceAccount(
            version: 0, storage: [:], preimages: [:], lookup: [HashAndLength(hash: hash, length: length): []],
            codeHash: hash, supervisor: x.serviceIndex, supervisorCreationSlot: creator.createdAt,
            balance: Balance(0), supervisorBalance: Balance(0),
            minItemGas: Gas(data[offset + 36 ..< offset + 44].decode(UInt64.self)),
            minDeferredTransferGas: Gas(data[offset + 44 ..< offset + 52].decode(UInt64.self)),
            gratisStorage: gratis, createdAt: timeslot, lastAccAt: 0, parentService: x.serviceIndex,
        )
        let deposit = account.thresholdBalance(config: config)
        guard payer.debit(deposit, protected: protected), payer.totalBalance >= payer.thresholdBalance(config: config)
        else { return state.hostResult(.CASH) }
        if mode < 2 { account.balance = deposit } else { account.supervisorBalance = deposit }
        let reserved = x.serviceIndex == x.state.registrar && desired < config.value.minPublicServiceIndex
        let index = reserved ? ServiceIndex(desired) : x.nextAccountIndex
        if reserved, try await accounts.value.get(serviceAccount: index) != nil { return state.hostResult(.FULL) }
        accounts.set(serviceAccount: source, account: payer)
        try await accounts.addNew(serviceAccount: index, account: account)
        state.writeRegister(Registers.Index(raw: 7), index)
        if !reserved {
            let start = UInt32(config.value.minPublicServiceIndex)
            x.nextAccountIndex = try await AccumulateContext.check(
                i: start + (index - start + 42) % (UInt32.max - start - 255), accounts: accounts.toRef(), config: config,
            )
        }
    }
}

/// Change the supervisor and bind its current creation slot.
public class Supervisor: HostCall {
    public static var identifier: UInt8 { 29 }
    public let x: AccumulateResultContext

    public init(x: AccumulateResultContext) {
        self.x = x
    }

    public func _callImpl(config _: ProtocolConfigRef, state: VMState) async throws {
        let accounts = x.state.accounts
        guard let index = state.selectedService(7, caller: x.serviceIndex),
              let supervisor = state.selectedService(8, caller: x.serviceIndex),
              var account = try await accounts.value.get(serviceAccount: index),
              let next = try await accounts.value.get(serviceAccount: supervisor) else { return state.hostResult(.WHO) }
        guard try await account.effectiveSupervisor(of: index, in: accounts.value) == x.serviceIndex
        else { return state.hostResult(.HUH) }
        account.supervisor = supervisor
        account.supervisorCreationSlot = next.createdAt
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
        let regs: [UInt64] = state.readRegisters(in: 8 ..< 11)
        let hash = try state.hostData(address: regs[0], length: 32)
        let accounts = x.state.accounts
        guard let index = state.selectedService(7, caller: x.serviceIndex),
              var account = try await accounts.value.get(serviceAccount: index) else { return state.hostResult(.WHO) }
        guard try await account.permits(x.serviceIndex, for: index, in: accounts.value) else { return state.hostResult(.HUH) }
        account.codeHash = Data32(hash)!
        account.minItemGas = Gas(regs[1])
        account.minDeferredTransferGas = Gas(regs[2])
        accounts.set(serviceAccount: index, account: account)
        state.hostResult(.OK)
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

    public func call(config: ProtocolConfigRef, state: VMState) async -> ExecOutcome {
        state.consumeGas(gasCost(state: state))
        guard state.getGas() >= GasInt(0) else { return .exit(.outOfGas) }
        do {
            try await _callImpl(config: config, state: state)
            return state.getGas() < GasInt(0) ? .exit(.outOfGas) : .continued
        } catch {
            return .exit(.panic(.trap))
        }
    }

    public func _callImpl(config: ProtocolConfigRef, state: VMState) async throws {
        let regs: [UInt64] = state.readRegisters(in: 9 ..< 13)
        let (mode, amount, gas, offset) = (regs[0], Balance(regs[1]), Gas(regs[2]), regs[3])
        let memo = offset == 0 ? nil : try state.hostData(address: offset, length: UInt64(config.value.transferMemoSize))
        let accounts = x.state.accounts
        guard let source = state.selectedService(7, caller: x.serviceIndex),
              let destination = state.selectedService(8, caller: x.serviceIndex),
              var sender = try await accounts.value.get(serviceAccount: source),
              var recipient = source == destination ? sender : try await accounts.value.get(serviceAccount: destination)
        else { return state.hostResult(.WHO) }
        let protected = mode & 1 != 0
        guard mode <= 3, try await sender.permits(x.serviceIndex, for: source, in: accounts.value, supervisorOnly: protected)
        else { return state.hostResult(.HUH) }
        if memo == nil {
            guard source != destination || mode == 1 || mode == 2,
                  try await recipient.permits(x.serviceIndex, for: destination, in: accounts.value)
            else { return state.hostResult(.HUH) }
        } else if gas < recipient.minDeferredTransferGas {
            return state.hostResult(.LOW)
        }
        guard sender.debit(amount, protected: protected) else { return state.hostResult(.CASH) }
        if memo == nil {
            if source == destination { recipient = sender }
            if mode < 2 { recipient.balance += amount } else { recipient.supervisorBalance += amount }
            if source == destination { sender = recipient }
        }
        guard sender.totalBalance >= sender.thresholdBalance(config: config) else { return state.hostResult(.CASH) }
        if let memo {
            // Forward gas only for successful deferred transfers.
            state.consumeGas(gas)
            guard state.getGas() >= GasInt(0) else { return }
            x.transfers.append(DeferredTransfers(
                sender: source, destination: destination, destinationSupervisor: mode >= 2,
                amount: amount, memo: Data128(memo)!, gasLimit: gas,
            ))
        } else if source != destination {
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

    public func _callImpl(config: ProtocolConfigRef, state: VMState) async throws {
        let raw: UInt64 = state.readRegister(Registers.Index(raw: 7))
        let accounts = x.state.accounts
        guard let index = ServiceIndex(exactly: raw), let account = try await accounts.value.get(serviceAccount: index)
        else { return state.hostResult(.WHO) }
        guard index != x.serviceIndex, account.itemsCount == 0, account.createdAt != timeslot,
              account.supervisor == x.serviceIndex, var caller = try await accounts.value.get(serviceAccount: x.serviceIndex),
              account.supervisorCreationSlot == caller.createdAt else { return state.hostResult(.HUH) }
        caller.balance += account.totalBalance
        try await accounts.remove(serviceAccount: index)
        accounts.set(serviceAccount: x.serviceIndex, account: caller)
        state.hostResult(.OK)
    }
}

private extension AccumulateResultContext {
    func preimageRequest(state vm: VMState) async throws -> (index: ServiceIndex, account: ServiceAccountDetails, hash: Data32, length: UInt32)? {
        let (address, length): (UInt64, UInt64) = vm.readRegister(Registers.Index(raw: 8), Registers.Index(raw: 9))
        guard length < UInt32.max - 1 else {
            vm.hostResult(.HUH)
            return nil
        }
        guard let data = try? vm.readMemory(address: address, length: 32), let hash = Data32(data) else {
            throw VMInvocationsError.panic
        }
        guard let index = vm.selectedService(7, caller: serviceIndex),
              let account = try await state.accounts.value.get(serviceAccount: index) else {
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
        guard let request = try await x.preimageRequest(state: state) else { return }
        let lookupHistory = try await x.state.accounts.value.get(
            serviceAccount: request.index, preimageHash: request.hash, length: request.length,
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
        guard let request = try await x.preimageRequest(state: state) else { return }
        let accounts = x.state.accounts
        let (index, hash, length) = (request.index, request.hash, request.length)
        guard try await request.account.permits(x.serviceIndex, for: index, in: accounts.value) else { return state.hostResult(.HUH) }
        let history = try await accounts.value.get(serviceAccount: index, preimageHash: hash, length: length)
        var next = history ?? []
        if history != nil {
            guard next.count == 2 else { return state.hostResult(.HUH) }
            try next.append(timeslot)
        }
        var account = request.account
        guard account.updateFootprintPreimage(oldValue: history, newValue: next, length: length),
              account.totalBalance >= account.thresholdBalance(config: config) else { return state.hostResult(.FULL) }
        try await accounts.set(serviceAccount: index, preimageHash: hash, length: length, value: next)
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
        guard let request = try await x.preimageRequest(state: state) else { return }
        let accounts = x.state.accounts
        let (index, hash, length) = (request.index, request.hash, request.length)
        guard try await request.account.permits(x.serviceIndex, for: index, in: accounts.value) else { return state.hostResult(.HUH) }
        let history = try await accounts.value.get(serviceAccount: index, preimageHash: hash, length: length)
        guard let history else { return state.hostResult(.HUH) }
        let expired = history.count >= 2 && Int(history[1]) < Int(timeslot) - config.value.preimagePurgePeriod
        let next: StateKeys.ServiceAccountLookupKey.Value?
        switch history.count {
        case 0: next = nil
        case 1: next = [history[0], timeslot]
        case 2 where expired:
            next = nil
            accounts.set(serviceAccount: index, preimageHash: hash, value: nil)
        case 3 where expired: next = [history[2], timeslot]
        default: return state.hostResult(.HUH)
        }
        try await accounts.set(serviceAccount: index, preimageHash: hash, length: length, value: next)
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
        guard length < UInt32.max - 1 else { return state.hostResult(.HUH) }
        let preimage = try state.hostData(address: address, length: length)
        let accounts = x.state.accounts.value
        guard let index = state.selectedService(7, caller: x.serviceIndex), try await accounts.get(serviceAccount: index) != nil
        else { return state.hostResult(.WHO) }
        let lookup = try await accounts.get(serviceAccount: index, preimageHash: Blake2b256.hash(preimage), length: UInt32(length))
        guard lookup?.isEmpty == true, x.provide.insert(.init(service: index, preimage: preimage)).inserted
        else { return state.hostResult(.HUH) }
        state.hostResult(.OK)
    }
}
