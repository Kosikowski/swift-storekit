// Nothing here names the simulated store, so all of it runs in a release test run too:
// this store ships in release builds, by design.

import Foundation
import PurchaseCore
@testable import PurchaseDirectDistribution
import PurchaseTestKit
import Testing

private let pro: ProductID = "com.example.pro"
private let trial: ProductID = "com.example.trial"
private let monthly: ProductID = "com.example.pro.monthly"
private let season: ProductID = "com.example.season"
private let pass: ProductID = "com.example.pass"
private let group: SubscriptionGroupID = "21900004"
private let day: TimeInterval = 86_400
private let thirtyDays: Duration = .seconds(30 * 86_400)
private let catalogue: Catalogue = [
    .unlock(pro),
    .trial(trial, of: [pro], lasting: .seconds(14 * 86_400)),
    .subscription(monthly, in: group, level: 1),
    .nonRenewing(season, lasting: thirtyDays),
    // Twice the season, so that its halves begin where the season's do and the season's end comes first.
    .nonRenewing(pass, lasting: .seconds(60 * 86_400), stacking: .fromEachPurchase),
]

@MainActor
@Suite("A build sold some other way", .timeLimit(.minutes(1)))
struct EverythingOwnedStoreFrontTests {
    private let clock = ManualClock(now: Date(timeIntervalSinceReferenceDate: 800_000_000.5))
    private let store: PurchaseStore

    init() {
        store = PurchaseStore(
            catalogue: catalogue, front: EverythingOwnedStoreFront(catalogue: catalogue, clock: clock), clock: clock)
    }

    private func running(_ id: ProductID) -> NonRenewingPeriod? {
        if case let .nonRenewing(period) = store.standing.access(to: id, at: clock.now) { return period }
        return nil
    }

    @Test("it owns every unlock, offers no trial, and sells nothing")
    func unlocks() async throws {
        let standing = await store.knownStanding()
        #expect(standing.ownership(of: pro) != nil)
        #expect(standing.access(to: pro).isGranted == true)
        #expect(standing.trial(trial) == .notOffered)
        await #expect(throws: PurchaseError.purchaseNotAllowed) { try await store.purchase(pro) }
        await #expect(throws: PurchaseError.purchaseNotAllowed) { try await store.purchase(season) }
        #expect(try await store.restorePurchases() == .completed)
    }

    @Test("a subscription is subscribed, with no end to wait for")
    func subscription() async {
        let standing = await store.knownStanding()
        #expect(standing.subscription(in: group).isActive == true)
        #expect(standing.access(to: monthly).isGranted == true)
        #expect(standing.subscription(in: group).current?.periodEnds == .distantFuture)
    }

    @Test("a NON-RENEWING subscription is running, not one that ended long ago, with at least half its duration left")
    func nonRenewingRuns() async throws {
        await store.start()
        let period = try #require(running(season))
        #expect(period.endsAt.timeIntervalSince(period.startedAt) == 30 * day)
        #expect(period.startedAt <= clock.now)
        #expect(period.endsAt.timeIntervalSince(clock.now) >= 15 * day)
        #expect(store.standing.nonRenewing(season, at: clock.now) == .active(period))
        // Whatever its stacking.
        let longer = try #require(running(pass))
        #expect(longer.endsAt.timeIntervalSince(clock.now) >= 30 * day)
    }

    @Test("read again within the same half of its duration, it is the SAME purchase: the standing is not republished")
    func stable() async throws {
        await store.start()
        let first = store.standing
        let period = try #require(running(season))
        clock.advance(to: period.startedAt.addingTimeInterval(15 * day - 1))
        await store.refresh()
        #expect(store.standing.asOf == first.asOf)
        #expect(running(season) == period)
        // The next half: a later purchase, and still running.
        clock.advance(by: .seconds(1))
        await store.refresh()
        #expect(running(season)?.startedAt == period.startedAt.addingTimeInterval(15 * day))
    }

    @Test("left running with nobody reading, it is running again AT THE INSTANT its period ends: the store looks by itself")
    func acrossTheEnd() async throws {
        await store.start()
        var period = try #require(running(season))
        for _ in 0..<5 {
            #expect(await waitUntil { clock.deadlines.contains(period.endsAt) })
            clock.advance(to: period.endsAt)
            let ended = period
            #expect(await waitUntil { running(season).map { $0 != ended } ?? false })
            period = try #require(running(season))
            #expect(period.startedAt == ended.endsAt)
        }
    }

    @Test("years on, and a clock set back before the reference date, it is still running", arguments: [3_650.0, -20_000.0])
    func farAway(days: Double) async throws {
        await store.start()
        clock.advance(to: clock.now.addingTimeInterval(days * day))
        await store.refresh()
        let period = try #require(running(season))
        #expect(period.startedAt <= clock.now)
        #expect(period.endsAt.timeIntervalSince(clock.now) >= 15 * day)
        #expect(running(pass) != nil)
    }

    @Test("the purchase is dated at the start of the half-duration the moment falls in, edges included")
    func dating() {
        let terms = NonRenewingTerms(duration: .seconds(100))
        let at = { (seconds: TimeInterval) in
            EverythingOwnedStoreFront.purchase(running: terms, at: Date(timeIntervalSinceReferenceDate: seconds))
                .timeIntervalSinceReferenceDate
        }
        #expect(at(0) == 0)
        #expect(at(49.999) == 0)
        #expect(at(50) == 50)
        #expect(at(149.5) == 100)
        #expect(at(-0.001) == -50)
        #expect(at(-50) == -50)
    }
}
