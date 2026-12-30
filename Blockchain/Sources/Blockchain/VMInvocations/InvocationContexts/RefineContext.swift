import Foundation
import PolkaVM
import TracingUtils
import Utils

private let logger = Logger(label: "RefineContext")

public struct InnerPvm {
    public let handle: UInt64
    public let program: ProgramCode
    public var memory: GeneralMemory
    public var pc: UInt32
    public var blockGasCharged = false
}

public final class RefineContext: InvocationContext {
    public class RefineContextType {
        var modules: [UInt64: ProgramCode] = [:]
        // Machines keep their module handle reserved after the module is expunged.
        var handles: Set<UInt64>
        var pvms: [UInt64: InnerPvm]
        var exports: [Data4104]

        init(pvms: [UInt64: InnerPvm], exports: [Data4104]) {
            handles = Set(pvms.values.map(\.handle))
            self.pvms = pvms
            self.exports = exports
        }

        func releaseIfUnused(_ handle: UInt64) {
            if modules[handle] == nil, !pvms.values.contains(where: { $0.handle == handle }) {
                handles.remove(handle)
            }
        }
    }

    public typealias ContextType = RefineContextType

    public let config: ProtocolConfigRef
    public var context: ContextType

    // other info needed for dispatches
    public let importSegments: [[Data4104]]
    public let exportSegmentOffset: UInt64
    public let service: ServiceIndex
    public let serviceAccounts: ServiceAccounts
    public let workPackage: WorkPackage
    public let workItemIndex: Int
    public let authorizerTrace: Data

    public init(
        config: ProtocolConfigRef,
        context: ContextType,
        importSegments: [[Data4104]],
        exportSegmentOffset: UInt64,
        service: ServiceIndex,
        serviceAccounts: some ServiceAccounts,
        workPackage: WorkPackage,
        workItemIndex: Int,
        authorizerTrace: Data,
    ) {
        self.config = config
        self.context = context
        self.importSegments = importSegments
        self.exportSegmentOffset = exportSegmentOffset
        self.service = service
        self.serviceAccounts = serviceAccounts
        self.workPackage = workPackage
        self.workItemIndex = workItemIndex
        self.authorizerTrace = authorizerTrace
    }

    public func dispatch(index: UInt32, state: VMState) async -> ExecOutcome {
        switch UInt8(clamping: index) {
        case GasFn.identifier:
            return await GasFn().call(config: config, state: state)
        case GrowHeap.identifier:
            return await GrowHeap().call(config: config, state: state)
        case HistoricalLookup.identifier:
            return await HistoricalLookup(
                context: context,
                serviceIndex: service,
                serviceAccounts: ServiceAccountsRef(serviceAccounts),
                lookupAnchorTimeslot: workPackage.context.lookupAnchor.timeslot,
            )
            .call(config: config, state: state)
        case Fetch.identifier:
            return await Fetch(
                serviceAccounts: ServiceAccountsRef(serviceAccounts),
                workPackage: workPackage,
                entropy: Data32(),
                authorizerTrace: authorizerTrace,
                workItemIndex: workItemIndex,
                importSegments: importSegments,
            )
            .call(config: config, state: state)
        case Export.identifier:
            return await Export(context: context, exportSegmentOffset: exportSegmentOffset).call(config: config, state: state)
        case Compile.identifier:
            return await Compile(refine: self).call(config: config, state: state)
        case Machine.identifier:
            return await Machine(context: context).call(config: config, state: state)
        case Peek.identifier:
            return await Peek(context: context).call(config: config, state: state)
        case Poke.identifier:
            return await Poke(context: context).call(config: config, state: state)
        case Pages.identifier:
            return await Pages(context: context).call(config: config, state: state)
        case Invoke.identifier:
            return await Invoke(context: context).call(config: config, state: state)
        case Expunge.identifier:
            return await Expunge(context: context).call(config: config, state: state)
        case Log.identifier:
            return await Log(service: service).call(config: config, state: state)
        default:
            state.consumeGas(Gas(1000))
            state.writeRegister(Registers.Index(raw: 7), HostCallResultCode.WHAT.rawValue)
            return state.getGas() < GasInt(0) ? .exit(.outOfGas) : .continued
        }
    }
}
