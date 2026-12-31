//
//  SimulatedStoreFront+Events.swift
//  PurchaseSimulator
//
//  What happens to the account without the app asking: a subscription renewed, cancelled,
//  lapsed or refunded; a purchase delivered from another device, approved by a parent or
//  asked for on the App Store. Each announced as the real store announces it, and each a
//  control a test, a scenario or the debug panel can use.
//

#if DEBUG

import Foundation
public import PurchaseCore
import Synchronization

extension SimulatedStoreFront {
    // MARK: - Things that happen by themselves

    /// A subscription's status changes by itself — renewed, cancelled, into a grace period
    /// or billing retry, lapsed — and the store says so on the updates stream. The listing
    /// follows at once: an entitled status is listed, anything else is not.
    public func changeSubscription(_ status: HeldSubscription) {
        announce(.subscriptionChanged(status)) { Self.record(status, in: &$0) }
    }

    /// The person switches auto-renew off — in Manage Subscriptions, or anywhere else. The
    /// subscription runs to the end of its period and then lapses. Announced, as the Mac
    /// was measured to announce it; the iOS simulator says nothing until the renewal.
    ///
    /// **During a 12-month commitment the monthly billing goes on**: the renewal still says it
    /// will renew, and only the commitment's own renewal says it ends with the commitment
    /// `[Apple]`.
    public func cancelAutoRenew(_ id: ProductID) {
        change(id) { status in
            if status.renewal?.commitment != nil {
                status.renewal?.commitment?.willRenew = false
            } else {
                status.renewal = Self.renewal(of: status).with { $0.willRenew = false }
            }
        }
    }

    /// Auto-renew switched back on, before the period — or the commitment — ended.
    public func resumeAutoRenew(_ id: ProductID) {
        change(id) { status in
            status.renewal = Self.renewal(of: status).with { renewal in
                renewal.willRenew = true
                renewal.commitment?.willRenew = true
            }
        }
    }

    /// The price is going up: awaiting consent, or only notified of. Unagreed, the
    /// subscription lapses at the end of its period `[Apple]`.
    public func raisePrice(_ id: ProductID, needsConsent: Bool) {
        change(id) { status in
            status.renewal = Self.renewal(of: status).with { $0.priceIncrease = needsConsent ? .awaitingConsent : .agreed }
        }
    }

    /// It lapses now, as `SKTestSession.expireSubscription` makes it: expired, auto-renew
    /// off, no longer listed.
    public func lapse(_ id: ProductID) {
        let now = clock.now
        let products = productsOnSale
        change(id) { status in
            status.periodEnds = min(status.periodEnds, now)
            status = Self.lapsed(status, .autoRenewDisabled, products: products)
        }
    }

    /// A new period begins now, as `SKTestSession.forceRenewalOfSubscription` makes one — or
    /// as a failed charge finally goes through, which sets a new billing date. The renewal
    /// is announced, and listed late, as a purchase is.
    ///
    /// **Nothing for one that is over** — expired, or revoked — as with every other control:
    /// a renewal is of a subscription, and a refund or a lapse is not undone by one. Buying
    /// it again is what brings it back.
    public func renewNow(_ id: ProductID) {
        let now = clock.now
        update { state -> ((), [TransactionUpdate]) in
            guard let index = Self.index(of: id, in: state) else { return ((), []) }
            let record = state.subscriptions[index]
            let current = record.renewal ?? record.status
            switch current.state {
            case .subscribed, .inGracePeriod, .inBillingRetry: break
            case .expired, .revoked, .unrecognised: return ((), [])
            }
            let (next, offerPeriodsLeft) = Self.renewed(current, startingAt: now, offerPeriodsLeft: record.offerPeriodsLeft, in: &state)
            Self.unlist(record.status, in: &state)
            state.subscriptions[index] = SubscriptionRecord(status: next, isSaid: true, offerPeriodsLeft: offerPeriodsLeft)
            let product = Self.owned(next)
            Self.hold(product, in: &state)
            return ((), [.granted(product)])
        }
    }

    /// The failed charge goes through. The same as `renewNow`.
    public func recoverBilling(_ id: ProductID) {
        renewNow(id)
    }

    /// A subscription arriving from outside the app — started on another device, or shared
    /// by a family member — for a period from now: announced, listed late as a purchase is,
    /// and its status said once it is listed.
    public func deliverSubscription(_ id: ProductID, ownership: Ownership = .purchased) {
        guard let terms = catalogue.entry(for: id)?.subscriptionTerms else {
            preconditionFailure("\(id) is not a subscription in this catalogue")
        }
        let now = clock.now
        update { state -> ((), [TransactionUpdate]) in
            let status = HeldSubscription(
                product: id, group: terms.group, ownership: ownership, state: .subscribed, firstSubscribed: now,
                periodStarted: now, periodEnds: now.addingTimeInterval(state.behaviour.subscriptionPeriod.timeInterval),
                renewal: Renewal(willRenew: true, nextProduct: id), transactionID: state.transactionID())
            let product = Self.owned(status)
            state.subscriptions.removeAll { $0.status.product == id && $0.status.ownership == ownership }
            state.subscriptions.append(SubscriptionRecord(status: status, isSaid: false, renewal: nil))
            // The account's own copy is not put aside for a family member's, as with `deliver(_:)`.
            if let held = Self.held(id, in: state), Self.outranks(held, product) { return ((), [.granted(product)]) }
            Self.hold(product, in: &state)
            if state.listed.contains(product) { Self.say([product], in: &state) }
            return ((), [.granted(product)])
        }
    }

    /// A transaction arriving on its own — approved by a parent, made on another
    /// device — announced on the updates stream **and listed late**, like a purchase.
    ///
    /// Measured against the real store: when an approved Ask to Buy arrives, the
    /// listing at that instant is still empty, and has the product half a second
    /// later. The first version of this listed at once, and hid the bug that causes.
    ///
    /// It takes the place of the copy this device holds — one copy of a product, as
    /// the real listing has — **unless that is the account's own and this is not**. A
    /// family member sharing what the account bought for itself is announced, and the
    /// account's own stays listed. Replacing whatever was there threw the account's own
    /// away, and for a shared trial, or an unlock whose entry ignores Family Sharing,
    /// left someone who had paid owning nothing. The shared copy is not kept: should
    /// the account's own be refunded afterwards, nothing is left, where the real store
    /// might still list the family member's.
    public func deliver(_ product: OwnedProduct) {
        // A non-renewing subscription's purchases are each time bought, and all stay.
        let alongside = catalogue.entry(for: product.id)?.nonRenewingTerms != nil
        announce(.granted(product)) { state in
            state.pending[product.id] = nil
            if !alongside, let held = Self.held(product.id, in: state), Self.outranks(held, product) { return }
            Self.hold(product, in: &state, alongside: alongside)
        }
    }

    /// The person asks, outside the app, to buy `id` — a promoted purchase tapped on the App
    /// Store, or a win-back offer taken there with streamlined purchasing off. Announced as a
    /// request; nothing is bought until the app buys it. Asked while nothing listens — the
    /// app launched by the request — it waits for the first listener `[Apple]`.
    public func requestPurchase(_ id: ProductID, offer: PurchaseOptions.Offer? = nil) {
        precondition(catalogue.contains(id), "\(id) is not in this catalogue")
        let request = RequestedPurchase(product: id, offer: offer)
        update { state -> ((), [TransactionUpdate]) in
            if state.listeners.isEmpty { state.unheardRequests.append(request) }
            return ((), [.purchaseRequested(request)])
        }
    }

    /// The store says a product has been granted, and then **never lists it**. Reported
    /// of shared purchases withdrawn without a date. The listing is the last word, so
    /// whoever believed the announcement should stop believing it before long.
    public func announceWithoutListing(_ product: OwnedProduct) {
        announce(.granted(product)) { _ in }
    }

    /// Dated now — and, for a non-renewing subscription, **never at the same instant as
    /// another purchase of it**, as with one bought here: two at one instant of a clock
    /// that only moves when told would be one purchase.
    public func deliver(_ id: ProductID, ownership: Ownership = .purchased) {
        var date = clock.now
        if catalogue.entry(for: id)?.nonRenewingTerms != nil {
            date = state.withLock { Self.unusedPurchaseDate(for: id, from: date, in: $0) }
        }
        deliver(OwnedProduct(id: id, originalPurchaseDate: date, ownership: ownership))
    }

    /// As `seedTrial(_:remaining:)`, but announced — for a running app, which should
    /// react without being relaunched. This is "trial ends in five minutes" for a
    /// debug build on the real clock: deliver it, and watch the app lock itself.
    public func deliverTrial(_ id: ProductID, remaining: Duration) {
        guard let terms = catalogue.entry(for: id)?.trialTerms else {
            preconditionFailure("\(id) is not a trial in this catalogue")
        }
        deliver(OwnedProduct(id: id, originalPurchaseDate: date(ago: terms.duration - remaining)))
    }

    /// Someone approves an Ask to Buy purchase that was left pending.
    ///
    /// **The purchase `purchase()` would have made, arriving on its own**: for something
    /// the account already owns — on another device, before a reinstall — that is the
    /// original, original date and all, and not a new one dated today. An approved
    /// trial does not restart.
    ///
    /// Nothing is pending unless a purchase was left so, and approving nothing grants
    /// nothing: a test that approves the wrong product should find out.
    ///
    /// - Returns: whether there was anything to approve.
    @discardableResult
    public func approvePending(_ id: ProductID) -> Bool {
        let now = clock.now
        let catalogue = catalogue
        return update { state -> (Bool, [TransactionUpdate]) in
            guard let options = state.pending.removeValue(forKey: id) else { return (false, []) }
            let product = Self.buy(id, offer: options.offer, plan: options.billingPlan, at: now, in: &state, catalogue: catalogue)
            return (true, [.granted(product)])
        }
    }

    /// Someone declines it. **Nothing is announced**, because nothing is: measured
    /// against the real store, a declined Ask to Buy sends no transaction, and the app
    /// is left believing it pending until it is relaunched. What an app does about
    /// that is what this is for testing.
    ///
    /// - Returns: whether there was anything to decline.
    @discardableResult
    public func declinePending(_ id: ProductID) -> Bool {
        state.withLock { $0.pending.removeValue(forKey: id) != nil }
    }

    /// The listing catches up **without being read**. The lag here is counted in reads,
    /// which is what makes a test of it deterministic; the real one is a matter of
    /// time, and passes whether or not anybody looks. This is that: everything bought
    /// and not yet listed is listed now, and nothing is announced.
    public func listUnlisted() {
        state.withLock { state in
            let ready = state.unlisted.map(\.product)
            state.listed.append(contentsOf: ready)
            state.unlisted = []
            Self.say(ready, in: &state)
        }
    }

    /// The store takes a purchase back, as a refund does, and says so — whether or
    /// not it had got as far as listing it. Unlike a grant, this does not lag: the
    /// real listing was already empty at the instant the refund was announced.
    ///
    /// What is taken back is the copy this device holds, and the same purchase where
    /// the account holds it elsewhere; left behind, a restore brought a refunded
    /// purchase back and buying it again handed it over as owned. A copy elsewhere
    /// that reached the account another way is another purchase, and stays: a family
    /// member's sharing ending here takes nothing the account bought for itself. With
    /// nothing held here, the copy elsewhere is the one taken back. Anything pending
    /// stays pending: nothing had been bought, and approved later it is a new purchase.
    ///
    /// A non-renewing subscription's **latest purchase** is the one taken back, and any
    /// others stay: measured, refunding one of two leaves the other listed (spike/README.md,
    /// n03).
    public func revoke(_ id: ProductID) {
        let catalogue = catalogue
        announce(.withdrawn(id)) { state in
            if catalogue.entry(for: id)?.nonRenewingTerms != nil {
                let purchases = state.listed.filter { $0.id == id } + state.unlisted.map(\.product).filter { $0.id == id }
                guard let latest = purchases.max(by: { $0.purchaseDate < $1.purchaseDate }) else { return }
                if let index = state.listed.firstIndex(of: latest) {
                    state.listed.remove(at: index)
                } else if let index = state.unlisted.firstIndex(where: { $0.product == latest }) {
                    state.unlisted.remove(at: index)
                }
                return
            }
            if let index = Self.index(of: id, in: state) {
                // A renewal made at the moment and not yet listed is the subscription now.
                Self.finishRenewal(at: index, in: &state)
                // The subscription this device holds; one that reached the account another way stays.
                let ownership = state.subscriptions[index].status.ownership
                for index in state.subscriptions.indices
                where state.subscriptions[index].status.product == id && state.subscriptions[index].status.ownership == ownership {
                    state.subscriptions[index].status.state = .revoked
                    state.subscriptions[index].renewal = nil
                    state.subscriptions[index].isSaid = true
                }
                state.listed.removeAll { $0.id == id && $0.ownership == ownership }
                state.unlisted.removeAll { $0.product.id == id && $0.product.ownership == ownership }
                return
            }
            let held = Self.held(id, in: state)
            state.listed.removeAll { $0.id == id }
            state.unlisted.removeAll { $0.product.id == id }
            state.earlier.removeAll { $0.id == id && (held == nil || $0.ownership == held?.ownership) }
        }
    }

    /// Forget every purchase. Listeners stay subscribed; behaviour is kept.
    public func reset() {
        state.withLock { state in
            state.listed = []
            state.unlisted = []
            state.earlier = []
            state.pending = [:]
            state.unverified = []
            state.subscriptions = []
            state.usedIntroductoryOffer = []
            state.firstEligibility = [:]
            state.lastPurchaseOptions = nil
        }
    }
}

#endif
