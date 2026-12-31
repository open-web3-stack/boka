import Foundation
import Testing
@testable import Utils

@Suite struct BandersnatchTests {
    @Test func thinSignAndVerify() throws {
        let key = try Bandersnatch.SecretKey(from: Data32())
        let input = Data([1, 2, 3])
        let auxiliary = Data([4, 5])
        let signature = try key.thinVRFSign(vrfInputData: input, auxData: auxiliary)
        let expected = try key.getOutput(vrfInputData: input)
        #expect(try key.publicKey.thinVRFVerify(vrfInputData: input, auxData: auxiliary, signature: signature) == expected)
        #expect(try Bandersnatch.getThinSignatureOutput(signature: signature) == expected)
        #expect(throws: Bandersnatch.Error.self) {
            try key.publicKey.thinVRFVerify(vrfInputData: input, signature: signature)
        }
    }

    @Test func ringSignAndVerify() throws {
        var seed = Data(repeating: 0x12, count: 32)
        var keys = [Bandersnatch.SecretKey]()

        for i in 0 ..< 10 {
            seed[0] = UInt8(i)
            let secret = try Bandersnatch.SecretKey(from: #require(Data32(seed)))
            keys.append(secret)
        }

        let ctx = try Bandersnatch.RingContext(size: UInt(keys.count))
        let commitment = try Bandersnatch.RingCommitment(ring: keys.map(\.publicKey), ctx: ctx)

        let verifier = Bandersnatch.Verifier(ctx: ctx, commitment: commitment)

        for (i, key) in keys.enumerated() {
            let prover = Bandersnatch.Prover(
                sercret: key, ring: keys.map(\.publicKey), proverIdx: UInt(i), ctx: ctx,
            )
            let vrfInputData = Data(repeating: UInt8(i), count: 32)
            let sig = try prover.ringVRFSign(vrfInputData: vrfInputData)
            let output = try verifier.ringVRFVerify(vrfInputData: vrfInputData, signature: sig)
            let vrfOutput = try keys[i].getOutput(vrfInputData: vrfInputData)
            #expect(output == vrfOutput)
        }
    }

    @Test func initialization() throws {
        let secret = try Bandersnatch.SecretKey(from: Data32.random())

        let publicKey = try Bandersnatch.PublicKey(data: secret.publicKey.data)
        #expect(publicKey.data == secret.publicKey.data)
    }

    @Test(arguments: [
        String(repeating: "00", count: 32),
        // GP 0.8.1 fuzz case 1796667738_3068, slot 30, pending validator 11.
        "24774c7b3b2d744c6b8930d9fb41ec317c431567fdebfdfbd65e81b8a98503b4",
    ])
    func publicKeyInitializationRejectsInvalidCompressedData(_ hex: String) throws {
        let invalid = try #require(Data32(fromHexString: hex))

        do {
            _ = try Bandersnatch.PublicKey(data: invalid)
            Issue.record("Expected invalid compressed public key data to be rejected")
        } catch Bandersnatch.Error.createPublicKeyFailed(2) {
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func encodingAndDecoding() throws {
        let secret = try Bandersnatch.SecretKey(from: Data32.random())

        let publicKey = try Bandersnatch.PublicKey(data: secret.publicKey.data)
        let encoder = JSONEncoder()
        let encoded = try encoder.encode(publicKey.data)

        let decoder = JSONDecoder()
        let decodedPublicKey = try decoder.decode(Bandersnatch.PublicKey.self, from: encoded)

        #expect(decodedPublicKey == publicKey)
        #expect(decodedPublicKey.data == publicKey.data)
        #expect(publicKey.description == decodedPublicKey.description)
    }
}
