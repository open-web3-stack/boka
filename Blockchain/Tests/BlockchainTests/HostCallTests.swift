@testable import Blockchain
import Foundation
import PolkaVM
import Testing
import Utils

struct HostCallTests {
    private let config = ProtocolConfigRef.tiny
    private let address: UInt64 = 0x10000
    private let code = Data([0, 0, 4, 51, 2, 1, 0, 9])

    private func machine(data: Data) throws -> VMStateInterpreter {
        try VMStateInterpreter(
            program: ProgramCode(code),
            pc: 0,
            registers: Registers(),
            gas: Gas(100_000),
            memory: GeneralMemory(
                pageMap: [(UInt32(address), 4096, true)],
                chunks: [(UInt32(address), data)],
            ),
        )
    }

    private func run(_ context: some InvocationContext, _ vm: VMStateInterpreter, _ call: UInt32, _ args: UInt64...) async -> UInt64 {
        for (offset, value) in args.enumerated() {
            vm.writeRegister(Registers.Index(raw: UInt8(7 + offset)), value)
        }

        let outcome = await context.dispatch(index: call, state: vm)
        guard case .continued = outcome else {
            Issue.record("Unexpected host-call outcome: \(outcome)")
            return 0
        }
        return vm.readRegister(Registers.Index(raw: 7))
    }

    private func makeRefineContext(accounts: State, lookupTimeslot: TimeslotIndex) -> RefineContext {
        var package = WorkPackage.dummy(config: config)
        package.context.lookupAnchor.timeslot = lookupTimeslot

        return RefineContext(
            config: config,
            context: .init(pvms: [:], exports: []),
            importSegments: [],
            exportSegmentOffset: 0,
            service: 1,
            serviceAccounts: accounts,
            workPackage: package,
            workItemIndex: 0,
            authorizerTrace: Data(),
        )
    }

    @Test
    func compiledHandleSurvivesModuleExpunge() async throws {
        let context = makeRefineContext(accounts: State.dummy(config: config), lookupTimeslot: 0)
        let vm = try machine(data: code)
        let length = UInt64(code.count)

        // Compile module 0 and start a machine at the second instruction.
        #expect(await run(context, vm, 9, 0, address, length) == 0)
        #expect(vm.getGas() == GasInt(100_000 - 1862 - 3))
        #expect(await run(context, vm, 10, 0, 1) == HostCallResultCode.HUH.rawValue)
        #expect(await run(context, vm, 10, 0, 3) == 0)

        // Removing the module leaves its handle reserved by the machine.
        #expect(await run(context, vm, 15, 1, 0) == 0)
        #expect(await run(context, vm, 10, 0, 0) == HostCallResultCode.WHO.rawValue)
        #expect(await run(context, vm, 9, 0, address, length) == 1)

        // Expunging the machine returns its PC and frees handle 0.
        #expect(await run(context, vm, 15, 0, 0) == 3)
        #expect(await run(context, vm, 9, 0, address, length) == 0)
    }

    @Test
    func compileHistoricalSlice() async throws {
        var accounts = State.dummy(config: config)
        let preimage = Data([0xFF]) + code
        let hash = Blake2b256.hash(preimage)

        accounts.set(serviceAccount: 1, account: ServiceAccount.dummy(config: config).toDetails())
        accounts.set(serviceAccount: 1, preimageHash: hash, value: preimage)
        try await accounts.set(serviceAccount: 1, preimageHash: hash, length: UInt32(preimage.count), value: [0])

        let context = makeRefineContext(accounts: accounts, lookupTimeslot: 0)
        let vm = try machine(data: hash.data)

        #expect(await run(context, vm, 9, 1, address, 1024, 1, .max) == 0)
        #expect(vm.getGas() == GasInt(100_000 - 1862 - 366))
        #expect(await run(context, vm, 9, 1, address, 1024, 1, 2) == HostCallResultCode.NONE.rawValue)

        try await accounts.set(serviceAccount: 1, preimageHash: hash, length: UInt32(preimage.count), value: [2, 4, 6])
        for slot: TimeslotIndex in 1 ... 7 {
            let context = makeRefineContext(accounts: accounts, lookupTimeslot: slot)
            let result = await run(context, vm, 9, 1, address, 1024, 1, .max)
            let available = [2, 3, 6, 7].contains(slot)
            #expect(result == (available ? 0 : HostCallResultCode.NONE.rawValue), "lookup slot \(slot)")
        }
    }

    private func makeAccumulateContext() -> AccumulateContext {
        var base = State.dummy(config: config)
        var account = ServiceAccount.dummy(config: config).toDetails()
        account.balance = Balance(10000)
        base.set(serviceAccount: 1, account: account)

        account.supervisor = 1
        account.supervisorBalance = Balance(100)
        base.set(serviceAccount: 2, account: account)

        let privileges = base.privilegedServices
        let state = AccumulateState(
            accounts: ServiceAccountsMutRef(base),
            validatorQueue: base.validatorQueue,
            authorizationQueue: base.authorizationQueue,
            manager: privileges.manager,
            assigners: privileges.assigners,
            designator: privileges.designator,
            registrar: privileges.registrar,
            alwaysAcc: [:],
            entropy: Data32(),
            executionMode: [],
        )

        let nextIndex = ServiceIndex(config.value.minPublicServiceIndex)
        let x = AccumulateResultContext(serviceIndex: 1, state: state, nextAccountIndex: nextIndex)
        let y = AccumulateResultContext(serviceIndex: 1, state: state.copy(), nextAccountIndex: nextIndex)
        return AccumulateContext(context: .init(x: x, y: y), config: config, timeslot: 1, inputs: [])
    }

    @Test
    func protectedBalancesAndImmediateTransfers() async throws {
        let context = makeAccumulateContext()
        let x = context.context.x
        let vm = try machine(data: Data(count: 128))

        // Move funds from the junior's supervisor balance to its regular balance.
        func transfer(_ amount: UInt64) async -> UInt64 {
            await run(context, vm, 22, 2, 2, 1, amount, 500, 0)
        }

        x.serviceIndex = 2
        #expect(await transfer(50) == HostCallResultCode.HUH.rawValue)

        x.serviceIndex = 1
        #expect(await transfer(101) == HostCallResultCode.CASH.rawValue)
        #expect(await transfer(50) == HostCallResultCode.OK.rawValue)
        #expect(vm.getGas() == GasInt(100_000 - 3 * 575))
        #expect(x.transfers.isEmpty)

        let junior = try await x.state.accounts.value.get(serviceAccount: 2)
        #expect(junior?.supervisorBalance == Balance(50))
        #expect(junior?.balance == Balance(10050))

        // A memo defers delivery and forwards the gas limit.
        #expect(await run(context, vm, 22, 2, 1, 3, 50, 500, address) == 0)
        #expect(vm.getGas() == GasInt(100_000 - 4 * 575 - 500))
        #expect(x.transfers.first?.destinationSupervisor == true)
        #expect(x.transfers.first?.sender == 2)
    }

    @Test
    func preimageHashAddressDoesNotWrap() async throws {
        let context = makeAccumulateContext()
        let vm = try machine(data: Blake2b256.hash(code).data)
        let invalidAddress = (UInt64(1) << 32) + address

        for call: UInt32 in [24, 25, 26] {
            vm.writeRegister(Registers.Index(raw: 7), UInt64.max)
            vm.writeRegister(Registers.Index(raw: 8), invalidAddress)
            vm.writeRegister(Registers.Index(raw: 9), code.count)
            let outcome = await context.dispatch(index: call, state: vm)
            guard case .exit(.panic(.trap)) = outcome else {
                Issue.record("Expected host call \(call) to panic, got \(outcome)")
                continue
            }
        }
    }

    @Test
    func preimageSelectionAndLengthPriority() async throws {
        let context = makeAccumulateContext()
        let x = context.context.x
        let vm = try machine(data: Blake2b256.hash(code).data + code)

        // Provide charges for the requested length before validating the arguments.
        vm.refundGas(Gas(10_000_000_000))
        for call: UInt32 in [24, 25, 26, 28] {
            #expect(await run(context, vm, call, .max, 0, UInt64(UInt32.max) - 1) == HostCallResultCode.HUH.rawValue)
        }

        let length = UInt64(code.count)
        #expect(await run(context, vm, 25, .max, address, length) == HostCallResultCode.OK.rawValue)
        #expect(await run(context, vm, 24, 1, address, length) == 0)

        #expect(await run(context, vm, 28, .max, address + 32, length) == HostCallResultCode.OK.rawValue)
        #expect(x.provide.contains(.init(service: 1, preimage: code)))

        #expect(await run(context, vm, 26, .max, address, length) == HostCallResultCode.OK.rawValue)
        #expect(await run(context, vm, 24, 1, address, length) == HostCallResultCode.NONE.rawValue)
    }
}
