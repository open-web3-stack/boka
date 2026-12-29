import Foundation
@testable import JAMTests
import PolkaVM
import Testing
import Utils

struct FuzzTests {
    /// Discover numbered steps only. Read each binary when its test runs.
    static func steps(version: String) throws -> [URL] {
        let root = try #require(Bundle.module.resourceURL).appendingPathComponent("fuzz/\(version)")
        let directories = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        let steps = try directories.flatMap { directory in
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        }.filter { $0.pathExtension == "bin" && Int($0.deletingPathExtension().lastPathComponent) != nil }
        try #require(!steps.isEmpty)
        return steps.sorted { $0.path < $1.path }
    }

    private func replay(_ step: URL, mode: ExecutionMode) async throws {
        let input = try Testcase(description: step.path, data: Data(contentsOf: step))
        try await TraceTest.test(input, config: TestVariants.tiny.config, executionMode: mode)
    }

    /// jam-conformance/jam-fuzzing cddba17d4a0798a7c794e003df0c21140e1fc09a, fuzz-reports/0.8.0/traces, tiny.
    @Test(.serialized, arguments: try steps(version: "0.8.0"))
    func v080_interpreter(_ step: URL) async throws {
        try await replay(step, mode: [])
    }

    @Test(.serialized, arguments: try steps(version: "0.8.0"))
    func v080_jit(_ step: URL) async throws {
        try await replay(step, mode: .jit)
    }
}
