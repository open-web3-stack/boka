@testable import Blockchain
import Codec
import Foundation
import Testing
import Utils

struct AccumulationCoreTests {
    private let config = ProtocolConfigRef.tiny

    @Test
    func accumulationInputRoundTripsOperandTupleVariant() throws {
        let operand = OperandTuple(
            packageHash: data32(1),
            segmentRoot: data32(2),
            authorizerHash: data32(3),
            payloadHash: data32(4),
            gasLimit: Gas(50),
            workResult: WorkResult(.success(Data([5, 6]))),
            authorizerTrace: Data([7, 8]),
        )

        let decoded = try JamDecoder.decode(
            AccumulationInput.self,
            from: JamEncoder.encode(AccumulationInput(operandTuple: operand)),
        )

        #expect(decoded.inputType == .operandTuple)
        #expect(decoded.deferredTransfers == nil)
        #expect(decoded.operandTuple?.packageHash == operand.packageHash)
        #expect(decoded.operandTuple?.segmentRoot == operand.segmentRoot)
        #expect(decoded.operandTuple?.authorizerHash == operand.authorizerHash)
        #expect(decoded.operandTuple?.payloadHash == operand.payloadHash)
        #expect(decoded.operandTuple?.gasLimit == operand.gasLimit)
        #expect(decoded.operandTuple?.workResult == operand.workResult)
        #expect(decoded.operandTuple?.authorizerTrace == operand.authorizerTrace)
    }

    @Test
    func accumulationInputRoundTripsDeferredTransfersVariant() throws {
        let transfers = DeferredTransfers(
            sender: 1,
            destination: 2,
            destinationSupervisor: true,
            amount: Balance(300),
            memo: data128(4),
            gasLimit: Gas(500),
        )

        let decoded = try JamDecoder.decode(
            AccumulationInput.self,
            from: JamEncoder.encode(AccumulationInput(deferredTransfers: transfers)),
        )

        #expect(decoded.inputType == .deferredTransfers)
        #expect(decoded.operandTuple == nil)
        #expect(decoded.deferredTransfers?.sender == transfers.sender)
        #expect(decoded.deferredTransfers?.destination == transfers.destination)
        #expect(decoded.deferredTransfers?.destinationSupervisor == true)
        #expect(decoded.deferredTransfers?.amount == transfers.amount)
        #expect(decoded.deferredTransfers?.memo == transfers.memo)
        #expect(decoded.deferredTransfers?.gasLimit == transfers.gasLimit)
    }

    @Test
    func accumulationInputRejectsUnknownVariant() throws {
        #expect(throws: DecodingError.self) {
            _ = try JamDecoder.decode(AccumulationInput.self, from: JamEncoder.encode(UInt(2)))
        }
    }

    @Test
    func transferPartitionRespectsSupervisorCreationSlotAndOrder() async throws {
        var accounts = State.dummy(config: config)
        var supervisor = ServiceAccount.dummy(config: config).toDetails()
        supervisor.supervisor = 1
        supervisor.createdAt = 10
        accounts.set(serviceAccount: 1, account: supervisor)

        var junior = ServiceAccount.dummy(config: config).toDetails()
        junior.supervisor = 1
        junior.supervisorCreationSlot = 10
        accounts.set(serviceAccount: 2, account: junior)

        let transfers = [ServiceIndex(2), 1, 2].map { destination in
            DeferredTransfers(
                sender: 3,
                destination: destination,
                destinationSupervisor: false,
                amount: Balance(1),
                memo: Data128(),
                gasLimit: Gas(1),
            )
        }

        let first = try await State.partitionTransfers(transfers, services: [], accounts: accounts)
        #expect(first.ready.map(\.destination) == [2, 2])
        #expect(first.queued.map(\.destination) == [1])

        let second = try await State.partitionTransfers(transfers, services: [1], accounts: accounts)
        #expect(second.ready.map(\.destination) == [1])
        #expect(second.queued.map(\.destination) == [2, 2])

        supervisor.createdAt = 11
        accounts.set(serviceAccount: 1, account: supervisor)
        let recreated = try await State.partitionTransfers(transfers, services: [1], accounts: accounts)
        #expect(recreated.ready.map(\.destination) == [2, 1, 2])
        #expect(recreated.queued.isEmpty)
    }

    @Test
    func footprintOverflowDoesNotMutateAccount() {
        var account = ServiceAccount.dummy(config: config).toDetails()
        account.totalByteLength = .max
        let key = Data([1])
        let value = Data([2])

        let storageBytes = account.updateFootprintStorage(key: key, oldValue: nil, newValue: value)
        let requestBytes = account.updateFootprintPreimage(oldValue: nil, newValue: [], length: 1)
        #expect(!storageBytes && !requestBytes)
        #expect(account.itemsCount == 0)
        #expect(account.totalByteLength == .max)

        account.totalByteLength = 0
        account.itemsCount = .max
        let storageItems = account.updateFootprintStorage(key: key, oldValue: nil, newValue: value)
        let requestItems = account.updateFootprintPreimage(oldValue: nil, newValue: [], length: 1)
        #expect(!storageItems && !requestItems)
        #expect(account.itemsCount == .max)
        #expect(account.totalByteLength == 0)
    }

    @Test
    func accountChangesRejectDuplicateNewAccounts() {
        var first = AccountChanges()
        first.addNewAccount(index: 10, account: ServiceAccount.dummy(config: config))

        var second = AccountChanges()
        second.addNewAccount(index: 10, account: ServiceAccount.dummy(config: config))

        expectAccumulationError(.duplicatedNewService) {
            try first.checkAndMerge(with: second)
        }
    }

    @Test
    func accountChangesRejectDuplicateAlteredAccounts() {
        var first = AccountChanges()
        first.addStorageUpdate(index: 11, key: Data([1]), value: Data([2]))

        var second = AccountChanges()
        second.addPreimageUpdate(index: 11, hash: data32(3), value: Data([4]))

        expectAccumulationError(.duplicatedContributionToService) {
            try first.checkAndMerge(with: second)
        }
    }

    @Test
    func accountChangesRejectDuplicateRemovedAccounts() {
        var first = AccountChanges()
        first.addRemovedAccount(index: 12)

        var second = AccountChanges()
        second.addRemovedAccount(index: 12)

        expectAccumulationError(.duplicatedRemovedService) {
            try first.checkAndMerge(with: second)
        }
    }

    @Test
    func accountChangesMergeIndependentUpdatesInOrder() throws {
        var first = AccountChanges()
        first.addNewAccount(index: 20, account: ServiceAccount.dummy(config: config))
        first.addStorageUpdate(index: 21, key: Data([1]), value: Data([2]))

        var second = AccountChanges()
        second.addRemovedAccount(index: 22)
        second.addPreimageUpdate(index: 23, hash: data32(3), value: Data([4]))

        try first.checkAndMerge(with: second)

        #expect(Set(first.newAccounts.keys) == [20])
        #expect(first.altered == [21, 23])
        #expect(first.removed == [22])
        #expect(first.updates.count == 4)
    }

    @Test
    func accountChangesApplyAddsAndUpdatesServiceData() async throws {
        var state = State.dummy(config: config)
        var existing = ServiceAccount.dummy(config: config).toDetails()
        existing.balance = Balance(100)
        state.set(serviceAccount: 31, account: existing)
        let accounts = ServiceAccountsMutRef(state)

        var newAccount = ServiceAccount.dummy(config: config)
        newAccount.storage[Data([1])] = Data([2, 3])
        newAccount.preimages[data32(4)] = Data([5, 6])

        var updated = existing
        updated.balance = Balance(250)
        let lookupHistory: StateKeys.ServiceAccountLookupKey.Value = [9]

        var changes = AccountChanges()
        changes.addNewAccount(index: 30, account: newAccount)
        changes.addAccountUpdate(index: 31, account: updated)
        changes.addStorageUpdate(index: 31, key: Data([7]), value: Data([8]))
        changes.addPreimageUpdate(index: 31, hash: data32(9), value: Data([10]))
        changes.addLookupUpdate(index: 31, hash: data32(9), length: 1, value: lookupHistory)

        try await changes.apply(to: accounts)

        let added = try await accounts.value.get(serviceAccount: 30)
        #expect(added?.codeHash == newAccount.codeHash)
        #expect(try await accounts.value.get(serviceAccount: 30, storageKey: Data([1])) == Data([2, 3]))
        #expect(try await accounts.value.get(serviceAccount: 30, preimageHash: data32(4)) == Data([5, 6]))

        #expect(try await accounts.value.get(serviceAccount: 31)?.balance == Balance(250))
        #expect(try await accounts.value.get(serviceAccount: 31, storageKey: Data([7])) == Data([8]))
        #expect(try await accounts.value.get(serviceAccount: 31, preimageHash: data32(9)) == Data([10]))
        #expect(try await accounts.value.get(serviceAccount: 31, preimageHash: data32(9), length: 1) == lookupHistory)
    }

    @Test
    func precheckedStorageSetMatchesGenericSetFootprint() async throws {
        let serviceIndex = ServiceIndex(32)
        let key = Data([1, 2, 3])
        let oldValue = Data([4, 5])
        let newValue = Data([6, 7, 8, 9])

        var account = ServiceAccount.dummy(config: config).toDetails()
        account.balance = Balance(10_000)

        var genericState = State.dummy(config: config)
        genericState.set(serviceAccount: serviceIndex, account: account)
        try await genericState.set(serviceAccount: serviceIndex, storageKey: key, value: oldValue)

        var precheckedState = State.dummy(config: config)
        precheckedState.set(serviceAccount: serviceIndex, account: account)
        try await precheckedState.set(serviceAccount: serviceIndex, storageKey: key, value: oldValue)

        try await genericState.set(serviceAccount: serviceIndex, storageKey: key, value: newValue)

        let previousValue = try await precheckedState.get(serviceAccount: serviceIndex, storageKey: key)
        guard var updatedAccount = try await precheckedState.get(serviceAccount: serviceIndex) else {
            Issue.record("Expected service account to exist")
            return
        }
        updatedAccount.updateFootprintStorage(key: key, oldValue: previousValue, newValue: newValue)
        precheckedState.set(
            serviceAccount: serviceIndex,
            storageKey: key,
            value: newValue,
            updatedAccount: updatedAccount,
        )

        let precheckedValue = try await precheckedState.get(serviceAccount: serviceIndex, storageKey: key)
        let precheckedAccount = try await precheckedState.get(serviceAccount: serviceIndex)
        let genericAccount = try await genericState.get(serviceAccount: serviceIndex)

        #expect(precheckedValue == newValue)
        #expect(precheckedAccount == genericAccount)
    }

    @Test
    func accountChangesApplyRemovesEarlierUpdatesForEjectedService() async throws {
        var state = State.dummy(config: config)
        state.set(serviceAccount: 32, account: ServiceAccount.dummy(config: config).toDetails())
        let accounts = ServiceAccountsMutRef(state)

        var changes = AccountChanges()
        changes.addNewAccount(index: 32, account: ServiceAccount.dummy(config: config))
        changes.addAccountUpdate(index: 32, account: ServiceAccount.dummy(config: config).toDetails())
        changes.addStorageUpdate(index: 32, key: Data([1]), value: Data([2]))
        changes.addPreimageUpdate(index: 32, hash: data32(3), value: Data([4]))
        changes.addLookupUpdate(index: 32, hash: data32(3), length: 1, value: [5])
        changes.addRemovedAccount(index: 32)

        try await changes.apply(to: accounts)

        #expect(try await accounts.value.get(serviceAccount: 32) == nil)
        #expect(try await accounts.value.get(serviceAccount: 32, storageKey: Data([1])) == nil)
        #expect(try await accounts.value.get(serviceAccount: 32, preimageHash: data32(3)) == nil)
        #expect(try await accounts.value.get(serviceAccount: 32, preimageHash: data32(3), length: 1) == nil)
    }

    private func expectAccumulationError(
        _ expected: AccumulationError,
        operation: () throws -> Void,
    ) {
        do {
            try operation()
            Issue.record("Expected \(expected)")
        } catch let error as AccumulationError {
            #expect(error == expected)
        } catch {
            Issue.record("Expected \(expected), got \(error)")
        }
    }
}
