import Codec
import PolkaVM
import TracingUtils
import Utils

private let logger = Logger(label: "Accumulation")

extension Accumulation {
    /// single-service accumulate function ∆1
    private static func singleAccumulate(
        config: ProtocolConfigRef,
        state: AccumulateState,
        transfers: [DeferredTransfers],
        workReports: [WorkReport],
        service: ServiceIndex,
        alwaysAcc: [ServiceIndex: Gas],
        timeslot: TimeslotIndex,
    ) async throws -> (ServiceIndex, AccumulationResult) {
        var gas = Gas(0)
        var arguments: [AccumulationInput] = []

        gas += alwaysAcc[service] ?? Gas(0)

        for transfer in transfers where transfer.destination == service {
            gas += transfer.gasLimit
            // i_T
            arguments.append(AccumulationInput(deferredTransfers: transfer))
        }

        for report in workReports {
            for digest in report.digests where digest.serviceIndex == service {
                gas += digest.gasLimit
                // i_U
                arguments.append(AccumulationInput(operandTuple: OperandTuple(
                    packageHash: report.packageSpecification.workPackageHash,
                    segmentRoot: report.packageSpecification.segmentRoot,
                    authorizerHash: report.authorizerHash,
                    payloadHash: digest.payloadHash,
                    gasLimit: digest.gasLimit,
                    workResult: digest.result,
                    authorizerTrace: report.authorizerTrace,
                )))
            }
        }

        logger.debug("[∆1] service: \(service), arguments: \(arguments)")

        let result = try await accumulate(
            config: config,
            state: state,
            serviceIndex: service,
            gas: gas,
            arguments: arguments,
            timeslot: timeslot,
        )

        logger.debug("[∆1] service: \(service), gasUsed: \(result.gasUsed), commitment: \(String(describing: result.commitment))")

        return (service, result)
    }

    /// parallelized accumulate function ∆*
    private func parallelizedAccumulate(
        config: ProtocolConfigRef,
        state: AccumulateState,
        services: Set<ServiceIndex>,
        transfers: [DeferredTransfers],
        workReports: [WorkReport],
        alwaysAcc: [ServiceIndex: Gas],
        timeslot: TimeslotIndex,
    ) async throws -> ParallelAccumulationOutput {
        var gasUsed: [(serviceIndex: ServiceIndex, gas: Gas)] = []
        var commitments = Set<Commitment>()
        var currentState = state
        var servicePreimageSet = Set<ServicePreimagePair>()

        logger.debug("[∆*] services to accumulate: \(services)")

        let batchState = currentState

        batchState.accounts.clearRecordedChanges()

        // parallel accumulate
        let batchResults = try await withThrowingTaskGroup(
            of: (ServiceIndex, AccumulationResult).self,
            returning: [(ServiceIndex, AccumulationResult)].self,
        ) { group in
            for service in services {
                group.addTask { [batchState] in
                    return try await Self.singleAccumulate(
                        config: config,
                        state: batchState.copy(),
                        transfers: transfers,
                        workReports: workReports,
                        service: service,
                        alwaysAcc: alwaysAcc,
                        timeslot: timeslot,
                    )
                }
            }

            var results: [(ServiceIndex, AccumulationResult)] = []
            for try await result in group {
                results.append(result)
            }
            return results.sorted { $0.0 < $1.0 }
        }

        // Only a service and its effective supervisor may modify an existing account.
        // Resolve conflicts against the original results, before discarding any of them.
        var supervisedChanges = Set<ServiceIndex>()
        for (service, output) in batchResults {
            let changes = output.state.accounts.changes
            for index in changes.altered where index != service && changes.newAccounts[index] == nil {
                supervisedChanges.insert(index)
            }
            supervisedChanges.formUnion(changes.removed)
        }

        var batchAccountChanges = AccountChanges()
        var newTransfers: [DeferredTransfers] = []
        var accepted: [(ServiceIndex, AccumulationResult)] = []

        for (service, output) in batchResults {
            // Gas and preimages still count when a supervisor overrides the junior's changes.
            gasUsed.append((service, output.gasUsed))
            servicePreimageSet.formUnion(output.provide)

            let changes = output.state.accounts.changes
            if supervisedChanges.contains(service), changes.altered.contains(service) {
                continue
            }

            accepted.append((service, output))
            if let commitment = output.commitment {
                commitments.insert(Commitment(service: service, hash: commitment))
            }
            newTransfers.append(contentsOf: output.transfers)
            try batchAccountChanges.checkAndMerge(with: changes)
        }

        Self.mergePrivilegedUpdates(into: &currentState, from: accepted)
        try await batchAccountChanges.apply(to: currentState.accounts)
        try await preimageIntegration(
            servicePreimageSet: servicePreimageSet,
            accounts: currentState.accounts,
            timeslot: timeslot,
        )

        return ParallelAccumulationOutput(
            state: currentState,
            transfers: newTransfers,
            commitments: commitments,
            gasUsed: gasUsed,
        )
    }

    static func mergePrivilegedUpdates(
        into currentState: inout AccumulateState,
        from batchResults: [(ServiceIndex, AccumulationResult)],
    ) {
        let initialManager = currentState.manager
        let initialDesignator = currentState.designator
        let initialRegistrar = currentState.registrar
        let initialAssigners = currentState.assigners

        for (service, singleOutput) in batchResults {
            // a' - New assigners
            for index in initialAssigners.indices where initialAssigners[index] == service {
                var temp = currentState.assigners
                temp[index] = singleOutput.state.assigners[index]
                currentState.assigners = temp
            }
            // v' - New designator
            if service == initialDesignator {
                currentState.designator = singleOutput.state.designator
            }
            // r' - New registrar
            if service == initialRegistrar {
                currentState.registrar = singleOutput.state.registrar
            }

            // i' - Current designator service can update validator queue
            if service == initialDesignator {
                currentState.validatorQueue = singleOutput.state.validatorQueue
            }
            // q' - Current assigners update authorization queue
            for index in initialAssigners.indices where initialAssigners[index] == service {
                currentState.authorizationQueue[index] = singleOutput.state.authorizationQueue[index]
            }
        }

        // manager's changes override service's changes
        if let managerResult = batchResults.first(where: { $0.0 == initialManager })?.1 {
            // m' - manager always writes
            currentState.manager = managerResult.state.manager
            // z' - alwaysAcc always writes
            currentState.alwaysAcc = managerResult.state.alwaysAcc
            // a'[c] - if manager changed assigner for core c from initial, use manager's value
            for index in initialAssigners.indices where initialAssigners[index] != managerResult.state.assigners[index] {
                currentState.assigners[index] = managerResult.state.assigners[index]
            }
            // v' - if manager changed designator from initial, use manager's value
            if initialDesignator != managerResult.state.designator {
                currentState.designator = managerResult.state.designator
            }
            // r' - if manager changed registrar from initial, use manager's value
            if initialRegistrar != managerResult.state.registrar {
                currentState.registrar = managerResult.state.registrar
            }
        }
    }

    /// Preserve transfer order while keeping a junior and its supervisor out of the same transfer batch.
    static func partitionTransfers(
        _ transfers: [DeferredTransfers],
        services: Set<ServiceIndex>,
        accounts: ServiceAccounts,
    ) async throws -> (ready: [DeferredTransfers], queued: [DeferredTransfers]) {
        var ready: [DeferredTransfers] = []
        var queued: [DeferredTransfers] = []
        var recipients = Set<ServiceIndex>()
        var supervisors = Set<ServiceIndex>()

        for transfer in transfers {
            let id = transfer.destination
            guard let account = try await accounts.get(serviceAccount: id) else {
                ready.append(transfer)
                continue
            }

            let supervisor = try await account.effectiveSupervisor(of: id, in: accounts)
            let isJunior = supervisor != id
            let supervisorAccumulates = isJunior && (services.contains(supervisor) || recipients.contains(supervisor))

            if supervisors.contains(id) || supervisorAccumulates {
                queued.append(transfer)
                continue
            }

            ready.append(transfer)
            recipients.insert(id)
            if isJunior {
                supervisors.insert(supervisor)
            }
        }
        return (ready, queued)
    }

    /// outer accumulate function ∆+
    private func outerAccumulate(
        config: ProtocolConfigRef,
        state: AccumulateState,
        transfers: [DeferredTransfers],
        workReports: [WorkReport],
        alwaysAcc: [ServiceIndex: Gas],
        gasLimit: Gas,
        timeslot: TimeslotIndex,
    ) async throws -> AccumulationOutput {
        var i = 0
        var sumGasRequired = transfers.reduce(Gas(0)) { $0 + $1.gasLimit }
            + alwaysAcc.values.reduce(Gas(0), +)

        for report in workReports {
            var canAccumulate = true
            for digest in report.digests {
                if digest.gasLimit + sumGasRequired > gasLimit {
                    canAccumulate = false
                    break
                }
                sumGasRequired += digest.gasLimit
            }
            if canAccumulate {
                i += 1
            } else {
                break
            }
        }

        let reports = Array(workReports.prefix(i))
        var services = Set(alwaysAcc.keys)
        for report in reports {
            services.formUnion(report.digests.lazy.map(\.serviceIndex))
        }

        let (ready, queued) = try await Self.partitionTransfers(
            transfers,
            services: services,
            accounts: state.accounts.value,
        )
        services.formUnion(ready.lazy.map(\.destination))

        let n = i + ready.count + alwaysAcc.count
        if n == 0 {
            return AccumulationOutput(
                numAccumulated: 0,
                state: state,
                commitments: Set(),
                gasUsed: [],
                processedTransfers: [],
            )
        } else {
            logger.debug("[∆+] can accumulate until index: \(i)")

            let parallelOutput = try await parallelizedAccumulate(
                config: config,
                state: state,
                services: services,
                transfers: ready,
                workReports: reports,
                alwaysAcc: alwaysAcc,
                timeslot: timeslot,
            )
            let parallelGasUsed = parallelOutput.gasUsed.reduce(Gas(0)) { $0 + $1.gas }
            let transfersGas = parallelOutput.transfers.reduce(Gas(0)) { $0 + $1.gasLimit }
            let outerOutput = try await outerAccumulate(
                config: config,
                state: parallelOutput.state,
                transfers: queued + parallelOutput.transfers,
                workReports: Array(workReports[i ..< workReports.count]),
                alwaysAcc: [:],
                gasLimit: gasLimit + transfersGas - parallelGasUsed,
                timeslot: timeslot,
            )
            return AccumulationOutput(
                numAccumulated: i + outerOutput.numAccumulated,
                state: outerOutput.state,
                commitments: parallelOutput.commitments.union(outerOutput.commitments),
                gasUsed: parallelOutput.gasUsed + outerOutput.gasUsed,
                processedTransfers: ready + outerOutput.processedTransfers,
            )
        }
    }

    // I: preimage integration function
    private func preimageIntegration(
        servicePreimageSet: Set<ServicePreimagePair>,
        accounts: ServiceAccountsMutRef,
        timeslot: TimeslotIndex,
    ) async throws {
        for item in servicePreimageSet {
            let serviceIndex = item.serviceIndex
            let preimage = item.preimage
            let preimageHash = Blake2b256.hash(preimage)
            guard let lookupHistory = try await accounts.value.get(
                serviceAccount: serviceIndex,
                preimageHash: preimageHash,
                length: UInt32(preimage.count),
            ) else {
                continue
            }

            if lookupHistory.isEmpty {
                try await accounts.set(
                    serviceAccount: serviceIndex,
                    preimageHash: preimageHash,
                    length: UInt32(preimage.count),
                    value: [timeslot],
                )
                accounts.set(serviceAccount: serviceIndex, preimageHash: preimageHash, value: preimage)
            }
        }
    }

    /// accumulate execution
    private func execution(
        config: ProtocolConfigRef,
        workReports: [WorkReport],
        state: AccumulateState,
        timeslot: TimeslotIndex,
    ) async throws -> AccumulationOutput {
        let sumPrivilegedGas = privilegedServices.alwaysAcc.values.reduce(Gas(0)) { $0 + $1.value }
        let minTotalGas = config.value.workReportAccumulationGas * Gas(config.value.totalNumberOfCores) + sumPrivilegedGas
        let gasLimit = max(config.value.totalAccumulationGas, minTotalGas)

        return try await outerAccumulate(
            config: config,
            state: state,
            transfers: [],
            workReports: workReports,
            alwaysAcc: privilegedServices.alwaysAcc,
            gasLimit: gasLimit,
            timeslot: timeslot,
        )
    }

    private func editQueue(items: inout [AccumulationQueueItem], accumulatedPackages: Set<Data32>) {
        items = items.filter { !accumulatedPackages.contains($0.workReport.packageSpecification.workPackageHash) }

        for i in items.indices {
            items[i].dependencies.subtract(accumulatedPackages)
        }
    }

    // Q: provides the sequence of work-reports which are accumulatable given queue items
    private func getAccumulatables(items: inout [AccumulationQueueItem]) -> [WorkReport] {
        let noDepsReports = items.filter(\.dependencies.isEmpty).map(\.workReport)
        if noDepsReports.isEmpty {
            return []
        } else {
            editQueue(items: &items, accumulatedPackages: Set(noDepsReports.map(\.packageSpecification.workPackageHash)))
            return noDepsReports + getAccumulatables(items: &items)
        }
    }

    /// newly available work-reports, W, are partitioned into two sequences based on the condition of having zero prerequisite work-reports
    private func partitionWorkReports(
        availableReports: [WorkReport],
    ) -> (zeroPrereqReports: [WorkReport], newQueueItems: [AccumulationQueueItem]) {
        let zeroPrereqReports = availableReports.filter { report in
            report.refinementContext.prerequisiteWorkPackages.isEmpty && report.lookup.isEmpty
        }

        let queuedReports = availableReports.filter { !zeroPrereqReports.contains($0) }

        var newQueueItems: [AccumulationQueueItem] = []
        for report in queuedReports {
            newQueueItems.append(.init(
                workReport: report,
                dependencies: report.refinementContext.prerequisiteWorkPackages.union(report.lookup.keys),
            ))
        }

        editQueue(
            items: &newQueueItems,
            accumulatedPackages: Set(accumulationHistory.array.reduce(into: Set<Data32>()) { $0.formUnion($1.array) }),
        )

        return (zeroPrereqReports, newQueueItems)
    }

    /// get all the work reports that can be accumulated in this block
    private func getAllAccumulatableReports(
        availableReports: [WorkReport],
        index: Int,
    ) -> (accumulatableReports: [WorkReport], newQueueItems: [AccumulationQueueItem]) {
        let (zeroPrereqReports, newQueueItems) = partitionWorkReports(availableReports: availableReports)

        let rightQueueItems = accumulationQueue.array[index...]
        let leftQueueItems = accumulationQueue.array[0 ..< index]
        var allQueueItems = rightQueueItems.flatMap(\.self) + leftQueueItems.flatMap(\.self) + newQueueItems

        editQueue(items: &allQueueItems, accumulatedPackages: Set(zeroPrereqReports.map(\.packageSpecification.workPackageHash)))

        return (zeroPrereqReports + getAccumulatables(items: &allQueueItems), newQueueItems)
    }

    /// Accumulate execution, state integration and deferred transfers
    public mutating func update(
        config: ProtocolConfigRef,
        availableReports: [WorkReport],
        timeslot: TimeslotIndex,
        prevTimeslot: TimeslotIndex,
        entropy: Data32,
        executionMode: ExecutionMode = [],
    ) async throws -> (root: Data32, [Commitment], AccumulationStats) {
        let index = Int(timeslot) %% config.value.epochLength

        logger.debug("available reports (\(availableReports.count)): \(availableReports.map(\.packageSpecification.workPackageHash))")

        var (accumulatableReports, newQueueItems) = getAllAccumulatableReports(
            availableReports: availableReports,
            index: index,
        )

        logger.debug("accumulatable reports: \(accumulatableReports.map(\.packageSpecification.workPackageHash))")

        let accountsMutRef = ServiceAccountsMutRef(self)

        let initialAccState = AccumulateState(
            accounts: accountsMutRef,
            validatorQueue: validatorQueue,
            authorizationQueue: authorizationQueue,
            manager: privilegedServices.manager,
            assigners: privilegedServices.assigners,
            designator: privilegedServices.designator,
            registrar: privilegedServices.registrar,
            alwaysAcc: privilegedServices.alwaysAcc,
            entropy: entropy,
            executionMode: executionMode,
        )

        let accumulateOutput = try await execution(
            config: config,
            workReports: accumulatableReports,
            state: initialAccState,
            timeslot: timeslot,
        )

        self = accumulateOutput.state.accounts.value as! Self

        // update non-accounts state after accounts updated
        authorizationQueue = accumulateOutput.state.authorizationQueue
        validatorQueue = accumulateOutput.state.validatorQueue
        privilegedServices = PrivilegedServices(
            manager: accumulateOutput.state.manager,
            assigners: accumulateOutput.state.assigners,
            designator: accumulateOutput.state.designator,
            registrar: accumulateOutput.state.registrar,
            alwaysAcc: accumulateOutput.state.alwaysAcc,
        )

        // update accumulation history
        let accumulated: [WorkReport] = Array(accumulatableReports[0 ..< accumulateOutput.numAccumulated])
        let newHistoryItem = Set(accumulated.map(\.packageSpecification.workPackageHash))
        for i in 0 ..< config.value.epochLength {
            if i == config.value.epochLength - 1 {
                accumulationHistory[i] = .init(newHistoryItem)
            } else {
                accumulationHistory[i] = accumulationHistory[i + 1]
            }
        }

        // update accumulation queue
        for i in 0 ..< config.value.epochLength {
            let queueIdx = (index - i) %% config.value.epochLength
            if i == 0 {
                editQueue(items: &newQueueItems, accumulatedPackages: newHistoryItem)
                accumulationQueue[queueIdx] = newQueueItems
            } else if i >= 1, i < timeslot - prevTimeslot {
                accumulationQueue[queueIdx] = []
            } else {
                editQueue(items: &accumulationQueue[queueIdx], accumulatedPackages: newHistoryItem)
            }
        }

        // get accumulation statistics
        var accumulateStats = AccumulationStats()
        let digests = accumulated.compactMap(\.digests).flatMap(\.self)

        var digestCounts: [ServiceIndex: Int] = [:]
        for digest in digests {
            digestCounts[digest.serviceIndex, default: 0] += 1
        }

        var gasUsedMap: [ServiceIndex: Gas] = [:]
        for (service, gas) in accumulateOutput.gasUsed {
            gasUsedMap[service, default: Gas(0)] += gas
        }

        var transferCounts: [ServiceIndex: UInt32] = [:]
        for transfer in accumulateOutput.processedTransfers {
            transferCounts[transfer.destination, default: 0] += 1
        }
        let accumulatedServices = Set(gasUsedMap.keys).union(digestCounts.keys).union(transferCounts.keys)
        for service in accumulatedServices {
            let gasUsed = gasUsedMap[service] ?? Gas(0)
            let num = digestCounts[service] ?? 0
            let transfers = transferCounts[service] ?? 0
            if gasUsed.value == 0, num == 0, transfers == 0 {
                continue
            }

            accumulateStats[service] = (gasUsed, UInt32(num), transfers)
        }

        // update lastAccAt
        for (service, _) in accumulateStats {
            if var account = try await get(serviceAccount: service) {
                account.lastAccAt = timeslot
                set(serviceAccount: service, account: account)
            }
        }

        // commitments (accumulation output log)
        let commitmentsSorted = accumulateOutput.commitments.sorted {
            if $0.serviceIndex == $1.serviceIndex {
                return $0.hash < $1.hash
            }
            return $0.serviceIndex < $1.serviceIndex
        }
        logger.debug("accumulation commitments sorted: \(commitmentsSorted)")

        // get accumulate root
        let nodes = try commitmentsSorted.map { try JamEncoder.encode($0.serviceIndex) + JamEncoder.encode($0.hash) }

        logger.debug("accumulation commitments encoded: \(nodes.map { $0.toHexString() })")

        let root = Merklization.binaryMerklize(nodes, hasher: Keccak.self)

        logger.debug("accumulation root: \(root)")

        return (root, commitmentsSorted, accumulateStats)
    }
}
