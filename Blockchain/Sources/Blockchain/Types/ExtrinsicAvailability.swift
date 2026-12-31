import Foundation
import Utils

public struct ExtrinsicAvailability: Sendable, Equatable, Codable {
    public struct AssuranceItem: Sendable, Equatable, Codable {
        /// f
        public var assurance: ConfigSizeBitString<ProtocolConfig.TotalNumberOfCores>
        /// v
        public var validatorIndex: ValidatorIndex
        /// s
        public var signature: Ed25519Signature

        public init(
            assurance: ConfigSizeBitString<ProtocolConfig.TotalNumberOfCores>,
            validatorIndex: ValidatorIndex,
            signature: Ed25519Signature,
        ) {
            self.assurance = assurance
            self.validatorIndex = validatorIndex
            self.signature = signature
        }

        /// The signature binds the bitfield to the parent supplied by the block header.
        func signingPayload(parentHash: Data32) -> Data {
            SigningContext.available + Blake2b256.hash(parentHash, assurance).data
        }
    }

    public typealias AssurancesList = ConfigLimitedSizeArray<
        AssuranceItem,
        ProtocolConfig.Int0,
        ProtocolConfig.MaxValidators,
    >

    public var assurances: AssurancesList

    public init(
        assurances: AssurancesList,
    ) {
        self.assurances = assurances
    }
}

extension ExtrinsicAvailability: Dummy {
    public typealias Config = ProtocolConfigRef
    public static func dummy(config: Config) -> ExtrinsicAvailability {
        try! ExtrinsicAvailability(assurances: ConfigLimitedSizeArray(config: config))
    }
}

extension ExtrinsicAvailability: Validate {
    public enum Error: Swift.Error {
        case assurancesNotSorted
        case invalidValidatorIndex
    }

    public func validate(config: Config) throws(Error) {
        guard assurances.isSortedAndUnique(by: { $0.validatorIndex < $1.validatorIndex }) else {
            throw .assurancesNotSorted
        }
        for assurance in assurances {
            guard assurance.validatorIndex < UInt32(config.value.totalNumberOfCores * 3) else {
                throw .invalidValidatorIndex
            }
        }
    }
}
