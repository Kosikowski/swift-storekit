//
//  SimulatedStoreFront.swift
//  PurchaseSimulator
//
//  A store with no StoreKit in it, and with StoreKit's awkwardness left in.
//
//  For unit tests, SwiftUI previews, UI tests, screenshots, and a debug build being
//  poked at by hand. It is a *fake*, not a stub: it remembers what was bought, the
//  way the real store does for the account, and it keeps the real store's bad habits
//  on purpose, because a politer fake hides the bugs those habits cause.
//
//  · **It lists a purchase one read late.** The real store lists a purchase about a
//    second after `purchase()` returns. The first fake written for this listed at
//    once, and the bug it hid — Buy appearing to do nothing until relaunch — shipped.
//  · **It answers a cancelled task with nothing**, as the real store was measured to —
//    about what is owned, and about what is for sale: a cancelled request for products
//    comes back as an empty list, not an error.
//  · **Buying something already owned hands back the original**, original date and
//    all. That is what makes a trial one trial.
//  · **The account may own things this device has not heard of** — bought on another
//    device, or before a reinstall — which turn up when bought again or restored.
//
//  The store is in three files: this one, which is what it holds and what it answers;
//  `+Events`, what happens to the account without the app asking; and `+Rules`, what a
//  purchase comes to and what the clock does, as changes to the state under one lock.
//
//  **The whole file exists only in DEBUG builds**, and the other two with it. A store that hands out purchases
//  for nothing must not be in a binary that ships, and a preprocessor guard round a
//  call site is a guard somebody can move. Absent is safer than disabled. Note that
//  Xcode gives a package target `DEBUG` by the *name* of the build configuration: a
//  configuration called `Screenshots` does not get it, one called
//  `Debug-Screenshots` does (spike/README.md).
//

#if DEBUG

import Foundation
public import PurchaseCore
import Synchronization

/// An in-memory store for tests, previews and debug builds.
public final class SimulatedStoreFront: StoreFront, StoreDiagnosing, SubscriptionStatusReading,
    IntroductoryEligibilityReading
{
    /// What the store holds at this instant.
    public struct Snapshot: Hashable, Sendable {
        /// Listed: what `ownedProducts()` answers with.
        public let listed: [OwnedProduct]
        /// Bought, and not listed yet.
        public let unlisted: [OwnedProduct]
        /// Owned by the account, unknown to this device.
        public let earlier: [OwnedProduct]
        public let pending: Set<ProductID>
        /// Listed by the store with a signature that does not check out: counted by
        /// nobody, and reported only by `diagnose()`.
        public let unverified: Set<ProductID>
        /// Every subscription status the store keeps, whether or not it says it yet.
        public let subscriptions: [HeldSubscription]
    }

    /// A subscription's status, and whether the store says it yet: a status for a purchase
    /// is said once the purchase is listed, as it lags with the listing on the Mac.
    struct SubscriptionRecord {
        var status: HeldSubscription
        var isSaid: Bool
        /// A renewal made and not yet listed: the status it becomes once it is.
        var renewal: HeldSubscription?
        /// Reads of the statuses still to go before this one is said (`saysStatusAfterReads`).
        var readsUntilSaid = 0
        /// Renewals still to come at the offer the status carries.
        var offerPeriodsLeft = 0
    }

    struct Unlisted {
        var product: OwnedProduct
        var readsUntilListed: Int
    }

    struct State {
        var behaviour: Behaviour
        var products: [StoreProduct]
        var listed: [OwnedProduct] = []
        var unlisted: [Unlisted] = []
        var earlier: [OwnedProduct] = []
        /// Waiting for approval, with what the purchase asked for.
        var pending: [ProductID: PurchaseOptions] = [:]
        var unverified: Set<ProductID> = []
        var subscriptions: [SubscriptionRecord] = []
        /// Groups whose introductory offer the account has used, here or anywhere else.
        var usedIntroductoryOffer: Set<SubscriptionGroupID> = []
        /// The first answer given about each group, kept as StoreKit keeps it.
        var firstEligibility: [SubscriptionGroupID: Bool] = [:]
        var lastPurchaseOptions: PurchaseOptions?
        var nextListener = 0
        var listeners: [Int: AsyncStream<TransactionUpdate>.Continuation] = [:]
        /// Asked for outside the app while nobody listened: handed to the first who does.
        var unheardRequests: [RequestedPurchase] = []
        var nextTransactionID: UInt64 = 1_000
        /// Whether `products` were made up from the catalogue, and so follow the behaviour.
        var madeUpProducts: Bool

        /// A subscription transaction's identifier, new each time, as the real store's are.
        mutating func transactionID() -> UInt64 {
            nextTransactionID += 1
            return nextTransactionID
        }
    }

    public let catalogue: Catalogue

    /// Close it to hold "what is owned" shut: the store has not answered yet, which
    /// is how every launch begins.
    public let ownershipGate = AnswerGate()
    /// Close it to hold the catalogue shut: a slow network. What is owned must still
    /// be answered, and nothing must wait for this.
    public let catalogueGate = AnswerGate()
    /// Close it to hold a purchase open: **the payment sheet is up**, which is the
    /// state of a purchase a person sees for longest, and the one in which a second
    /// tap, a closed window or a Buy button that has not been disabled does its
    /// damage. What the purchase comes to is decided when the gate opens, so a test
    /// can change its mind — set `behaviour.purchase = .cancelled`, then open.
    public let purchaseGate = AnswerGate()
    /// The same for a restore: the store is asking for a password.
    public let restoreGate = AnswerGate()

    /// The store's own clock: what a scenario's ages become dates against.
    let clock: any TimeProviding
    let state: Mutex<State>

    /// - Parameters:
    ///   - products: what the store says it sells. Left out, plausible ones are made up
    ///     from the catalogue: unlocks at 9.99, trials free.
    ///   - owned: owned and listed from the start, as `seed(_:)` would make them. Every
    ///     app's tests wrote this initialiser for themselves.
    public init(
        catalogue: Catalogue,
        products: [StoreProduct]? = nil,
        owned: [OwnedProduct] = [],
        clock: any TimeProviding = SystemClock(),
        behaviour: Behaviour = Behaviour()
    ) {
        self.catalogue = catalogue
        self.clock = clock
        self.state = Mutex(
            State(
                behaviour: behaviour, products: products ?? Self.plausibleProducts(for: catalogue, behaviour: behaviour),
                listed: owned, madeUpProducts: products == nil))
    }

    // MARK: - Arranging

    /// How the store misbehaves. Change it at any time.
    public var behaviour: Behaviour {
        get { state.withLock { $0.behaviour } }
        set {
            state.withLock { state in
                state.behaviour = newValue
                if state.madeUpProducts { state.products = Self.plausibleProducts(for: catalogue, behaviour: newValue) }
            }
        }
    }

    /// What the store holds at this instant: listed, bought and not yet listed, owned
    /// elsewhere, and pending approval. For a test to assert on; reading it does not
    /// count as a read of what is owned, and lists nothing sooner.
    public var snapshot: Snapshot {
        state.withLock {
            Snapshot(
                listed: $0.listed, unlisted: $0.unlisted.map(\.product), earlier: $0.earlier,
                pending: Set($0.pending.keys), unverified: $0.unverified, subscriptions: $0.subscriptions.map(\.status))
        }
    }

    /// What the store sells, as `products()` answers: names, prices, and a subscription's
    /// period and offers. Change it to put an offer on sale, or take one off.
    public var productsOnSale: [StoreProduct] {
        get { state.withLock { $0.products } }
        set {
            state.withLock { state in
                state.products = newValue
                state.madeUpProducts = false
            }
        }
    }

    /// The account has used the introductory offer in `group` — here, on another device,
    /// or years ago. One per group per account `[Apple]`.
    public func useIntroductoryOffer(in group: SubscriptionGroupID) {
        state.withLock { _ = $0.usedIntroductoryOffer.insert(group) }
    }

    /// What the last purchase asked for beyond its product — the offer and its signature,
    /// the billing plan, an account token — as it reached the store. Nil until something is
    /// bought.
    public var lastPurchaseOptions: PurchaseOptions? { state.withLock { $0.lastPurchaseOptions } }

    /// How many are listening to the updates stream. A store that has only been
    /// constructed should not be among them.
    public var listenerCount: Int { state.withLock { $0.listeners.count } }

    /// Owned and listed from the start, with no announcement: the account as the app
    /// finds it at launch.
    public func seed(_ product: OwnedProduct) {
        state.withLock { state in
            state.listed.removeAll { $0.id == product.id }
            state.listed.append(product)
        }
    }

    /// Owned since `age` ago. `seed("trial", age: .seconds(14 * 86_400 - 300))` is a
    /// fortnight's trial with five minutes left.
    public func seed(_ id: ProductID, age: Duration = .zero, ownership: Ownership = .purchased) {
        seed(OwnedProduct(id: id, originalPurchaseDate: date(ago: age), ownership: ownership))
    }

    /// A trial with `remaining` left to run — or, negative, over by that much.
    ///
    ///     store.seedTrial("com.example.trial", remaining: .seconds(300))
    public func seedTrial(_ id: ProductID, remaining: Duration) {
        guard let terms = catalogue.entry(for: id)?.trialTerms else {
            preconditionFailure("\(id) is not a trial in this catalogue")
        }
        seed(id, age: terms.duration - remaining)
    }

    /// Owned by the account, and **not known to this device**: bought on another
    /// device, or before a reinstall. Buying it, or a restore, brings it here with
    /// its original date.
    public func seedEarlierPurchase(_ product: OwnedProduct) {
        state.withLock { state in
            state.earlier.removeAll { $0.id == product.id }
            state.earlier.append(product)
        }
    }

    /// The same, bought `age` ago by this store's clock — and, with `ownership`, a
    /// family member's purchase this device has yet to hear of.
    public func seedEarlierPurchase(
        _ id: ProductID, age: Duration, ownership: Ownership = .purchased
    ) {
        seedEarlierPurchase(
            OwnedProduct(id: id, originalPurchaseDate: date(ago: age), ownership: ownership))
    }

    /// The store lists this product, and **its signature does not check out**: a
    /// customer who paid, and whose purchase the app must not count. `ownedProducts()`
    /// leaves it out, as the real adapter does, so the app sees someone who owns
    /// nothing; `diagnose()` is where it shows. For an app's "I paid and it is locked"
    /// support path, which nothing else here can reach.
    public func seedUnverified(_ id: ProductID) {
        state.withLock { _ = $0.unverified.insert(id) }
    }

    /// A subscription status, as the account has it at launch: said at once, and listed if
    /// it is entitled — or not listed, if it is not. Replaces the status of the same product
    /// and ownership.
    public func seedSubscription(_ status: HeldSubscription) {
        state.withLock { Self.record(status, in: &$0) }
    }

    // MARK: - StoreFront

    public func products() async throws(PurchaseError) -> [StoreProduct] {
        await catalogueGate.pass()
        let cancelled = Task.isCancelled
        let (script, products, silent) = state.withLock {
            ($0.behaviour.catalogue, $0.products, $0.behaviour.answersNothingWhenCancelled)
        }
        // As measured against the real store: a cancelled request is not refused, it
        // is answered — with nothing, which reads as a store that sells nothing.
        if cancelled, silent { return [] }
        switch script {
        case .loads: return products
        case let .loadsOnly(identifiers): return products.filter { identifiers.contains($0.id) }
        case let .fails(error): throw error
        }
    }

    public func ownedProducts() async -> [OwnedProduct] {
        await ownershipGate.pass()
        let cancelled = Task.isCancelled
        let now = clock.now
        let (answer, updates, listeners) = state.withLock { state in
            // Time passes whether or not anybody is told.
            let updates = Self.advanceSubscriptions(to: now, in: &state)
            let listeners = Array(state.listeners.values)
            // As measured against the real store: a cancelled task is told nothing,
            // which reads exactly like owning nothing.
            if cancelled, state.behaviour.answersNothingWhenCancelled { return ([OwnedProduct](), updates, listeners) }
            let answer = state.listed
            // Listed for the *next* read, not this one.
            for index in state.unlisted.indices { state.unlisted[index].readsUntilListed -= 1 }
            let ready = state.unlisted.filter { $0.readsUntilListed <= 0 }.map(\.product)
            state.unlisted.removeAll { $0.readsUntilListed <= 0 }
            state.listed.append(contentsOf: ready)
            Self.say(ready, in: &state)
            return (answer, updates, listeners)
        }
        // Outside the lock, as in `announce(_:_:)`.
        for update in updates { for listener in listeners { listener.yield(update) } }
        return answer
    }

    // MARK: - SubscriptionStatusReading

    /// Every status the store says for each group asked about. Held shut with what is
    /// owned; and a cancelled task is told nothing, which for a status read is an empty
    /// array — "never subscribed" — as measured against the real store.
    public func subscriptionStatuses(in groups: Set<SubscriptionGroupID>) async -> [SubscriptionGroupID: [HeldSubscription]] {
        await ownershipGate.pass()
        let cancelled = Task.isCancelled
        let now = clock.now
        let (answer, updates, listeners) = state.withLock { state in
            let updates = Self.advanceSubscriptions(to: now, in: &state)
            let silent = cancelled && state.behaviour.answersNothingWhenCancelled
            var answer: [SubscriptionGroupID: [HeldSubscription]] = [:]
            for group in groups {
                answer[group] = silent ? [] : state.subscriptions.filter { $0.isSaid && $0.status.group == group }.map(\.status)
            }
            // Said from the *next* read of the statuses, as a listing is from the next read.
            for index in state.subscriptions.indices where state.subscriptions[index].readsUntilSaid > 0 {
                state.subscriptions[index].readsUntilSaid -= 1
                if state.subscriptions[index].readsUntilSaid == 0 { state.subscriptions[index].isSaid = true }
            }
            return (answer, updates, Array(state.listeners.values))
        }
        for update in updates { for listener in listeners { listener.yield(update) } }
        return answer
    }

    public func purchase(
        _ id: ProductID, options: PurchaseOptions, confirmation: PurchaseConfirmation
    ) async throws(PurchaseError) -> PurchaseOutcome {
        guard catalogue.contains(id) else { throw .productUnavailable }
        await purchaseGate.pass()
        // Dated when it goes through, not when the sheet went up.
        let now = clock.now
        let catalogue = catalogue
        let result: Result<PurchaseOutcome, PurchaseError> = update { state in
            state.lastPurchaseOptions = options
            let script = state.behaviour.purchases[id] ?? state.behaviour.purchase
            switch script {
            case let .fails(error):
                return (.failure(error), [])
            case .cancelled:
                return (.success(.cancelled), [])
            case .pending, .succeeds:
                // Refused before anything is bought, or anybody is asked.
                if let refusal = Self.refusal(of: options, for: id, in: state, catalogue: catalogue) {
                    return (.failure(.offerRefused(refusal)), [])
                }
                if let plan = options.billingPlan, plan != .upFront,
                    state.products.first(where: { $0.id == id })?.subscription?.billingPlans.contains(where: { $0.plan == plan }) != true
                {
                    return (.failure(.unsupported), [])
                }
                guard script == .succeeds else {
                    state.pending[id] = options
                    return (.success(.pending), [])
                }
                return (.success(.purchased(
                    Self.buy(id, offer: options.offer, plan: options.billingPlan, at: now, in: &state, catalogue: catalogue))), [])
            }
        }
        return try result.get()
    }

    // MARK: - IntroductoryEligibilityReading

    /// Whether the account has used the introductory offer in each group, **as StoreKit
    /// answers it: the first answer about a group is kept** (`keepsFirstEligibilityAnswer`),
    /// before and after the offer is used, as measured (spike/README.md).
    public func introductoryEligibility(in groups: Set<SubscriptionGroupID>) async -> [SubscriptionGroupID: Bool] {
        state.withLock { state in
            var answer: [SubscriptionGroupID: Bool] = [:]
            for group in groups {
                let now = !state.usedIntroductoryOffer.contains(group)
                if state.behaviour.keepsFirstEligibilityAnswer {
                    answer[group] = state.firstEligibility[group] ?? now
                    state.firstEligibility[group] = answer[group]
                } else {
                    answer[group] = now
                }
            }
            return answer
        }
    }

    public func restorePurchases() async throws(PurchaseError) -> RestoreOutcome {
        await restoreGate.pass()
        let result: Result<RestoreOutcome, PurchaseError> = state.withLock { state in
            switch state.behaviour.restore {
            case let .fails(error): return .failure(error)
            case .cancelled: return .success(.cancelled)
            case .succeeds: break
            }
            if state.behaviour.restoreListsEarlierPurchases {
                // What this device already holds stays, unless the account's own copy
                // is arriving in place of somebody else's.
                for product in state.earlier {
                    if let held = Self.held(product.id, in: state), !Self.outranks(product, held) { continue }
                    state.listed.removeAll { $0.id == product.id }
                    state.unlisted.removeAll { $0.product.id == product.id }
                    state.listed.append(product)
                }
                state.earlier = []
            }
            return .success(.completed)
        }
        return try result.get()
    }

    /// Any number of listeners, each **registered before this returns** — so an
    /// event announced on the very next line is not lost to a subscription still
    /// being set up somewhere else.
    public func transactionUpdates() -> AsyncStream<TransactionUpdate> {
        let (stream, continuation) = AsyncStream<TransactionUpdate>.makeStream()
        let token = state.withLock { state -> Int in
            state.nextListener += 1
            state.listeners[state.nextListener] = continuation
            for request in state.unheardRequests { continuation.yield(.purchaseRequested(request)) }
            state.unheardRequests = []
            return state.nextListener
        }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.listeners.removeValue(forKey: token) }
        }
        return stream
    }

    // MARK: - StoreDiagnosing

    public func diagnose() async -> StoreDiagnosis {
        let (script, products, listed, unverified) = state.withLock {
            ($0.behaviour.catalogue, $0.products, $0.listed, $0.unverified.count)
        }
        // What `products()` would hand back right now, without waiting at the gate.
        let received: Set<ProductID> = switch script {
        case .loads: Set(products.map(\.id))
        case let .loadsOnly(identifiers): Set(products.map(\.id)).intersection(identifiers)
        case .fails: []
        }
        var failure: PurchaseError?
        if case let .fails(error) = script { failure = error }
        return StoreDiagnosis(
            requested: catalogue.identifiers,
            received: received.intersection(catalogue.identifiers),
            catalogueFailure: failure,
            verifiedEntitlements: listed.filter { catalogue.contains($0.id) }.count,
            unverifiedEntitlements: unverified,
            foreignEntitlements: listed.filter { !catalogue.contains($0.id) }.count,
            environment: "Simulated")
    }

    // MARK: - Private

    /// Changes the state, then tells every listener — outside the lock, because a
    /// listener going away takes the same lock to unregister.
    func announce(_ announced: TransactionUpdate, _ change: (inout State) -> Void) {
        update { state -> ((), [TransactionUpdate]) in
            change(&state)
            return ((), [announced])
        }
    }

    /// Changes the state as it is now — what the clock has done to every subscription
    /// first — and tells every listener what happened, outside the lock.
    func update<Result>(_ change: (inout State) -> (Result, [TransactionUpdate])) -> Result {
        let now = clock.now
        let (result, updates, listeners) = state.withLock { state in
            var updates = Self.advanceSubscriptions(to: now, in: &state)
            let (result, more) = change(&state)
            updates += more
            return (result, updates, Array(state.listeners.values))
        }
        for update in updates { for listener in listeners { listener.yield(update) } }
        return result
    }

    func date(ago age: Duration) -> Date {
        clock.now.addingTimeInterval(-age.timeInterval)
    }

    /// Unlocks at 9.99, trials free, and subscriptions at 9.99 a period — a month, or the
    /// store's `subscriptionPeriod` as near as a billing period says it — with no offers.
    static func plausibleProducts(for catalogue: Catalogue, behaviour: Behaviour) -> [StoreProduct] {
        catalogue.entries.map { entry in
            let name = entry.id.rawValue.split(separator: ".").last.map(String.init) ?? entry.id.rawValue
            let isTrial = entry.trialTerms != nil
            var shareable = false
            if case .unlock(.honoured) = entry.kind { shareable = true }
            if case let .subscription(terms) = entry.kind { shareable = terms.familySharing == .honoured }
            return StoreProduct(
                id: entry.id, displayName: name.capitalized, description: "",
                displayPrice: isTrial ? "Free" : "$9.99", price: isTrial ? 0 : Decimal(string: "9.99")!,
                isFamilyShareable: shareable,
                subscription: entry.subscriptionTerms.map { terms in
                    StoreProduct.Subscription(group: terms.group, period: billingPeriod(behaviour.subscriptionPeriod))
                })
        }
    }

    static func billingPeriod(_ duration: Duration) -> BillingPeriod {
        let days = max(1, Int(duration.components.seconds / 86_400))
        if days % 365 == 0 { return .years(days / 365) }
        if days % 30 == 0 { return .months(days / 30) }
        if days % 7 == 0 { return .weeks(days / 7) }
        return .days(days)
    }
}

/// A copy, changed.
protocol Changeable {}

extension Changeable {
    func with(_ change: (inout Self) -> Void) -> Self {
        var copy = self
        change(&copy)
        return copy
    }
}

extension HeldSubscription: Changeable {}
extension Renewal: Changeable {}
extension SubscriptionCommitment: Changeable {}
extension CommitmentRenewal: Changeable {}

#endif
