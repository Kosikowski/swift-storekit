import Foundation
import PurchaseCore
import PurchaseTestKit
import Synchronization
import Testing

// What `PurchaseStoreReleaseTests` does for reading, this does for **buying**: holds, the
// refusal of a purchase handed back, signing, the status deciding over the listing, and the
// doubt at a renewal. Every other test of those needs the simulated store, so in a release
// run none of them executed — in the configuration an app ships, and the one in which this
// package's only release-only failure so far was found by accident (D25).
//
// Nothing here names the simulated store. The store front below lives in Tests/, where
// nothing ships and nothing needs a guard: it says what it is told to say.

private enum Wares {
    static let group: SubscriptionGroupID = "21900006"
    static let monthly: ProductID = "com.example.pro.monthly"
    static let yearly: ProductID = "com.example.pro.yearly"
    static let season: ProductID = "com.example.season"
    static let day: TimeInterval = 86_400

    static let catalogue: Catalogue = [
        .unlock(Shop.pro),
        .trial(Shop.trial, of: [Shop.pro], lasting: Shop.fortnight),
        .subscription(monthly, in: group, level: 1),
        .subscription(yearly, in: group, level: 1),
        .nonRenewing(season, lasting: .seconds(30 * 86_400)),
    ]
}

/// A store that lists, says and sells exactly what it is told to, and remembers what it
/// was asked.
private final class ScriptedStoreFront: StoreFront, SubscriptionStatusReading {
    private struct State {
        var listed: [OwnedProduct] = []
        /// Nil: the group's statuses cannot be read, and the listing stands in.
        var statuses: [HeldSubscription]? = []
        var sells: Result<PurchaseOutcome, PurchaseError> = .success(.cancelled)
        var restores: Result<RestoreOutcome, PurchaseError> = .success(.completed)
        var asked: [PurchaseOptions] = []
        var updates: AsyncStream<TransactionUpdate>.Continuation?
    }

    private let state = Mutex(State())

    var asked: [PurchaseOptions] { state.withLock { $0.asked } }

    func list(_ products: [OwnedProduct]) { state.withLock { $0.listed = products } }
    func say(_ statuses: [HeldSubscription]?) { state.withLock { $0.statuses = statuses } }
    func sell(_ outcome: PurchaseOutcome) { state.withLock { $0.sells = .success(outcome) } }
    func refuse(_ error: PurchaseError) { state.withLock { $0.sells = .failure(error) } }
    func failRestores(_ error: PurchaseError) { state.withLock { $0.restores = .failure(error) } }
    func announce(_ update: TransactionUpdate) { state.withLock { $0.updates }?.yield(update) }

    func products() async throws(PurchaseError) -> [StoreProduct] { [] }
    func ownedProducts() async -> [OwnedProduct] { state.withLock { $0.listed } }

    func subscriptionStatuses(in groups: Set<SubscriptionGroupID>) async -> [SubscriptionGroupID: [HeldSubscription]] {
        guard let statuses = state.withLock({ $0.statuses }) else { return [:] }
        return Dictionary(uniqueKeysWithValues: groups.map { group in (group, statuses.filter { $0.group == group }) })
    }

    func purchase(
        _ id: ProductID, options: PurchaseOptions, confirmation: PurchaseConfirmation
    ) async throws(PurchaseError) -> PurchaseOutcome {
        try state.withLock { state in
            state.asked.append(options)
            return state.sells
        }.get()
    }

    func restorePurchases() async throws(PurchaseError) -> RestoreOutcome { try state.withLock { $0.restores }.get() }

    func transactionUpdates() -> AsyncStream<TransactionUpdate> {
        let (stream, continuation) = AsyncStream<TransactionUpdate>.makeStream()
        state.withLock { $0.updates = continuation }
        return stream
    }
}

private struct SignsEverything: OfferSigning {
    func signature(for request: OfferSignatureRequest) async throws -> String { "signed for \(request.product)" }
}

private struct SignsNothing: OfferSigning {
    struct Down: Error {}
    func signature(for request: OfferSignatureRequest) async throws -> String { throw Down() }
}

@MainActor
@Suite("Purchase store, buying, in whatever configuration this is built", .timeLimit(.minutes(1)))
struct PurchaseStorePathsReleaseTests {
    private let clock = ManualClock(now: Shop.epoch)
    private let front = ScriptedStoreFront()
    private let logger = RecordingPurchaseLogger()

    private func store(signer: (any OfferSigning)? = nil) -> PurchaseStore {
        PurchaseStore(catalogue: Wares.catalogue, front: front, offerSigner: signer, clock: clock, logger: logger)
    }

    private func subscribed(
        _ product: ProductID = Wares.monthly, from start: Date, state: HeldSubscription.State = .subscribed, willRenew: Bool = true
    ) -> HeldSubscription {
        HeldSubscription(
            product: product, group: Wares.group, state: state, firstSubscribed: start, periodStarted: start,
            periodEnds: start.addingTimeInterval(30 * Wares.day), renewal: Renewal(willRenew: willRenew, nextProduct: product),
            transactionID: 42)
    }

    // MARK: - Holds

    @Test("bought, it is owned BEFORE the store lists it, for the listing grace and no longer")
    func heldUntilTheGraceEnds() async throws {
        let bought = OwnedProduct(id: Shop.pro, originalPurchaseDate: clock.now)
        front.sell(.purchased(bought))
        let store = store()
        await store.start()
        #expect(try await store.purchase(Shop.pro) == .owned(bought))
        #expect(store.standing.access(to: Shop.pro) == .owned(bought))
        #expect(store.activity == .idle)
        #expect(await waitUntil { clock.sleeperCount == 1 })
        #expect(clock.deadlines == [clock.now.addingTimeInterval(30)])
        clock.advance(by: .seconds(30))
        #expect(await waitUntil { store.standing.access(to: Shop.pro) == .none })
        #expect(store.standing.access(to: Shop.pro) == ProductAccess.none)
    }

    @Test("LISTED in time, the hold is let go of and it stays owned, with nothing left to wait for")
    func listedInTime() async throws {
        let bought = OwnedProduct(id: Shop.pro, originalPurchaseDate: clock.now)
        front.sell(.purchased(bought))
        let store = store()
        await store.start()
        try await store.purchase(Shop.pro)
        front.list([bought])
        await store.refresh()
        #expect(clock.sleeperCount == 0)
        clock.advance(by: .seconds(3_600))
        await store.refresh()
        #expect(store.standing.access(to: Shop.pro) == .owned(bought))
    }

    @Test("a purchase that FAILS is thrown to whoever asked, and what was owned is neither read nor doubted")
    func failureLeavesTheStanding() async throws {
        let owned = OwnedProduct(id: Shop.pro, originalPurchaseDate: Shop.epoch)
        front.list([owned])
        front.refuse(.network)
        let store = store()
        await store.start()
        let before = store.standing
        await #expect(throws: PurchaseError.network) { try await store.purchase(Wares.monthly) }
        #expect(store.standing == before)
        #expect(store.activity == .idle)
        #expect(logger.events.contains(.purchaseFailed(Wares.monthly, .network)))
        // And it can be tried again.
        front.sell(.cancelled)
        #expect(try await store.purchase(Wares.monthly) == .cancelled)
    }

    @Test("a purchase the store was not asked to count — a family member's trial — is said so, and nothing is held")
    func notCounted() async throws {
        let shared = OwnedProduct(id: Shop.trial, originalPurchaseDate: clock.now, ownership: .familyShared)
        front.sell(.purchased(shared))
        let store = store()
        await store.start()
        #expect(try await store.purchase(Shop.trial) == .notCounted(shared))
        #expect(store.standing.trial(Shop.trial) == .available)
        #expect(clock.sleeperCount == 0)
    }

    @Test("something the catalogue does not sell is unavailable, and the store behind is never asked")
    func notInTheCatalogue() async {
        let store = store()
        await #expect(throws: PurchaseError.productUnavailable) { try await store.purchase("com.example.somebody.elses") }
        #expect(front.asked.isEmpty)
        #expect(store.activity == .idle)
    }

    // MARK: - Handed back

    @Test("a subscription HANDED BACK already over bought nothing: a failure, and nobody is subscribed")
    func subscriptionHandedBack() async {
        let over = OwnedProduct(
            id: Wares.monthly, originalPurchaseDate: clock.now.addingTimeInterval(-60 * Wares.day),
            purchaseDate: clock.now.addingTimeInterval(-30 * Wares.day), expirationDate: clock.now)
        front.sell(.purchased(over))
        let store = store()
        await store.start()
        await #expect(throws: PurchaseError.system) { try await store.purchase(Wares.monthly) }
        #expect(store.standing.subscription(in: Wares.group) == SubscriptionStanding.none)
        await #expect(throws: PurchaseError.system) { try await store.takePurchase(.purchased(over), of: Wares.monthly) }
        #expect(store.standing.subscription(in: Wares.group) == SubscriptionStanding.none)
    }

    @Test("a subscription with a second left is NOT one handed back: subscribed, to its end")
    func subscriptionWithASecondLeft() async throws {
        let ends = clock.now.addingTimeInterval(1)
        let nearly = OwnedProduct(
            id: Wares.monthly, originalPurchaseDate: clock.now.addingTimeInterval(-30 * Wares.day),
            purchaseDate: clock.now.addingTimeInterval(-30 * Wares.day), expirationDate: ends)
        front.sell(.purchased(nearly))
        front.say(nil)
        let store = store()
        await store.start()
        guard case let .subscribed(held) = try await store.purchase(Wares.monthly) else {
            Issue.record("expected subscribed")
            return
        }
        #expect(held.periodEnds == ends)
        #expect(store.standing.subscription(in: Wares.group).isActive == true)
    }

    @Test("a non-renewing purchase HANDED BACK that was already counted bought nothing; a new one is time bought")
    func nonRenewingHandedBack() async throws {
        let first = OwnedProduct(id: Wares.season, originalPurchaseDate: clock.now)
        front.list([first])
        front.sell(.purchased(first))
        let store = store()
        await store.start()
        await #expect(throws: PurchaseError.system) { try await store.purchase(Wares.season) }
        await #expect(throws: PurchaseError.system) { try await store.takePurchase(.purchased(first), of: Wares.season) }
        let one = NonRenewingPeriod(startedAt: first.purchaseDate, endsAt: first.purchaseDate.addingTimeInterval(30 * Wares.day))
        #expect(store.standing.nonRenewing(Wares.season, at: clock.now) == .active(one))

        clock.advance(by: .seconds(10 * Wares.day))
        let second = OwnedProduct(id: Wares.season, originalPurchaseDate: clock.now)
        front.sell(.purchased(second))
        let two = NonRenewingPeriod(startedAt: first.purchaseDate, endsAt: first.purchaseDate.addingTimeInterval(60 * Wares.day))
        #expect(try await store.purchase(Wares.season) == .nonRenewing(two))
    }

    // MARK: - Signing

    @Test("an offer that needs a signature is bought with the signer's, and never with one the caller put there")
    func signed() async throws {
        let store = store(signer: SignsEverything())
        var options = PurchaseOptions(offer: .introductoryOverride, appAccountToken: UUID())
        options.signature = "forged"
        #expect(try await store.purchase(Wares.monthly, options: options) == .cancelled)
        #expect(front.asked.map(\.signature) == ["signed for \(Wares.monthly)"])
        #expect(front.asked.map(\.appAccountToken) == [options.appAccountToken])
    }

    @Test("with no signer, or one that fails, NOTHING IS BOUGHT: the store behind is never asked")
    func unsigned() async {
        for signer in [nil, SignsNothing()] as [(any OfferSigning)?] {
            let store = store(signer: signer)
            await #expect(throws: PurchaseError.offerNotSigned) {
                try await store.purchase(Wares.monthly, options: PurchaseOptions(offer: .introductoryOverride))
            }
            #expect(store.activity == .idle)
        }
        #expect(front.asked.isEmpty)
        #expect(logger.events.contains { if case .offerSignerFailed = $0 { true } else { false } })
    }

    @Test("a promotional offer for someone who NEVER SUBSCRIBED is refused before anybody is asked; a plain purchase is sent unsigned")
    func promotionalRefused() async throws {
        let store = store(signer: SignsEverything())
        await store.start()
        await #expect(throws: PurchaseError.offerRefused(.notEligible)) {
            try await store.purchase(Wares.monthly, options: PurchaseOptions(offer: .promotional("returning")))
        }
        await #expect(throws: PurchaseError.offerRefused(.unknownOffer)) {
            try await store.purchase(Shop.pro, options: PurchaseOptions(offer: .promotional("returning")))
        }
        #expect(front.asked.isEmpty)
        #expect(try await store.purchase(Wares.monthly) == .cancelled)
        #expect(front.asked.map(\.signature) == [nil])
    }

    // MARK: - The status decides

    @Test("the STATUS decides, not the listing: subscribed while the listing has nothing, and not while it has it")
    func statusOverListing() async {
        let status = subscribed(from: clock.now)
        front.say([status])
        let store = store()
        await store.start()
        #expect(store.standing.subscription(in: Wares.group) == .active(status, all: [status]))
        #expect(store.standing.access(to: Wares.monthly) == .subscribed(status))

        // Cancelled, and over: the listing still has the transaction, and the status says expired.
        let expired = subscribed(from: status.periodStarted, state: .expired(.autoRenewDisabled), willRenew: false)
        let cancelled = subscribed(from: status.periodStarted, willRenew: false)
        front.say([cancelled])
        await store.refresh()
        front.list([OwnedProduct(id: Wares.monthly, originalPurchaseDate: status.periodStarted, expirationDate: status.periodEnds)])
        front.say([expired])
        clock.advance(to: status.periodEnds)
        await store.refresh()
        #expect(store.standing.subscription(in: Wares.group) == .inactive(expired, all: [expired]))
        #expect(store.standing.access(to: Wares.monthly) == ProductAccess.none)
    }

    @Test("where the statuses CANNOT be read, the listing stands in: subscribed to the end of the period listed")
    func listingStandsIn() async {
        let ends = clock.now.addingTimeInterval(30 * Wares.day)
        front.say(nil)
        front.list([OwnedProduct(id: Wares.monthly, originalPurchaseDate: clock.now, expirationDate: ends)])
        let store = store()
        await store.start()
        #expect(store.standing.subscription(in: Wares.group).current?.periodEnds == ends)
        #expect(store.standing.subscription(in: Wares.group).isActive == true)
    }

    /// Measured: at every renewal StoreKit says expired for up to 0.7 s before the renewal lands.
    @Test("a lapse AT THE PERIOD'S END is doubted for the renewal grace: still subscribed, and then, unrenewed, not")
    func renewalDoubt() async {
        let status = subscribed(from: clock.now)
        front.say([status])
        let store = store()
        await store.start()
        clock.advance(to: status.periodEnds)
        let expired = subscribed(from: status.periodStarted, state: .expired(.unstated), willRenew: false)
        front.say([expired])
        await store.refresh()
        #expect(store.standing.subscription(in: Wares.group).isActive == true)
        // Looked at again soon, and no later than the doubt allows. Waited for: the look is
        // scheduled in a task of its own, which a slow machine has not started by this line.
        let soon = clock.now.addingTimeInterval(2)
        #expect(await waitUntil { clock.deadlines == [soon] })
        #expect(clock.deadlines == [soon])
        clock.advance(by: .seconds(29))
        await store.refresh()
        #expect(store.standing.subscription(in: Wares.group).isActive == true)
        clock.advance(by: .seconds(1))
        await store.refresh()
        #expect(store.standing.subscription(in: Wares.group) == .inactive(expired, all: [expired]))
    }

    @Test("the renewal ARRIVING within the doubt, it was never a lapse: subscribed for the new period")
    func renewalArrives() async {
        let status = subscribed(from: clock.now)
        front.say([status])
        let store = store()
        await store.start()
        clock.advance(to: status.periodEnds)
        front.say([subscribed(from: status.periodStarted, state: .expired(.unstated), willRenew: false)])
        await store.refresh()
        let renewed = subscribed(from: status.periodEnds)
        front.say([renewed])
        await store.refresh()
        #expect(store.standing.subscription(in: Wares.group) == .active(renewed, all: [renewed]))
    }

    @Test("a subscription CANCELLED is not doubted at its end: it lapses when its status says so")
    func cancelledIsNotDoubted() async {
        let status = subscribed(from: clock.now, willRenew: false)
        front.say([status])
        let store = store()
        await store.start()
        clock.advance(to: status.periodEnds)
        let expired = subscribed(from: status.periodStarted, state: .expired(.autoRenewDisabled), willRenew: false)
        front.say([expired])
        await store.refresh()
        #expect(store.standing.subscription(in: Wares.group).isActive == false)
    }

    // MARK: - Arriving by themselves

    @Test("a grant ANNOUNCED is believed before it is listed, and one withdrawn is let go at once")
    func announced() async {
        let store = store()
        await store.start()
        let granted = OwnedProduct(id: Shop.pro, originalPurchaseDate: clock.now)
        front.announce(.granted(granted))
        #expect(await waitUntil { store.standing.ownership(of: Shop.pro) != nil })
        front.announce(.withdrawn(Shop.pro))
        #expect(await waitUntil { store.standing.ownership(of: Shop.pro) == nil })
        #expect(store.standing.access(to: Shop.pro) == ProductAccess.none)
    }

    @Test("an Ask to Buy waits until its grant arrives, and a restore that fails downgrades nobody")
    func pendingAndRestore() async throws {
        let owned = OwnedProduct(id: Shop.pro, originalPurchaseDate: Shop.epoch)
        front.list([owned])
        front.sell(.pending)
        front.failRestores(.network)
        let store = store()
        await store.start()
        #expect(try await store.purchase(Wares.season) == .pending)
        #expect(store.pendingApprovals == [Wares.season])
        await #expect(throws: PurchaseError.network) { try await store.restorePurchases() }
        #expect(store.standing.access(to: Shop.pro) == .owned(owned))
        #expect(store.pendingApprovals == [Wares.season])
        front.announce(.granted(OwnedProduct(id: Wares.season, originalPurchaseDate: clock.now)))
        #expect(await waitUntil { store.pendingApprovals.isEmpty })
        #expect(store.standing.access(to: Wares.season, at: clock.now).isGranted == true)
    }
}
