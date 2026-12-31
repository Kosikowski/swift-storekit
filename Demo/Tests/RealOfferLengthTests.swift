//
//  RealOfferLengthTests.swift
//  DemoTests
//
//  How long the first period of a subscription runs when its introductory offer has a
//  length of its own: a week free of a monthly plan, three months paid up front. The
//  simulated store gives such a period the offer's length and not the product's, on Apple's
//  documented terms; this is that, measured against real StoreKit, and the simulated store
//  held to it from the same file.
//
//  What it needs: `Demo/OfferLengths.storekit`, carried in this bundle (Demo/project.yml);
//  an app to host it, as every test here has. Run with the rest: `make integration` on the
//  Mac, `make integration-ios` in a simulator. What it measured is printed as `MEASURED …`
//  and asserted.
//

@testable import Demo
import Foundation
import PurchaseCore
@testable import PurchaseStoreKit
import PurchaseTestKit
import StoreKit
import StoreKitTest
import Testing

extension RealStoreKit {
    @MainActor
    @Suite("Real StoreKit: how long an offer's first period runs", .serialized, .timeLimit(.minutes(3)))
    struct RealOfferLengthTests {
        static let weekFree: ProductID = "com.example.purchasedemo.lengths.weekfree"
        static let upFront: ProductID = "com.example.purchasedemo.lengths.upfront"
        static let catalogue: Catalogue = [
            .subscription(weekFree, in: "21482100", level: 1, familySharing: .ignored),
            .subscription(upFront, in: "21482200", level: 1, familySharing: .ignored),
        ]
        private static let day: TimeInterval = 86_400

        static func configurationURL() throws -> URL {
            let bundle = try #require(Bundle.allBundles.first { $0.bundleURL.pathExtension == "xctest" })
            return try #require(bundle.url(forResource: "OfferLengths", withExtension: "storekit"))
        }

        private func session() throws -> SKTestSession {
            let session = try SKTestSession(contentsOf: Self.configurationURL())
            session.resetToDefaultState()
            session.disableDialogs = true
            session.clearTransactions()
            return session
        }

        /// The first period real StoreKit gives a purchase of `id`, and the offer it carries.
        private func firstPeriod(of id: ProductID) async throws -> (length: TimeInterval, offer: AppliedOffer?) {
            let front = AppStoreFront(catalogue: Self.catalogue)
            guard case let .purchased(owned) = try await front.purchase(id, confirmation: .automatic) else {
                throw Unbought()
            }
            let ends = try #require(owned.expirationDate)
            return (ends.timeIntervalSince(owned.purchaseDate), owned.offer)
        }

        private struct Unbought: Error {}

        /// The same purchase in the simulated store built from the same file, as a share of
        /// its subscription period — which stands for the product's month.
        private func simulatedShare(of id: ProductID) async throws -> Double {
            let clock = ManualClock()
            var behaviour = SimulatedStoreFront.Behaviour()
            behaviour.subscriptionPeriod = .seconds(3_000)
            let simulated = SimulatedStoreFront(
                catalogue: Self.catalogue, configuration: try StoreKitConfiguration(contentsOf: Self.configurationURL()),
                clock: clock, behaviour: behaviour)
            guard case let .purchased(owned) = try await simulated.purchase(id, confirmation: .automatic) else { throw Unbought() }
            return try #require(owned.expirationDate).timeIntervalSince(owned.purchaseDate) / 3_000
        }

        @Test("the file's offers reach the app as what they are: a week free, and three months paid up front")
        func terms() async throws {
            let session = try session()
            let products = try await AppStoreFront(catalogue: Self.catalogue).products()
            let free = try #require(products.first { $0.id == Self.weekFree }?.subscription?.introductoryOffer)
            #expect(free.paymentMode == .freeTrial)
            #expect(free.period == .weeks(1))
            #expect(free.periodCount == 1)
            let quarter = try #require(products.first { $0.id == Self.upFront }?.subscription?.introductoryOffer)
            #expect(quarter.paymentMode == .payUpFront)
            #expect(quarter.period == .months(3))
            // And the reader in PurchaseTestKit reads the file as StoreKit does.
            let read = try StoreKitConfiguration(contentsOf: Self.configurationURL()).storeProducts(for: Self.catalogue)
            #expect(read.first { $0.id == Self.weekFree }?.subscription?.introductoryOffer?.paymentMode == .freeTrial)
            #expect(read.first { $0.id == Self.weekFree }?.subscription?.introductoryOffer?.period == .weeks(1))
            #expect(read.first { $0.id == Self.upFront }?.subscription?.introductoryOffer?.paymentMode == .payUpFront)
            #expect(read.first { $0.id == Self.upFront }?.subscription?.introductoryOffer?.period == .months(3))
            withExtendedLifetime(session) {}
        }

        @Test("HABIT: a WEEK FREE of a monthly plan ends after a week, not a month — and the simulated store's does too")
        func weekFreeLength() async throws {
            let session = try session()
            let real = try await firstPeriod(of: Self.weekFree)
            print("MEASURED weekFreeFirstPeriodDays:", real.length / Self.day, "offer:", String(describing: real.offer))
            #expect(real.offer?.kind == .introductory)
            #expect(real.offer?.paymentMode == .freeTrial)
            // A week, give or take an hour of daylight saving; nowhere near a month.
            #expect(abs(real.length - 7 * Self.day) < 3_600 * 2)
            // The simulated store: a week of its thirty-day month.
            let share = try await simulatedShare(of: Self.weekFree)
            #expect(abs(share - 7.0 / 30.0) < 0.000_1)
            // Which is the real share of a real month, to within the months' own differing lengths.
            #expect(abs(share - real.length / (30 * Self.day)) < 0.01)
            withExtendedLifetime(session) {}
        }

        @Test("HABIT: THREE MONTHS PAID UP FRONT is one period three months long — and the simulated store's is too")
        func upFrontLength() async throws {
            let session = try session()
            let real = try await firstPeriod(of: Self.upFront)
            print("MEASURED upFrontFirstPeriodDays:", real.length / Self.day, "offer:", String(describing: real.offer))
            #expect(real.offer?.kind == .introductory)
            #expect(real.offer?.paymentMode == .payUpFront)
            // Three calendar months: 89 to 92 days, and nowhere near one.
            #expect(real.length > 88.9 * Self.day)
            #expect(real.length < 92.1 * Self.day)
            let share = try await simulatedShare(of: Self.upFront)
            #expect(abs(share - 3) < 0.000_1)
            #expect(abs(share - real.length / (30 * Self.day)) < 0.08)
            withExtendedLifetime(session) {}
        }
    }
}
