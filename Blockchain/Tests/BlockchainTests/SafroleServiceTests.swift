@testable import Blockchain
import Foundation
import Testing
import TracingUtils
import Utils

struct SafroleServiceTests {
    let config: ProtocolConfigRef
    let timeProvider: MockTimeProvider
    let eventBus: EventBus
    let keystore: KeyStore
    let storeMiddleware: StoreMiddleware
    let safroleService: SafroleService
    let ringContext: Bandersnatch.RingContext
    let genesisState: StateRef

    init() async throws {
        config = ProtocolConfigRef.dev.mutate { _ in
        }
        timeProvider = MockTimeProvider(time: 1000)

        (genesisState, _) = try State.devGenesis(config: config)

        let logger = Logger(label: "SafroleServiceTests")
        storeMiddleware = StoreMiddleware()
        let logMiddleware = LogMiddleware(logger: logger, propagateError: true)
        eventBus = EventBus(
            eventMiddleware: .serial(Middleware(storeMiddleware), Middleware(logMiddleware)),
            handlerMiddleware: Middleware(logMiddleware),
        )
        keystore = try await DevKeyStore(devKeysCount: 2)

        safroleService = await SafroleService(config: config, eventBus: eventBus, keystore: keystore)

        ringContext = try Bandersnatch.RingContext(size: UInt(ProtocolConfig.MaxValidators.read(config: config)))

        await safroleService.onSyncCompleted()

        // setupTestLogger()
    }

    @Test
    func generateTicketsOnGenesis() async throws {
        await safroleService.on(genesis: genesisState)

        let events = await storeMiddleware.wait()
        #expect(events.count == 2)

        for event in events {
            #expect(event is RuntimeEvents.SafroleTicketsGenerated)
            let ticketEvent = try #require(event as? RuntimeEvents.SafroleTicketsGenerated)
            #expect(ticketEvent.items.count == (2 * config.value.epochLength + genesisState.value.nextValidators.count - 1) / genesisState.value.nextValidators.count)
        }
    }

    @Test
    func generateTicketWithInvalidPeers() async throws {
        var validators = genesisState.value.nextValidators.array
        let entropy = genesisState.value.entropyPool.t2
        var ring: [Bandersnatch.PublicKey?] = try validators.map { try Bandersnatch.PublicKey(data: $0.bandersnatch) }
        let signer = try #require(ring[1])
        let secret = try #require(await keystore.get(Bandersnatch.self, publicKey: signer))

        validators[0] = .null
        // GP 0.8.1 fuzz case 1796667738_3068, slot 30, pending validator 11.
        let invalidKey = "24774c7b3b2d744c6b8930d9fb41ec317c431567fdebfdfbd65e81b8a98503b4"
        validators[2].bandersnatch = try #require(Data32(fromHexString: invalidKey))

        let tickets = try SafroleService.generateTickets(
            count: 1,
            validators: validators,
            entropy: entropy,
            ringContext: ringContext,
            secret: secret,
            idx: 1,
        )
        let ticket = try #require(tickets.first)

        ring[0] = nil
        ring[2] = nil
        let commitment = try Bandersnatch.RingCommitment(ring: ring, ctx: ringContext)
        let verifier = Bandersnatch.Verifier(ctx: ringContext, commitment: commitment)
        let input = SigningContext.safroleTicketInputData(entropy: entropy, attempt: 0)
        let output = try verifier.ringVRFVerify(vrfInputData: input, signature: ticket.ticket.signature)
        #expect(output == ticket.output)

        #expect(throws: SafroleService.TicketGenerationError.invalidSigner) {
            try SafroleService.generateTickets(
                count: 1,
                validators: validators,
                entropy: entropy,
                ringContext: ringContext,
                secret: secret,
                idx: 0,
            )
        }
    }

    @Test
    func generateTicketsOnEpochChange() async throws {
        // Simulate an epoch change
        let newBlock = BlockRef.dummy(config: config).mutate {
            $0.header.unsigned.timeslot += TimeslotIndex(config.value.epochLength)
        }

        let newState = try genesisState.mutate {
            $0.timeslot = newBlock.header.timeslot
            try $0.recentHistory.items.append(RecentHistory.HistoryItem(
                headerHash: newBlock.hash,
                superPeak: Data32(),
                stateRoot: Data32(),
                timeslot: newBlock.header.timeslot,
                lookup: .init(),
            ))
        }

        await eventBus.publish(RuntimeEvents.BlockImported(block: newBlock, state: newState, parentState: genesisState))

        let events = await storeMiddleware.wait()
        #expect(events.count == 3) // first event is BlockImported

        for event in events[1...] {
            #expect(event is RuntimeEvents.SafroleTicketsGenerated)
            let ticketEvent = try #require(event as? RuntimeEvents.SafroleTicketsGenerated)
            #expect(ticketEvent.items.count == (2 * config.value.epochLength + newState.value.nextValidators.count - 1) / newState.value.nextValidators.count)
        }
    }

    @Test
    func noTicketGenerationMidEpoch() async throws {
        // Simulate a mid-epoch block
        let newBlock = BlockRef.dummy(config: config).mutate {
            $0.header.unsigned.timeslot += 1
        }

        let newState = try genesisState.mutate {
            $0.timeslot = newBlock.header.timeslot
            try $0.recentHistory.items.append(RecentHistory.HistoryItem(
                headerHash: newBlock.hash,
                superPeak: Data32(),
                stateRoot: Data32(),
                timeslot: newBlock.header.timeslot,
                lookup: .init(),
            ))
        }

        await eventBus.publish(RuntimeEvents.BlockImported(block: newBlock, state: newState, parentState: genesisState))

        let events = await storeMiddleware.wait()
        #expect(events.count == 1)
    }
}
