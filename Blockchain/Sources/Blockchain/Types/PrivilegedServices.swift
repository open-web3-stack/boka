import Codec
import Utils

public struct PrivilegedServices: Sendable, Equatable, Codable {
    /// m
    public var manager: ServiceIndex
    /// a
    public var assigners: ConfigFixedSizeArray<ServiceIndex, ProtocolConfig.TotalNumberOfCores>
    /// v
    public var designator: ServiceIndex
    /// r
    public var registrar: ServiceIndex
    /// z
    @CodingAs<SortedKeyValues<ServiceIndex, Gas>> public var alwaysAcc: [ServiceIndex: Gas]

    public init(
        manager: ServiceIndex,
        assigners: ConfigFixedSizeArray<ServiceIndex, ProtocolConfig.TotalNumberOfCores>,
        designator: ServiceIndex,
        registrar: ServiceIndex,
        alwaysAcc: [ServiceIndex: Gas],
    ) {
        self.manager = manager
        self.assigners = assigners
        self.designator = designator
        self.registrar = registrar
        self.alwaysAcc = alwaysAcc
    }
}
