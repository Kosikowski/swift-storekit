// The simulated store exists only in DEBUG builds (docs/07-release-safety.md), so a
// test that names it does too.
#if DEBUG

import Foundation
import PurchaseCore
import PurchaseTestKit
import Testing

private let group: SubscriptionGroupID = "21900003"
private let monthly: ProductID = "com.example.pro.monthly"
private let yearly: ProductID = "com.example.pro.yearly"
private let premium: ProductID = "com.example.premium.monthly"
private let season: ProductID = "com.example.season"
private let catalogue: Catalogue = [
    .subscription(monthly, in: group, level: 2),
    .subscription(yearly, in: group, level: 2),
    .subscription(premium, in: group, level: 1),
    .nonRenewing(season, lasting: .seconds(30 * 86_400)),
]

private let weekFree = OfferTerms(
    kind: .introductory, paymentMode: .freeTrial, period: .weeks(1), periodCount: 1, displayPrice: "Free", price: 0)
private let quarterUpFront = OfferTerms(
    kind: .promotional, id: "quarter", paymentMode: .payUpFront, period: .months(3), periodCount: 1, displayPrice: "19.99",
    price: 19.99)
private let threeMonthsDiscounted = OfferTerms(
    kind: .promotional, id: "discount", paymentMode: .payAsYouGo, period: .months(1), periodCount: 3, displayPrice: "4.99",
    price: 4.99)
private let unsayable = OfferTerms(
    kind: .winBack, id: "odd", paymentMode: .freeTrial, period: BillingPeriod(value: 1, unit: .unrecognised), periodCount: 1,
    displayPrice: "Free", price: 0)
private let monthlyPlan = BillingPlanTerms(
    plan: .monthly, billingDisplayPrice: "14.99", billingPrice: 14.99, billingPeriod: .months(1),
    commitmentDisplayPrice: "179.88", commitmentPrice: 179.88, commitmentPeriod: .years(1))
private let products: [StoreProduct] = [
    StoreProduct(
        id: monthly, displayName: "Monthly", displayPrice: "15.99", price: 15.99,
        subscription: .init(
            group: group, period: .months(1), introductoryOffer: weekFree,
            promotionalOffers: [quarterUpFront, threeMonthsDiscounted], winBackOffers: [unsayable])),
    StoreProduct(
        id: yearly, displayName: "Yearly", displayPrice: "149.99", price: 149.99,
        subscription: .init(
            group: group, period: .years(1), introductoryOffer: weekFree, billingPlans: [monthlyPlan],
            bundledSubscriptions: [
                BundledSubscription(product: "com.example.other", displayName: "Other", displayPrice: "1.99", group: "21900009", level: 1)
            ])),
    StoreProduct(
        id: premium, displayName: "Premium", displayPrice: "25.99", price: 25.99,
        subscription: .init(group: group, period: .months(1))),
    StoreProduct(id: season, displayName: "Season", displayPrice: "4.99", price: 4.99),
]

/// The store's habits at their edges: the renewal moment while something else happens, a
/// status changed before anybody read it, a control used on what is over, an offer's own
/// length, and two deliveries at one instant.
@Suite("Simulated store: habits at their edges", .timeLimit(.minutes(1)))
struct SimulatedStoreHabitsTests {
    private let clock = ManualClock()
    private let period: TimeInterval = 60

    /// Lists at once, and **shows the renewal moment**: a renewal is listed one read late,
    /// its status expired until then.
    private func store(_ configure: (inout SimulatedStoreFront.Behaviour) -> Void = { _ in }) -> SimulatedStoreFront {
        var behaviour = SimulatedStoreFront.Behaviour()
        behaviour.subscriptionPeriod = .seconds(period)
        behaviour.listsPurchasesAfterReads = 0
        configure(&behaviour)
        let store = SimulatedStoreFront(catalogue: catalogue, products: products, clock: clock, behaviour: behaviour)
        // No introductory offer in the way, unless a test is about one.
        store.useIntroductoryOffer(in: group)
        return store
    }

    private func said(in store: SimulatedStoreFront) async -> [HeldSubscription] {
        await store.subscriptionStatuses(in: [group])[group] ?? []
    }

    private func own(_ product: ProductID, in store: SimulatedStoreFront) async -> HeldSubscription? {
        await said(in: store).first { $0.product == product && $0.ownership == .purchased }
    }

    private func bought(_ outcome: PurchaseOutcome) throws -> OwnedProduct {
        guard case let .purchased(owned) = outcome else { throw Unexpected(outcome: outcome) }
        return owned
    }

    private struct Unexpected: Error { let outcome: PurchaseOutcome }

    /// Everything of the subscription group this device holds, listed or about to be.
    private func held(in store: SimulatedStoreFront) -> [OwnedProduct] {
        (store.snapshot.listed + store.snapshot.unlisted).filter { $0.id != season }
    }

    /// `product` bought, a period gone by, and the renewal made and **not yet listed**: the
    /// status says expired, and the renewal waits.
    private func atTheRenewalMoment(of product: ProductID, in store: SimulatedStoreFront) async throws -> Date {
        _ = try await store.purchase(product, confirmation: .automatic)
        clock.advance(by: .seconds(period))
        let renewed = clock.now
        #expect(await own(product, in: store)?.state == .expired(.unstated))
        #expect(store.snapshot.listed.isEmpty)
        return renewed
    }

    // MARK: - The renewal moment

    @Test("at the renewal moment, ANOTHER PLAN of the same level waits for the renewal: the plan held, renewed, is what comes back")
    func crossgradeAtTheMoment() async throws {
        let store = store()
        let renewed = try await atTheRenewalMoment(of: monthly, in: store)
        let owned = try bought(try await store.purchase(yearly, confirmation: .automatic))
        #expect(owned.id == monthly)
        #expect(owned.purchaseDate == renewed)
        #expect(store.snapshot.subscriptions.map(\.product) == [monthly])
        let status = try #require(await own(monthly, in: store))
        #expect(status.state == .subscribed)
        #expect(status.renewal?.nextProduct == yearly)
        #expect(held(in: store).map(\.id) == [monthly])
    }

    @Test(
        "at the renewal moment, THE PLAN HELD bought again is the renewal already made, not a second subscription and not the lapse",
        arguments: [false, true])
    func samePlanAtTheMoment(handsBack: Bool) async throws {
        let store = store { $0.handsBackTheLapsedTransaction = handsBack }
        let renewed = try await atTheRenewalMoment(of: monthly, in: store)
        let owned = try bought(try await store.purchase(monthly, confirmation: .automatic))
        #expect(owned.purchaseDate == renewed)
        #expect(owned.expirationDate == renewed.addingTimeInterval(period))
        #expect(store.snapshot.subscriptions.count == 1)
        #expect(await own(monthly, in: store)?.state == .subscribed)
        #expect(held(in: store) == [owned])
    }

    @Test("at the renewal moment, AN UPGRADE replaces the plan held, and nothing of it is left listed or waiting")
    func upgradeAtTheMoment() async throws {
        let store = store()
        _ = try await atTheRenewalMoment(of: monthly, in: store)
        let owned = try bought(try await store.purchase(premium, confirmation: .automatic))
        #expect(owned.id == premium)
        #expect(store.snapshot.subscriptions.map(\.product) == [premium])
        #expect(held(in: store).map(\.id) == [premium])
        #expect(await said(in: store).map(\.product) == [premium])
    }

    @Test("an Ask to Buy APPROVED at the renewal moment is the change of plan it would have been a moment later")
    func approvedAtTheMoment() async throws {
        let store = store { $0.purchases[yearly] = .pending }
        _ = try await store.purchase(monthly, confirmation: .automatic)
        #expect(try await store.purchase(yearly, confirmation: .automatic) == .pending)
        clock.advance(by: .seconds(period))
        #expect(await own(monthly, in: store)?.state == .expired(.unstated))
        #expect(store.approvePending(yearly))
        #expect(store.snapshot.subscriptions.map(\.product) == [monthly])
        #expect(await own(monthly, in: store)?.renewal?.nextProduct == yearly)
        #expect(held(in: store).map(\.id) == [monthly])
    }

    @Test("a DOWNGRADE landing at the renewal moment answers to its new name: a control on the new plan acts on it")
    func downgradeLandingAtTheMoment() async throws {
        let store = store()
        _ = try await store.purchase(premium, confirmation: .automatic)
        #expect(try bought(try await store.purchase(monthly, confirmation: .automatic)).id == premium)
        clock.advance(by: .seconds(period))
        // The moment: the plan left says expired, and the plan arrived at waits to be listed.
        #expect(await own(premium, in: store)?.state == .expired(.unstated))
        store.cancelAutoRenew(monthly)
        let status = try #require(await own(monthly, in: store))
        #expect(status.state == .subscribed)
        #expect(status.renewal?.willRenew == false)
        #expect(await own(premium, in: store) == nil)
        #expect(held(in: store).map(\.id) == [monthly])
    }

    @Test("a REFUND at the renewal moment takes the renewal with it: revoked, and nothing listed later")
    func refundAtTheMoment() async throws {
        let store = store()
        _ = try await atTheRenewalMoment(of: monthly, in: store)
        store.revoke(monthly)
        #expect(await own(monthly, in: store)?.state == .revoked)
        #expect(held(in: store).isEmpty)
        // And reading on does not bring it back.
        _ = await store.ownedProducts()
        _ = await store.ownedProducts()
        #expect(await store.ownedProducts().isEmpty)
        #expect(await own(monthly, in: store)?.state == .revoked)
    }

    // MARK: - Said

    @Test(
        "a subscription CHANGED BEFORE ITS FIRST READ is said, not left listed and never spoken of",
        arguments: [0, 3])
    func changedBeforeRead(statusLag: Int) async throws {
        let store = store {
            $0.listsPurchasesAfterReads = 1
            $0.saysStatusAfterReads = statusLag
        }
        store.deliverSubscription(monthly)
        store.cancelAutoRenew(monthly)
        let status = try #require(await own(monthly, in: store))
        #expect(status.state == .subscribed)
        #expect(status.renewal?.willRenew == false)
        #expect(await store.ownedProducts().map(\.id) == [monthly])
    }

    @Test("a price raised before the first read is said with the subscription")
    func priceRaisedBeforeRead() async throws {
        let store = store { $0.listsPurchasesAfterReads = 1 }
        store.deliverSubscription(monthly)
        store.raisePrice(monthly, needsConsent: true)
        #expect(await own(monthly, in: store)?.renewal?.priceIncrease == .awaitingConsent)
    }

    @Test("a subscription whose charge FAILED BEFORE ITS FIRST READ is said to be in billing retry, and then to have lapsed")
    func failedBeforeRead() async throws {
        let store = store {
            $0.listsPurchasesAfterReads = 1
            $0.renewal = .fails
            $0.billingRetryPeriod = .seconds(600)
        }
        store.deliverSubscription(monthly)
        clock.advance(by: .seconds(period))
        #expect(await own(monthly, in: store)?.state == .inBillingRetry)
        clock.advance(by: .seconds(600))
        #expect(await own(monthly, in: store)?.state == .expired(.billingError))
        #expect(await store.ownedProducts().isEmpty)
    }

    @Test("a subscription that RAN OUT OF ITS GRACE PERIOD before its first read is said to be in billing retry")
    func graceRanOutBeforeRead() async throws {
        let store = store {
            $0.listsPurchasesAfterReads = 1
            $0.saysStatusAfterReads = 5
            $0.renewal = .fails
            $0.gracePeriod = .seconds(30)
        }
        store.deliverSubscription(monthly)
        clock.advance(by: .seconds(period))
        #expect(await own(monthly, in: store)?.state == .inGracePeriod(until: clock.now.addingTimeInterval(30)))
        clock.advance(by: .seconds(30))
        #expect(await own(monthly, in: store)?.state == .inBillingRetry)
    }

    // MARK: - What is over

    @Test("renewed now, a REVOKED subscription stays revoked: a refund is not undone by a renewal")
    func renewNowRevoked() async throws {
        let store = store()
        _ = try await store.purchase(monthly, confirmation: .automatic)
        store.revoke(monthly)
        let updates = store.transactionUpdates()
        store.renewNow(monthly)
        store.recoverBilling(monthly)
        store.requestPurchase(season)
        // Nothing was announced before the marker.
        var iterator = updates.makeAsyncIterator()
        #expect(await iterator.next()?.productID == season)
        #expect(await own(monthly, in: store)?.state == .revoked)
        #expect(held(in: store).isEmpty)
    }

    @Test("renewed now, a LAPSED subscription stays lapsed, with its win-back offers")
    func renewNowLapsed() async throws {
        let store = store()
        _ = try await store.purchase(monthly, confirmation: .automatic)
        store.lapse(monthly)
        let lapsed = try #require(await own(monthly, in: store))
        store.renewNow(monthly)
        #expect(await own(monthly, in: store) == lapsed)
        #expect(lapsed.renewal?.winBackOffers == ["odd"])
        #expect(held(in: store).isEmpty)
    }

    @Test("a failed charge RECOVERED, in billing retry or in the grace period, is a new period from now", arguments: [false, true])
    func recovered(inGrace: Bool) async throws {
        let store = store {
            $0.renewal = .fails
            $0.gracePeriod = inGrace ? .seconds(30) : nil
        }
        _ = try await store.purchase(monthly, confirmation: .automatic)
        clock.advance(by: .seconds(period + 5))
        #expect(await own(monthly, in: store)?.isEntitled == inGrace)
        store.recoverBilling(monthly)
        let status = try #require(await own(monthly, in: store))
        #expect(status.state == .subscribed)
        #expect(status.periodStarted == clock.now)
        #expect(status.periodEnds == clock.now.addingTimeInterval(period))
    }

    @Test("renewed now AT THE RENEWAL MOMENT, the period begins from now, after the renewal already made")
    func renewNowAtTheMoment() async throws {
        let store = store()
        _ = try await atTheRenewalMoment(of: monthly, in: store)
        clock.advance(by: .seconds(1))
        store.renewNow(monthly)
        let status = try #require(await own(monthly, in: store))
        #expect(status.state == .subscribed)
        #expect(status.periodStarted == clock.now)
        #expect(store.snapshot.subscriptions.count == 1)
    }

    // MARK: - An offer's own length

    private func withOffers(_ configure: (inout SimulatedStoreFront.Behaviour) -> Void = { _ in }) -> SimulatedStoreFront {
        var behaviour = SimulatedStoreFront.Behaviour()
        behaviour.subscriptionPeriod = .seconds(period)
        behaviour.listsPurchasesAfterReads = 0
        behaviour.showsTheRenewalMoment = false
        configure(&behaviour)
        return SimulatedStoreFront(catalogue: catalogue, products: products, clock: clock, behaviour: behaviour)
    }

    private func signed(_ offer: PurchaseOptions.Offer) -> PurchaseOptions {
        var options = PurchaseOptions(offer: offer)
        options.signature = "signed"
        return options
    }

    @Test("a WEEK FREE of a monthly plan ends after a week of the store's month, and then a whole period at the price")
    func freeTrialLength() async throws {
        let store = withOffers()
        let start = clock.now
        let owned = try bought(try await store.purchase(monthly, confirmation: .automatic))
        #expect(owned.offer?.paymentMode == .freeTrial)
        let trial = period * 7 / 30
        #expect(owned.expirationDate == start.addingTimeInterval(trial))
        clock.advance(to: start.addingTimeInterval(trial))
        let renewed = try #require(await own(monthly, in: store))
        #expect(renewed.offer == nil)
        #expect(renewed.periodStarted == start.addingTimeInterval(trial))
        #expect(renewed.periodEnds == start.addingTimeInterval(trial + period))
    }

    @Test("a week free of a YEARLY plan is a week of the store's year")
    func freeTrialOfAYear() async throws {
        let store = withOffers()
        let owned = try bought(try await store.purchase(yearly, confirmation: .automatic))
        #expect(owned.expirationDate == clock.now.addingTimeInterval(period * 7 / 365))
    }

    @Test("the override gives the introductory offer its length too, used or not")
    func overrideLength() async throws {
        let store = withOffers()
        store.useIntroductoryOffer(in: group)
        let owned = try bought(try await store.purchase(monthly, options: signed(.introductoryOverride), confirmation: .automatic))
        #expect(owned.offer?.kind == .introductory)
        #expect(owned.expirationDate == clock.now.addingTimeInterval(period * 7 / 30))
    }

    @Test("an introductory offer ALREADY USED leaves a plain purchase its whole period")
    func noOfferWholePeriod() async throws {
        let store = withOffers()
        store.useIntroductoryOffer(in: group)
        let owned = try bought(try await store.purchase(monthly, confirmation: .automatic))
        #expect(owned.offer == nil)
        #expect(owned.expirationDate == clock.now.addingTimeInterval(period))
    }

    @Test("THREE MONTHS PAID UP FRONT is one period three months long, bought by someone who lapsed")
    func payUpFrontLength() async throws {
        let store = withOffers()
        store.useIntroductoryOffer(in: group)
        _ = try await store.purchase(monthly, confirmation: .automatic)
        store.lapse(monthly)
        let start = clock.now
        let owned = try bought(try await store.purchase(monthly, options: signed(.promotional("quarter")), confirmation: .automatic))
        #expect(owned.offer?.id == "quarter")
        #expect(owned.expirationDate == start.addingTimeInterval(3 * period))
        clock.advance(to: start.addingTimeInterval(3 * period))
        let renewed = try #require(await own(monthly, in: store))
        #expect(renewed.offer == nil)
        #expect(renewed.periodEnds == start.addingTimeInterval(4 * period))
    }

    @Test("paid up front by a CURRENT subscriber, it waits for the renewal, and the renewal is three months long")
    func payUpFrontAtRenewal() async throws {
        let store = withOffers()
        store.useIntroductoryOffer(in: group)
        let start = clock.now
        _ = try await store.purchase(monthly, confirmation: .automatic)
        let held = try bought(try await store.purchase(monthly, options: signed(.promotional("quarter")), confirmation: .automatic))
        #expect(held.offer == nil)
        #expect(held.expirationDate == start.addingTimeInterval(period))
        clock.advance(to: start.addingTimeInterval(period))
        let renewed = try #require(await own(monthly, in: store))
        #expect(renewed.offer?.id == "quarter")
        #expect(renewed.periodEnds == start.addingTimeInterval(4 * period))
    }

    @Test("an offer PAID AS IT GOES is billed period by period, each a whole one")
    func payAsYouGoLength() async throws {
        let store = withOffers()
        store.useIntroductoryOffer(in: group)
        _ = try await store.purchase(monthly, confirmation: .automatic)
        store.lapse(monthly)
        let owned = try bought(try await store.purchase(monthly, options: signed(.promotional("discount")), confirmation: .automatic))
        #expect(owned.offer?.id == "discount")
        #expect(owned.expirationDate == clock.now.addingTimeInterval(period))
    }

    @Test("an offer whose length CANNOT BE SAID runs the product's period, rather than none")
    func unsayableLength() async throws {
        let store = withOffers()
        store.useIntroductoryOffer(in: group)
        _ = try await store.purchase(monthly, confirmation: .automatic)
        store.lapse(monthly)
        let owned = try bought(try await store.purchase(monthly, options: PurchaseOptions(offer: .winBack("odd")), confirmation: .automatic))
        #expect(owned.offer?.kind == .winBack)
        #expect(owned.expirationDate == clock.now.addingTimeInterval(period))
    }

    @Test("on the MONTHLY PLAN a week free does not shorten the first month: the commitment is counted in months")
    func freeTrialOnACommitment() async throws {
        let plan = BillingPlanTerms(
            plan: .monthly, billingDisplayPrice: "14.99", billingPrice: 14.99, billingPeriod: .months(1),
            commitmentDisplayPrice: "179.88", commitmentPrice: 179.88, commitmentPeriod: .years(1), offers: [weekFree])
        let store = withOffers()
        store.productsOnSale = [
            StoreProduct(
                id: yearly, displayName: "Yearly", displayPrice: "149.99", price: 149.99,
                subscription: .init(group: group, period: .years(1), billingPlans: [plan]))
        ]
        let owned = try bought(
            try await store.purchase(yearly, options: PurchaseOptions(billingPlan: .monthly), confirmation: .automatic))
        #expect(owned.offer?.paymentMode == .freeTrial)
        #expect(owned.expirationDate == clock.now.addingTimeInterval(period))
    }

    // MARK: - A commitment, and a change of plan

    private func committed(_ configure: (inout SimulatedStoreFront.Behaviour) -> Void = { _ in }) async throws -> SimulatedStoreFront {
        let store = withOffers(configure)
        store.useIntroductoryOffer(in: group)
        _ = try await store.purchase(yearly, options: PurchaseOptions(billingPlan: .monthly), confirmation: .automatic)
        return store
    }

    /// Apple: "Downgrades are deferred. When a customer selects a lower-tier plan, the change
    /// takes effect at the end of the current 12-month commitment."
    @Test("a change of plan bought DURING A COMMITMENT waits for the commitment's end, not for the next month")
    func changeWaitsForTheCommitment() async throws {
        let store = try await committed()
        let start = clock.now
        #expect(try bought(try await store.purchase(monthly, confirmation: .automatic)).id == yearly)
        for month in 2...12 {
            clock.advance(to: start.addingTimeInterval(Double(month - 1) * period))
            let held = try #require(await own(yearly, in: store), "month \(month)")
            #expect(held.state == .subscribed)
            #expect(held.commitment?.billingPeriod == month)
            #expect(held.renewal?.nextProduct == monthly)
            #expect(await own(monthly, in: store) == nil)
        }
        // The twelfth month over: now it is the plan changed to, sold by itself.
        clock.advance(to: start.addingTimeInterval(12 * period))
        let changed = try #require(await own(monthly, in: store))
        #expect(changed.state == .subscribed)
        #expect(changed.periodStarted == start.addingTimeInterval(12 * period))
        #expect(changed.commitment == nil)
        #expect(changed.renewal?.commitment == nil)
        #expect(changed.renewal?.nextProduct == monthly)
        #expect(await own(yearly, in: store) == nil)
        #expect(await store.ownedProducts().map(\.id) == [monthly])
    }

    @Test("the clock JUMPING past the whole commitment, the change still lands at its end, and no sooner")
    func changeAfterAJump() async throws {
        let store = try await committed()
        let start = clock.now
        _ = try await store.purchase(monthly, confirmation: .automatic)
        clock.advance(to: start.addingTimeInterval(13.5 * period))
        let changed = try #require(await own(monthly, in: store))
        // Twelve months of the commitment, then one whole period of the new plan, and into the next.
        #expect(changed.periodStarted == start.addingTimeInterval(13 * period))
        #expect(changed.commitment == nil)
        #expect(store.snapshot.subscriptions.map(\.product) == [monthly])
    }

    @Test("renewed now in the middle of a commitment, a change of plan is still waiting; renewed now in its last month, it lands")
    func renewNowDuringACommitment() async throws {
        let store = try await committed()
        _ = try await store.purchase(monthly, confirmation: .automatic)
        store.renewNow(yearly)
        let second = try #require(await own(yearly, in: store))
        #expect(second.commitment?.billingPeriod == 2)
        #expect(second.renewal?.nextProduct == monthly)
        for _ in 3...12 { store.renewNow(yearly) }
        #expect(await own(yearly, in: store)?.commitment?.billingPeriod == 12)
        store.renewNow(yearly)
        #expect(await own(monthly, in: store)?.commitment == nil)
        #expect(await own(yearly, in: store) == nil)
    }

    @Test("with NO change of plan, a commitment that ends begins another, as before")
    func commitmentBeginsAgain() async throws {
        let store = try await committed()
        let start = clock.now
        clock.advance(to: start.addingTimeInterval(12 * period))
        let held = try #require(await own(yearly, in: store))
        #expect(held.commitment?.billingPeriod == 1)
        #expect(held.commitment?.endsAt == start.addingTimeInterval(24 * period))
    }

    @Test("an UPGRADE during a commitment is at once, and ends the commitment")
    func upgradeEndsTheCommitment() async throws {
        let store = try await committed()
        let owned = try bought(try await store.purchase(premium, confirmation: .automatic))
        #expect(owned.id == premium)
        #expect(await own(premium, in: store)?.commitment == nil)
        #expect(await own(yearly, in: store) == nil)
    }

    @Test("a commitment CANCELLED with a change of plan waiting ends at its end: nothing is changed to")
    func cancelledCommitmentWithAChangeWaiting() async throws {
        let store = try await committed()
        let start = clock.now
        store.cancelAutoRenew(yearly)
        _ = try await store.purchase(monthly, confirmation: .automatic)
        clock.advance(to: start.addingTimeInterval(12 * period))
        #expect(await own(yearly, in: store)?.state == .expired(.autoRenewDisabled))
        #expect(await own(monthly, in: store) == nil)
        #expect(await store.ownedProducts().isEmpty)
    }

    // MARK: - The plan held, bought again

    /// Measured against real StoreKit (`habitRebuyWithAutoRenewOff`): the transaction held
    /// comes back, and auto-renew stays off. Buying is not resubscribing.
    @Test("the plan held, bought again with AUTO-RENEW OFF, is handed back, and auto-renew stays off")
    func rebuyWithAutoRenewOff() async throws {
        let store = store()
        let first = try bought(try await store.purchase(monthly, confirmation: .automatic))
        store.cancelAutoRenew(monthly)
        let again = try bought(try await store.purchase(monthly, confirmation: .automatic))
        #expect(again == first)
        #expect(await own(monthly, in: store)?.renewal?.willRenew == false)
        #expect(store.snapshot.subscriptions.count == 1)
        // And so it lapses at the end of its period, as it was going to.
        clock.advance(by: .seconds(period))
        #expect(await own(monthly, in: store)?.state == .expired(.autoRenewDisabled))
    }

    @Test("the plan held, bought again with a DOWNGRADE WAITING, is handed back, and the downgrade still waits")
    func rebuyWithADowngradeWaiting() async throws {
        let store = store()
        let first = try bought(try await store.purchase(premium, confirmation: .automatic))
        _ = try await store.purchase(monthly, confirmation: .automatic)
        #expect(try bought(try await store.purchase(premium, confirmation: .automatic)) == first)
        #expect(await own(premium, in: store)?.renewal?.nextProduct == monthly)
    }

    // MARK: - Non-renewing, delivered

    @Test("a non-renewing subscription DELIVERED twice at one instant is two purchases, as two bought are")
    func deliveredAtOneInstant() async throws {
        let store = store()
        store.deliver(season)
        store.deliver(season)
        _ = try await store.purchase(season, confirmation: .automatic)
        let purchases = store.snapshot.listed.filter { $0.id == season }
        #expect(purchases.count == 3)
        #expect(Set(purchases.map(\.purchaseDate)).count == 3)
        #expect(purchases.map(\.purchaseDate).min() == clock.now)
    }

    @Test("the SAME transaction delivered twice is still one purchase: announced twice, as the real store can")
    func sameTransactionTwice() async throws {
        let store = store()
        let purchase = OwnedProduct(id: season, originalPurchaseDate: clock.now)
        store.deliver(purchase)
        store.deliver(purchase)
        #expect(store.snapshot.listed == [purchase])
    }

    @Test("an unlock delivered twice at one instant is one unlock: only time bought is bought again")
    func unlockDeliveredTwice() async throws {
        let pro: ProductID = "com.example.pro"
        let store = SimulatedStoreFront(catalogue: [.unlock(pro)], clock: clock)
        store.deliver(pro)
        store.deliver(pro)
        #expect(store.snapshot.unlisted.count == 1)
    }

    // MARK: - Scenarios

    @Test("a scenario's offers are ADDED to what the store sells: billing plans and a bundle's contents are kept")
    func scenarioKeepsPlans() async throws {
        let store = withOffers()
        store.apply(try Scenario(parsing: "promo=spring; winback=back; intro=eligible; period=60s", catalogue: catalogue))
        let sold = try #require(try await store.products().first { $0.id == yearly }?.subscription)
        #expect(sold.billingPlans == [monthlyPlan])
        #expect(sold.bundledSubscriptions.map(\.product) == ["com.example.other"])
        #expect(sold.promotionalOffers.map(\.id) == ["spring"])
        #expect(sold.winBackOffers.map(\.id) == ["back"])
        // And so the plan can still be bought on.
        let owned = try bought(
            try await store.purchase(yearly, options: PurchaseOptions(billingPlan: .monthly), confirmation: .automatic))
        #expect(owned.id == yearly)
        #expect(store.snapshot.subscriptions.first { $0.product == yearly }?.commitment?.billingPeriods == 12)
    }
}

@Suite("waitUntil", .timeLimit(.minutes(1)))
struct WaitUntilTests {
    @Test("in a CANCELLED task it gives up at once, rather than spinning until the timeout")
    func cancelled() async {
        let clock = ContinuousClock()
        let started = clock.now
        let task = Task { () -> (held: Bool, asked: Int) in
            withUnsafeCurrentTask { $0?.cancel() }
            var asked = 0
            let held = await waitUntil(timeout: .seconds(30)) {
                asked += 1
                return false
            }
            return (held, asked)
        }
        let result = await task.value
        #expect(!result.held)
        #expect(result.asked == 2)
        #expect(clock.now - started < .seconds(10))
    }

    @Test("cancelled as the condition comes true, it says so")
    func cancelledButTrue() async {
        let task = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            var asked = 0
            return await waitUntil(timeout: .seconds(30)) {
                asked += 1
                return asked == 2
            }
        }
        #expect(await task.value)
    }

    @Test("it returns as soon as the condition holds, and false when the time runs out")
    func ordinary() async {
        #expect(await waitUntil { true })
        #expect(await waitUntil(timeout: .milliseconds(20)) { false } == false)
    }
}

#endif
