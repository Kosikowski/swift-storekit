//
//  SimulatedStoreFront+Rules.swift
//  PurchaseSimulator
//
//  What the store does with what it holds, as pure changes to its state: what a purchase
//  comes to, which offer it carries and how long that lasts, what the clock has done to
//  every subscription since it was last read, and what is listed and said. Everything
//  here runs under the store's one lock, and nothing here waits.
//
//  One rule runs through it: **the record says what the subscription is now.** A renewal
//  made at the renewal moment and not yet listed is the subscription (`finishRenewal`),
//  and a status announced is a status said (`saidNow`). Each path that forgot one of
//  those was a bug of its own, so each goes through the same two functions.
//

#if DEBUG

import Foundation
import PurchaseCore
import Synchronization

extension SimulatedStoreFront {
    /// The transaction a purchase of `id` comes to, whether it goes through at once
    /// or is approved later: the one the account already has, original date and all,
    /// or failing that a new one dated `now` — listed late, as the real store lists it.
    ///
    /// Where this device holds only a family member's copy and the account's own is
    /// elsewhere, it is the account's own, which takes the shared one's place. Handed
    /// the shared one, the store would call buying something the account owns
    /// `.notCounted`.
    static func buy(
        _ id: ProductID, offer: PurchaseOptions.Offer?, plan: BillingPlan? = nil, at now: Date, in state: inout State,
        catalogue: Catalogue
    ) -> OwnedProduct {
        if let terms = catalogue.entry(for: id)?.subscriptionTerms {
            return subscribe(id, terms, offer: offer, plan: plan, at: now, in: &state, catalogue: catalogue)
        }
        if catalogue.entry(for: id)?.nonRenewingTerms != nil {
            // Time bought, every time: a new transaction, listed late beside the others, as
            // measured (spike/README.md, n02) — and never at the same instant as another.
            let product = OwnedProduct(id: id, originalPurchaseDate: unusedPurchaseDate(for: id, from: now, in: state))
            Self.hold(product, in: &state, alongside: true)
            return product
        }
        let held = Self.held(id, in: state)
        if let held, held.ownership == .purchased { return held }
        if let index = state.earlier.firstIndex(where: { $0.id == id }),
           held.map({ Self.outranks(state.earlier[index], $0) }) ?? true {
            let product = state.earlier.remove(at: index)
            Self.hold(product, in: &state)
            return product
        }
        if let held { return held }
        let product = OwnedProduct(id: id, originalPurchaseDate: now)
        Self.hold(product, in: &state)
        return product
    }

    /// `date`, or the first millisecond after it at which nothing of `id` was bought.
    static func unusedPurchaseDate(for id: ProductID, from date: Date, in state: State) -> Date {
        let dates = Set((state.listed + state.unlisted.map(\.product)).filter { $0.id == id }.map(\.purchaseDate))
        var date = date
        while dates.contains(date) { date = date.addingTimeInterval(0.001) }
        return date
    }

    /// A subscription bought, as the real store answers it (measured, spike/README.md): the
    /// plan already held comes back as it is; a plan at a **higher level** replaces the one
    /// held at once, keeping its first date; one at the same or a lower level — a downgrade,
    /// or a change of duration — waits for the renewal, and **the plan held is what comes
    /// back**, with its renewal now naming the new one. Anything else is a new subscription,
    /// listed late, its status said once it is listed.
    ///
    /// The offer goes as the real store takes it `[Apple]`: the introductory one with a
    /// plain purchase, if the product has one and the group's is unused, or with the
    /// override whether or not it is; a promotional one bought by a current subscriber at
    /// the next renewal; and one bought with the plan already held, not at all.
    static func subscribe(
        _ id: ProductID, _ terms: SubscriptionTerms, offer asked: PurchaseOptions.Offer?, plan: BillingPlan? = nil,
        at now: Date, in state: inout State, catalogue: Catalogue
    ) -> OwnedProduct {
        let period = state.behaviour.subscriptionPeriod.timeInterval
        let level = { (product: ProductID) in catalogue.entry(for: product)?.subscriptionTerms?.level ?? .max }
        // A renewal made at the moment and not yet listed is the subscription now: bought
        // during it, the plan held is the renewed one, and not the lapse the moment shows.
        for index in state.subscriptions.indices
        where state.subscriptions[index].status.group == terms.group && state.subscriptions[index].status.ownership == .purchased {
            finishRenewal(at: index, in: &state)
        }
        let current = state.subscriptions.first {
            $0.status.group == terms.group && $0.status.ownership == .purchased && $0.status.isEntitled
        }?.status
        if current == nil, state.behaviour.handsBackTheLapsedTransaction, let lapsed = state.subscriptions.first(where: {
            $0.status.product == id && $0.status.ownership == .purchased && !$0.status.isEntitled
        })?.status {
            return owned(lapsed)
        }
        let offer = applied(asked, to: id, in: terms.group, plan: plan, state)
        if let current, current.product == id || level(id) >= level(current.product) {
            // Nothing changes until the renewal, a promotional offer included; the plan
            // held is what comes back (measured).
            var renewal = current.renewal ?? Renewal(willRenew: true, nextProduct: current.product)
            if current.product != id {
                renewal.willRenew = true
                renewal.nextProduct = id
            }
            if case .promotional? = asked, let offer { renewal.offer = offer }
            if renewal != current.renewal {
                var changed = current
                changed.renewal = renewal
                record(changed, in: &state, listing: false)
            }
            return owned(current)
        }
        if offer?.kind == .introductory { state.usedIntroductoryOffer.insert(terms.group) }
        // On the monthly plan, a commitment of twelve periods of `subscriptionPeriod` each.
        let commitment = plan == .monthly ? commitment(for: id, month: 1, startingAt: now, in: state) : nil
        // The group's subscription is one subscription, lapsed and resubscribed or not `[Apple]`.
        let first = state.subscriptions.filter { $0.status.group == terms.group && $0.status.ownership == .purchased }
            .map(\.status.firstSubscribed).min()
        let status = HeldSubscription(
            product: id, group: terms.group, state: .subscribed, firstSubscribed: first ?? now,
            periodStarted: now, periodEnds: now.addingTimeInterval(firstPeriod(of: offer, for: id, on: plan, in: state) ?? period),
            offer: offer,
            renewal: Renewal(willRenew: true, nextProduct: id, commitment: commitment.map { renewal(of: $0, product: id) }),
            transactionID: state.transactionID(), commitment: commitment)
        if let current {
            // An upgrade: the plan left behind is no longer listed, and its status gives way.
            state.listed.removeAll { $0.id == current.product }
            state.unlisted.removeAll { $0.product.id == current.product }
            state.subscriptions.removeAll { $0.status.product == current.product && $0.status.ownership == .purchased }
        }
        state.subscriptions.removeAll { $0.status.product == id && $0.status.ownership == .purchased }
        state.subscriptions.append(
            SubscriptionRecord(status: status, isSaid: false, renewal: nil, offerPeriodsLeft: periods(of: offer, for: id, in: state) - 1))
        let product = owned(status)
        Self.hold(product, in: &state)
        if state.listed.contains(product) { say([product], in: &state) }
        return product
    }

    /// The transaction a status stands for.
    static func owned(_ status: HeldSubscription) -> OwnedProduct {
        OwnedProduct(
            id: status.product, originalPurchaseDate: status.firstSubscribed, purchaseDate: status.periodStarted,
            ownership: status.ownership, expirationDate: status.periodEnds, offer: status.offer)
    }

    /// Every offer `id` has: the product's own, and its billing plans'.
    static func offers(of id: ProductID, in state: State) -> [OfferTerms] {
        guard let terms = state.products.first(where: { $0.id == id })?.subscription else { return [] }
        return [terms.introductoryOffer].compactMap(\.self) + terms.promotionalOffers + terms.winBackOffers
            + terms.billingPlans.flatMap(\.offers)
    }

    /// How many periods `offer` runs for: every one of them, paid as you go; otherwise one.
    static func periods(of offer: AppliedOffer?, for id: ProductID, in state: State) -> Int {
        guard let offer, offer.paymentMode == .payAsYouGo else { return 1 }
        let terms = offers(of: id, in: state).first { $0.kind == offer.kind && $0.id == offer.id }
        return max(terms?.periodCount ?? 1, 1)
    }

    /// How long the first period of a purchase with `offer` runs, where the offer decides it:
    /// **a free trial, or one paid up front, lasts as long as the offer says** `[Apple]`, and
    /// not the product's period — a week free of a monthly plan ends after a week. In the
    /// store's own time: the offer's length against the product's period, of
    /// `subscriptionPeriod`, as Xcode's renewal rate shortens both alike. Nil for one paid as
    /// it goes, which is billed period by period; where either length cannot be said; and on
    /// the monthly plan, whose commitment is counted in billing periods from the purchase —
    /// how an offer's own length sits inside a commitment is not measured, so it is not guessed.
    static func firstPeriod(of offer: AppliedOffer?, for id: ProductID, on plan: BillingPlan?, in state: State) -> TimeInterval? {
        guard let offer, plan != .monthly, offer.paymentMode == .freeTrial || offer.paymentMode == .payUpFront,
            let subscription = state.products.first(where: { $0.id == id })?.subscription,
            let terms = offers(on: plan, of: id, in: state).first(where: { $0.kind == offer.kind && $0.id == offer.id }),
            let length = days(terms.period), let whole = days(subscription.period), whole > 0, length > 0
        else { return nil }
        let periods = offer.paymentMode == .payUpFront ? 1 : max(terms.periodCount, 1)
        return state.behaviour.subscriptionPeriod.timeInterval * Double(length * periods) / Double(whole)
    }

    /// A billing period in days, as near as a calendar-free store can say it.
    static func days(_ period: BillingPeriod) -> Int? {
        switch period.unit {
        case .day: period.value
        case .week: period.value * 7
        case .month: period.value * 30
        case .year: period.value * 365
        case .unrecognised: nil
        }
    }

    /// Why the store refuses the offer `options` asks for, if it does — before anything is
    /// bought, as StoreKit refuses it.
    static func refusal(
        of options: PurchaseOptions, for id: ProductID, in state: State, catalogue: Catalogue
    ) -> PurchaseError.OfferRefusal? {
        guard let offer = options.offer else { return nil }
        guard let group = catalogue.entry(for: id)?.subscriptionTerms?.group,
            state.products.first(where: { $0.id == id })?.subscription != nil
        else { return .unknownOffer }
        let offers = Self.offers(on: options.billingPlan, of: id, in: state)
        let own = state.subscriptions.map(\.status).filter { $0.group == group && $0.ownership == .purchased }
        switch offer {
        case let .winBack(offer):
            guard offers.contains(where: { $0.kind == .winBack && $0.id == offer }) else { return .unknownOffer }
            // Only while Apple says so: lapsed from this very plan `[Apple]`.
            let eligible = own.contains { $0.product == id && !$0.isEntitled && $0.renewal?.winBackOffers.contains(offer) == true }
            return eligible ? nil : .notEligible
        case let .promotional(offer):
            guard offers.contains(where: { $0.kind == .promotional && $0.id == offer }) else { return .unknownOffer }
            guard options.signature != nil else { return .missingParameters }
            guard state.behaviour.acceptsOfferSignatures else { return .invalidSignature }
            // For current and former subscribers only `[Apple]`.
            return own.isEmpty ? .notEligible : nil
        case .introductoryOverride:
            guard options.signature != nil else { return .missingParameters }
            return state.behaviour.acceptsOfferSignatures ? nil : .invalidSignature
        }
    }

    /// The offer a subscription bought with `asked` carries, if the product — or the billing
    /// plan bought on — has it.
    static func applied(
        _ asked: PurchaseOptions.Offer?, to id: ProductID, in group: SubscriptionGroupID, plan: BillingPlan?, _ state: State
    ) -> AppliedOffer? {
        let offers = offers(on: plan, of: id, in: state)
        let introductory = offers.first { $0.kind == .introductory }
        let found: OfferTerms?
        switch asked {
        case nil: found = state.usedIntroductoryOffer.contains(group) ? nil : introductory
        case .introductoryOverride?: found = introductory
        case let .winBack(offer)?: found = offers.first { $0.kind == .winBack && $0.id == offer }
        case let .promotional(offer)?: found = offers.first { $0.kind == .promotional && $0.id == offer }
        }
        return found.map { AppliedOffer(kind: $0.kind, id: $0.id, paymentMode: $0.paymentMode) }
    }

    /// The offers a purchase on `plan` can have: the billing plan's own first, then the
    /// product's.
    static func offers(on plan: BillingPlan?, of id: ProductID, in state: State) -> [OfferTerms] {
        guard let terms = state.products.first(where: { $0.id == id })?.subscription else { return [] }
        let planned = terms.billingPlans.first { $0.plan == plan }?.offers ?? []
        return planned + [terms.introductoryOffer].compactMap(\.self) + terms.promotionalOffers + terms.winBackOffers
    }

    /// A commitment of twelve `subscriptionPeriod`s on the monthly plan, at the price the
    /// product's plan states.
    static func commitment(for id: ProductID, month: Int, startingAt start: Date, in state: State) -> SubscriptionCommitment {
        let period = state.behaviour.subscriptionPeriod.timeInterval
        let price = state.products.first { $0.id == id }?.subscription?.billingPlans.first { $0.plan == .monthly }?.commitmentPrice
        return SubscriptionCommitment(
            plan: .monthly, billingPeriod: month, billingPeriods: 12,
            endsAt: start.addingTimeInterval(period * TimeInterval(12 - month + 1)), price: price ?? 0)
    }

    static func renewal(of commitment: SubscriptionCommitment, product: ProductID) -> CommitmentRenewal {
        CommitmentRenewal(willRenew: true, nextProduct: product, plan: commitment.plan, renewsAt: commitment.endsAt, price: commitment.price)
    }

    /// The win-back offers a lapse from `status` makes eligible: the product's own, as
    /// configured, and at once, as in Xcode's environment (measured). Only the account's
    /// own: access through Family Sharing does not count towards one `[Apple]`.
    static func winBackOffers(after status: HeldSubscription, in products: [StoreProduct]) -> [OfferID] {
        guard status.ownership == .purchased else { return [] }
        let offers = products.first { $0.id == status.product }?.subscription?.winBackOffers ?? []
        return offers.compactMap(\.id)
    }

    /// Keeps `status` in place of the one for the same product and ownership, said at once;
    /// and, unless told otherwise, lists it if it is entitled and unlists it if not.
    static func record(_ status: HeldSubscription, in state: inout State, listing: Bool = true) {
        let same = { (other: HeldSubscription) in other.product == status.product && other.ownership == status.ownership }
        let offerPeriodsLeft = state.subscriptions.first { same($0.status) && $0.status.offer == status.offer }?.offerPeriodsLeft ?? 0
        state.subscriptions.removeAll { same($0.status) }
        state.subscriptions.append(SubscriptionRecord(status: status, isSaid: true, renewal: nil, offerPeriodsLeft: offerPeriodsLeft))
        if listing { relist(status, in: &state) }
    }

    /// The statuses of what has just been listed are said from now on — and a renewal
    /// that has just been listed is the status from now on, the moment over.
    static func say(_ products: [OwnedProduct], in state: inout State) {
        for product in products {
            for index in state.subscriptions.indices {
                if let renewal = state.subscriptions[index].renewal, renewal.product == product.id,
                   renewal.periodStarted == product.purchaseDate {
                    state.subscriptions[index].status = renewal
                    state.subscriptions[index].renewal = nil
                }
                guard state.subscriptions[index].status.product == product.id, !state.subscriptions[index].isSaid else { continue }
                let lag = state.behaviour.saysStatusAfterReads
                if lag > 0 {
                    state.subscriptions[index].readsUntilSaid = lag
                } else {
                    state.subscriptions[index].isSaid = true
                }
            }
        }
    }

    /// Changes a subscription's status as it is now, and announces the change. Nothing for one
    /// that is over: there is nothing left to change.
    func change(_ id: ProductID, _ transform: @escaping (inout HeldSubscription) -> Void) {
        update { state -> ((), [TransactionUpdate]) in
            guard let index = Self.index(of: id, in: state) else { return ((), []) }
            // A renewal made at the moment and not yet listed is the subscription now.
            Self.finishRenewal(at: index, in: &state)
            var status = state.subscriptions[index].status
            switch status.state {
            case .subscribed, .inGracePeriod, .inBillingRetry: break
            case .expired, .revoked, .unrecognised: return ((), [])
            }
            transform(&status)
            state.subscriptions[index].status = status
            // Announced, so said: a status changed before its purchase was ever read was
            // listed here and said nowhere — "never subscribed", for good.
            Self.saidNow(at: index, in: &state)
            Self.relist(status, in: &state)
            return ((), [.subscriptionChanged(status)])
        }
    }

    /// The status at `index` is said from now on, whatever lag it was waiting out.
    static func saidNow(at index: Int, in state: inout State) {
        state.subscriptions[index].isSaid = true
        state.subscriptions[index].readsUntilSaid = 0
    }

    /// The record of `id` a control acts on: the account's own, and the one that is entitled,
    /// before a family member's or a lapsed one.
    static func index(of id: ProductID, in state: State) -> Int? {
        let rank = { (status: HeldSubscription) in (status.ownership == .purchased ? 2 : 0) + (status.isEntitled ? 1 : 0) }
        // As it is now: a renewal waiting at the moment is the subscription, and the plan it
        // renewed as — a downgrade landing — is the product it answers to.
        let now = { (index: Int) in state.subscriptions[index].renewal ?? state.subscriptions[index].status }
        return state.subscriptions.indices.filter { now($0).product == id }.max { rank(now($0)) < rank(now($1)) }
    }

    /// The renewal waiting at the moment becomes the status, listed.
    static func finishRenewal(at index: Int, in state: inout State) {
        guard let renewal = state.subscriptions[index].renewal else { return }
        state.subscriptions[index].status = renewal
        state.subscriptions[index].renewal = nil
        saidNow(at: index, in: &state)
        relist(renewal, in: &state)
    }

    /// Listed if it is entitled, and not if it is not.
    static func relist(_ status: HeldSubscription, in state: inout State) {
        unlist(status, in: &state)
        if status.isEntitled { state.listed.append(owned(status)) }
    }

    /// No longer listed, by product and ownership.
    static func unlist(_ status: HeldSubscription, in state: inout State) {
        state.listed.removeAll { $0.id == status.product && $0.ownership == status.ownership }
        state.unlisted.removeAll { $0.product.id == status.product && $0.product.ownership == status.ownership }
    }

    /// **What the store's clock has done to every subscription since it was last read**:
    /// periods that have ended renewed, lapsed, or gone into billing trouble, as
    /// `behaviour` says; a grace period run out into billing retry; billing retry run out.
    /// Returns what the real store would announce, **renewals newest first**, as measured
    /// of those missed while nothing ran.
    static func advanceSubscriptions(to now: Date, in state: inout State) -> [TransactionUpdate] {
        var updates: [TransactionUpdate] = []
        for index in state.subscriptions.indices where state.subscriptions[index].renewal == nil {
            let status = state.subscriptions[index].status
            let retry = retryPeriod(of: status, state.behaviour)
            switch status.state {
            case .subscribed where now >= status.periodEnds:
                updates += renewOrLapse(at: index, until: now, in: &state)
            case let .inGracePeriod(until) where now >= until:
                let next =
                    now < status.periodEnds.addingTimeInterval(retry)
                    ? status.with { $0.state = .inBillingRetry }
                    : lapsed(status, .billingError, products: state.products)
                unlist(status, in: &state)
                state.subscriptions[index].status = next
                saidNow(at: index, in: &state)
                updates.append(.subscriptionChanged(next))
            case .inBillingRetry where now >= status.periodEnds.addingTimeInterval(retry):
                let next = lapsed(status, .billingError, products: state.products)
                state.subscriptions[index].status = next
                updates.append(.subscriptionChanged(next))
            default:
                break
            }
        }
        return updates
    }

    /// Period by period up to `now`: each that ends renews — a plan change waiting for the
    /// renewal taking effect with it — until one that is not to renew lapses, or a charge fails.
    static func renewOrLapse(at index: Int, until now: Date, in state: inout State) -> [TransactionUpdate] {
        let behaviour = state.behaviour
        let status = state.subscriptions[index].status
        var current = status
        var offerPeriodsLeft = state.subscriptions[index].offerPeriodsLeft
        var renewals: [HeldSubscription] = []
        var ended: HeldSubscription?
        while current.periodEnds <= now {
            if let reason = lapse(of: current) {
                ended = lapsed(current, reason, products: state.products)
                break
            }
            if behaviour.renewal == .fails {
                let retry = retryPeriod(of: current, behaviour)
                if current.commitment == nil, let grace = behaviour.gracePeriod,
                    now < current.periodEnds.addingTimeInterval(grace.timeInterval)
                {
                    ended = current.with { $0.state = .inGracePeriod(until: current.periodEnds.addingTimeInterval(grace.timeInterval)) }
                } else if now < current.periodEnds.addingTimeInterval(retry) {
                    ended = current.with { $0.state = .inBillingRetry }
                } else {
                    ended = lapsed(current, .billingError, products: state.products)
                }
                break
            }
            (current, offerPeriodsLeft) = renewed(current, startingAt: current.periodEnds, offerPeriodsLeft: offerPeriodsLeft, in: &state)
            renewals.append(current)
        }
        state.subscriptions[index].offerPeriodsLeft = offerPeriodsLeft
        let updates = renewals.reversed().map { TransactionUpdate.granted(owned($0)) }
        if let ended {
            unlist(status, in: &state)
            if ended.isEntitled { state.listed.append(owned(ended)) }
            state.subscriptions[index].status = ended
            // Announced, so said — one that ended before its purchase was ever read included.
            saidNow(at: index, in: &state)
            return updates + [.subscriptionChanged(ended)]
        }
        unlist(status, in: &state)
        let lag = behaviour.showsTheRenewalMoment ? behaviour.listsPurchasesAfterReads + 1 : behaviour.listsPurchasesAfterReads
        let latest = owned(current)
        if lag <= 0 {
            state.listed.append(latest)
            state.subscriptions[index].status = current
        } else {
            state.unlisted.append(Unlisted(product: latest, readsUntilListed: lag))
            if behaviour.showsTheRenewalMoment {
                state.subscriptions[index].status = status.with {
                    $0.state = .expired(.unstated)
                    $0.renewal = Renewal(willRenew: false, nextProduct: nil)
                }
                state.subscriptions[index].renewal = current
            } else {
                state.subscriptions[index].status = current
            }
        }
        return updates
    }

    /// Why a subscription whose period has ended does not renew, if it does not.
    static func lapse(of status: HeldSubscription) -> HeldSubscription.Lapse? {
        if status.renewal?.willRenew == false { return .autoRenewDisabled }
        if let commitment = status.commitment, commitment.billingPeriod >= commitment.billingPeriods,
            status.renewal?.commitment?.willRenew == false
        {
            return .autoRenewDisabled
        }
        if status.renewal?.priceIncrease == .awaitingConsent { return .didNotConsentToPriceIncrease }
        return nil
    }

    /// Over, for `reason`: auto-renew off, and the win-back offers a lapse makes eligible.
    static func lapsed(_ status: HeldSubscription, _ reason: HeldSubscription.Lapse, products: [StoreProduct]) -> HeldSubscription {
        status.with {
            $0.state = .expired(reason)
            $0.renewal = Renewal(willRenew: false, nextProduct: nil, winBackOffers: winBackOffers(after: status, in: products))
        }
    }

    /// How long Apple retries a failed charge: 90 days on a commitment `[Apple]`, otherwise
    /// the behaviour's.
    static func retryPeriod(of status: HeldSubscription, _ behaviour: Behaviour) -> TimeInterval {
        status.commitment == nil ? behaviour.billingRetryPeriod.timeInterval : 90 * 86_400
    }

    /// The period after `current`, from `start`: a new transaction for the plan it was to
    /// renew as; a commitment a month on, or a new one after the last; an offer waiting for
    /// the renewal, or one paid as you go with periods still to run.
    static func renewed(
        _ current: HeldSubscription, startingAt start: Date, offerPeriodsLeft: Int, in state: inout State
    ) -> (HeldSubscription, offerPeriodsLeft: Int) {
        // **A change of plan waits for the end of a commitment** `[Apple]`: "the customer
        // continues on the commitment plan and its billing schedule until the commitment
        // completes". Month by month until then it renews as itself, still naming the plan
        // to come; it took effect at the next monthly renewal, eleven months early.
        let asked = current.renewal?.nextProduct ?? current.product
        let committed = current.commitment.map { $0.billingPeriod < $0.billingPeriods } ?? false
        let product = committed ? current.product : asked
        var next = current
        next.product = product
        next.state = .subscribed
        next.periodStarted = start
        next.periodEnds = start.addingTimeInterval(state.behaviour.subscriptionPeriod.timeInterval)
        next.transactionID = state.transactionID()
        var left = 0
        if let waiting = current.renewal?.offer {
            next.offer = waiting
            left = periods(of: waiting, for: product, in: state) - 1
            // A free trial or one paid up front lasts as long as it says, here as when bought.
            if let length = firstPeriod(of: waiting, for: product, on: current.commitment?.plan, in: state) {
                next.periodEnds = start.addingTimeInterval(length)
            }
        } else if offerPeriodsLeft > 0, product == current.product {
            left = offerPeriodsLeft - 1
        } else {
            next.offer = nil
        }
        next.commitment = current.commitment.flatMap { held in
            if held.billingPeriod < held.billingPeriods { return held.with { $0.billingPeriod += 1 } }
            // The commitment over: the same plan begins another, and a plan changed to is
            // the plan as it is sold by itself, billed up front, with no commitment.
            return product == current.product ? commitment(for: product, month: 1, startingAt: start, in: state) : nil
        }
        var renewal = Self.renewal(of: current)
        renewal.nextProduct = committed ? asked : product
        renewal.offer = nil
        renewal.priceIncrease = .none
        renewal.winBackOffers = []
        renewal.commitment = next.commitment.map { commitment in
            let willRenew = commitment.billingPeriod == 1 ? true : current.renewal?.commitment?.willRenew ?? true
            return Self.renewal(of: commitment, product: product).with { $0.willRenew = willRenew }
        }
        next.renewal = renewal
        return (next, left)
    }

    /// What `status` says of its renewal, or that it renews as itself if it says nothing.
    static func renewal(of status: HeldSubscription) -> Renewal {
        status.renewal ?? Renewal(willRenew: true, nextProduct: status.product)
    }

    /// The copy of `id` this device holds, listed or not yet.
    static func held(_ id: ProductID, in state: State) -> OwnedProduct? {
        state.listed.first { $0.id == id } ?? state.unlisted.first { $0.product.id == id }?.product
    }

    /// Whether `copy` stays when `other` arrives: the account's own copy is never put
    /// aside for anybody else's. `StandingResolver` prefers it the same way.
    static func outranks(_ copy: OwnedProduct, _ other: OwnedProduct) -> Bool {
        copy.ownership == .purchased && other.ownership != .purchased
    }

    /// Holds `product` in place of any copy of it this device has, listed late, as the
    /// real store lists it.
    /// - Parameter alongside: keep every other purchase of the product listed, as the real
    ///   store keeps a non-renewing subscription's.
    static func hold(_ product: OwnedProduct, in state: inout State, alongside: Bool = false) {
        let same = { (other: OwnedProduct) in other.id == product.id && (!alongside || other == product) }
        state.listed.removeAll(where: same)
        state.unlisted.removeAll { same($0.product) }
        let lag = state.behaviour.listsPurchasesAfterReads
        if lag <= 0 {
            state.listed.append(product)
        } else {
            state.unlisted.append(Unlisted(product: product, readsUntilListed: lag))
        }
    }
}

#endif
