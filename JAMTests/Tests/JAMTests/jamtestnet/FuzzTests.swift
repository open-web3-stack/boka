import Blockchain
import Foundation
@testable import JAMTests
import PolkaVM
import Testing
import Utils

struct FuzzTests {
    /// jam-conformance/jam-fuzzing adeaba1f3f9241e5bfe015eb218aa1ddcf040f66, reports/0.8.1/traces
    private static let version = "0.8.1"

    /// Fuzz profile from jam-fuzzing/protocol/README.md
    private static let fuzzConfig = ProtocolConfigRef.mainnet.mutate {
        $0.totalNumberOfCores = 17
        $0.initialValidatorCount = 51
        $0.epochLength = 30
        $0.ticketSubmissionEndSlot = 25
        $0.coreAssignmentRotationPeriod = 5
        $0.maxTicketsPerExtrinsic = 4
        $0.preimagePurgePeriod = 32
        $0.maxLookupAnchorAge = 24

        $0.totalAccumulationGas = Gas(800_000_000)
        $0.workPackageRefineGas = Gas(5_875_000_000)
    }

    /// Discover numbered steps only. Read each binary when its test runs.
    private static func steps() throws -> [URL] {
        let root = try #require(Bundle.module.resourceURL).appendingPathComponent("fuzz/\(version)")
        let directories = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles,
        )

        let steps = try directories.flatMap { directory in
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        }.filter { $0.pathExtension == "bin" && Int($0.deletingPathExtension().lastPathComponent) != nil }

        try #require(steps.count == 53)
        return steps.sorted { $0.path < $1.path }
    }

    private func replay(_ step: URL, mode: ExecutionMode) async throws {
        let input = try Testcase(description: step.path, data: Data(contentsOf: step))
        try await TraceTest.test(input, config: Self.fuzzConfig, executionMode: mode)
    }

    @Test(.serialized, arguments: try steps())
    func v081_interpreter(_ step: URL) async throws {
        try await replay(step, mode: [])
    }

    @Test(.serialized, arguments: try steps())
    func v081_jit(_ step: URL) async throws {
        try await replay(step, mode: .jit)
    }
}
