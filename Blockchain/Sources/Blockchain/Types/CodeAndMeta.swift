import Codec
import TracingUtils
import Utils

private let logger = Logger(label: "CodeAndMeta")

public struct Metadata: Sendable, Equatable, Codable {
    public let formatVersion: UInt8
    public let programName: Data
    public let version: Data
    public let license: Data
    public let authors: [Data]
}

extension Metadata: CustomStringConvertible {
    public var description: String {
        var result = "\(String(data: programName, encoding: .utf8) ?? "") v\(String(data: version, encoding: .utf8) ?? "")"
        if !license.isEmpty {
            result += " (\(String(data: license, encoding: .utf8) ?? ""))"
        }
        if !authors.isEmpty {
            result += " by \(authors.map { String(data: $0, encoding: .utf8) ?? "" }.joined(separator: ", "))"
        }
        return result
    }
}

/// account preimage data is: meta length + meta + code
public struct CodeAndMeta: Sendable, Equatable {
    public enum Error: Swift.Error {
        case invalidMetadataLength
    }

    public var metadata: Metadata
    public var codeBlob: Data

    /// The length prefix frames opaque bytes. Only callers that need structured metadata decode them.
    static func split(_ data: Data) throws -> (metadata: Data, codeBlob: Data) {
        var payload = data
        guard let length = payload.decode(), length <= payload.count else {
            throw Error.invalidMetadataLength
        }

        let codeStart = payload.startIndex + Int(length)
        return (payload[..<codeStart], payload[codeStart...])
    }

    public init(data: Data) throws {
        let parts = try Self.split(data)
        metadata = try JamDecoder.decode(Metadata.self, from: parts.metadata)
        logger.debug("Program Metadata: \(metadata)")
        codeBlob = parts.codeBlob
    }
}
