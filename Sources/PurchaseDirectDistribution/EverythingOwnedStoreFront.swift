//
//  EverythingOwnedStoreFront.swift
//  PurchaseDirectDistribution
//
//  A store for builds that are sold some other way.
//
//  A Developer ID build, a Setapp build, an enterprise build: there is no App Store
//  behind them, so the real store lists nothing, and a build that *is* the paid
//  edition would lock its own buyers out. The answer is a different store at the
//  composition root — not an `#if` buried inside the one that talks to StoreKit.
//
//  **This ships in release builds, by design**, unlike the simulated store. It cannot
//  be switched on by an argument or a preference; it is what the app was built with.
//
//  In a product of its own, so that only a build that is sold some other way links
//  it. An App Store build has no use for a store in which everything is owned, and
//  while this lived in PurchaseCore every App Store build carried one all the same.
//

import Foundation
public import PurchaseCore

/// A store in which everything is already owned and nothing is for sale: every unlock, every
/// subscription, and every non-renewing subscription, which is always running.
public struct EverythingOwnedStoreFront: StoreFront {
    public let catalogue: Catalogue
    private let clock: any TimeProviding

    /// - Parameter clock: the clock a non-renewing subscription's period is dated by. Give it
    ///   the store's own, where that is not the system's.
    public init(catalogue: Catalogue, clock: any TimeProviding = SystemClock()) {
        self.catalogue = catalogue
        self.clock = clock
    }

    public func products() async throws(PurchaseError) -> [StoreProduct] { [] }

    /// Everything but the trials, owned since long ago. Trials are left out, so none is on
    /// offer: everything a trial would lend is already held. A subscription has no end, and
    /// is subscribed for good.
    ///
    /// **A non-renewing subscription is bought again as often as it takes to be running.**
    /// Its period is its purchase date and the catalogue's duration, so one "owned since
    /// long ago" ended long ago, and a build that is the paid edition locked its buyer out
    /// of it with nothing to buy. Dated instead at the start of the half-duration this
    /// moment falls in: the same date at every read for half its duration, so the standing
    /// is not republished at each, and always with at least half of it left to run. When a
    /// period does end, the store looks again, as it does at any end, and finds the next.
    public func ownedProducts() async -> [OwnedProduct] {
        let now = clock.now
        return catalogue.entries
            .filter { $0.trialTerms == nil }
            .map { entry in
                guard let terms = entry.nonRenewingTerms else { return OwnedProduct(id: entry.id, originalPurchaseDate: .distantPast) }
                return OwnedProduct(id: entry.id, originalPurchaseDate: Self.purchase(running: terms, at: now))
            }
    }

    /// The start of the half-duration `now` falls in.
    static func purchase(running terms: NonRenewingTerms, at now: Date) -> Date {
        let half = terms.duration.timeInterval / 2
        guard half > 0, half.isFinite else { return now }
        return Date(timeIntervalSinceReferenceDate: (now.timeIntervalSinceReferenceDate / half).rounded(.down) * half)
    }

    public func purchase(
        _ id: ProductID, options: PurchaseOptions, confirmation: PurchaseConfirmation
    ) async throws(PurchaseError) -> PurchaseOutcome {
        throw .purchaseNotAllowed
    }

    public func restorePurchases() async throws(PurchaseError) -> RestoreOutcome { .completed }

    public func transactionUpdates() -> AsyncStream<TransactionUpdate> {
        AsyncStream { $0.finish() }
    }
}
