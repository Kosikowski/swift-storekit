import Foundation
import PurchaseCore
import PurchaseLaunch
import PurchaseTestKit
import Synchronization
import Testing

private let pro: ProductID = "com.example.pro"
private let trial: ProductID = "com.example.trial"
private let monthly: ProductID = "com.example.pro.monthly"
private let catalogue: Catalogue = [
    .unlock(pro), .trial(trial, of: [pro], lasting: .seconds(14 * 86_400)), .subscription(monthly, in: "21900005", level: 1),
]

/// A live store that sells, and remembers what each purchase asked for.
private final class Sells: StoreFront {
    private let asked = Mutex<[PurchaseOptions]>([])
    var options: [PurchaseOptions] { asked.withLock { $0 } }

    func products() async throws(PurchaseError) -> [StoreProduct] { [] }
    func ownedProducts() async -> [OwnedProduct] { [] }
    func purchase(
        _ id: ProductID, options: PurchaseOptions, confirmation: PurchaseConfirmation
    ) async throws(PurchaseError) -> PurchaseOutcome {
        asked.withLock { $0.append(options) }
        return .cancelled
    }
    func restorePurchases() async throws(PurchaseError) -> RestoreOutcome { .completed }
    func transactionUpdates() -> AsyncStream<TransactionUpdate> { AsyncStream { _ in } }
}

/// The app's server, signing whatever it is asked to and remembering what that was.
private final class Signer: OfferSigning {
    private let asked = Mutex<[OfferSignatureRequest]>([])
    var requests: [OfferSignatureRequest] { asked.withLock { $0 } }

    func signature(for request: OfferSignatureRequest) async throws -> String {
        asked.withLock { $0.append(request) }
        return "signed"
    }
}

/// A store in which everything is owned, to tell the live path from the simulated one
/// without asking the App Store anything.
private struct OwnsPro: StoreFront {
    func products() async throws(PurchaseError) -> [StoreProduct] { [] }
    func ownedProducts() async -> [OwnedProduct] { [OwnedProduct(id: pro, originalPurchaseDate: .distantPast)] }
    func purchase(
        _ id: ProductID, options: PurchaseOptions, confirmation: PurchaseConfirmation
    ) async throws(PurchaseError) -> PurchaseOutcome { .cancelled }
    func restorePurchases() async throws(PurchaseError) -> RestoreOutcome { .completed }
    func transactionUpdates() -> AsyncStream<TransactionUpdate> { AsyncStream { _ in } }
}

/// What an app gets by calling one function, in whatever configuration this is built. The
/// first suite holds in every build; the second only where there is a simulator to choose.
@MainActor
@Suite("The store for this launch", .timeLimit(.minutes(1)))
struct StoreLaunchTests {
    @Test("with NO scenario the launch is on the live store, and says it is not simulated")
    func live() async {
        let launch = StoreLaunch.make(catalogue: catalogue, live: { _, _ in OwnsPro() }, arguments: [], environment: [:])
        #expect(!launch.isSimulated)
        #expect(await launch.store.knownStanding().access(to: pro).isGranted == true)
    }

    @Test("the logger is handed to whoever makes the live store, as well as to the store")
    func loggerReachesTheFront() async {
        let log = RecordingPurchaseLogger()
        var handed: (any PurchaseLogging)?
        let launch = StoreLaunch.make(
            catalogue: catalogue, logger: log, live: { _, logger in handed = logger; return OwnsPro() },
            arguments: [], environment: [:])
        #expect(handed is RecordingPurchaseLogger)
        await launch.store.start()
        #expect(log.events.contains(.standingResolved(owned: [pro])))
    }

    @Test("the app's SIGNER is the live store's: an offer that needs a signature is bought with one")
    func signerReachesTheLiveStore() async throws {
        let front = Sells()
        let signer = Signer()
        let launch = StoreLaunch.make(
            catalogue: catalogue, offerSigner: signer, live: { _, _ in front }, arguments: [], environment: [:])
        #expect(try await launch.store.purchase(monthly, options: PurchaseOptions(offer: .introductoryOverride)) == .cancelled)
        #expect(signer.requests.map(\.kind) == [.introductoryOverride])
        #expect(front.options.map(\.signature) == ["signed"])
    }

    @Test("with NO signer, an offer that needs a signature buys nothing, and a plain purchase is untouched")
    func noSigner() async throws {
        let front = Sells()
        let launch = StoreLaunch.make(catalogue: catalogue, live: { _, _ in front }, arguments: [], environment: [:])
        await #expect(throws: PurchaseError.offerNotSigned) {
            try await launch.store.purchase(monthly, options: PurchaseOptions(offer: .introductoryOverride))
        }
        #expect(front.options.isEmpty)
        #expect(try await launch.store.purchase(monthly) == .cancelled)
        #expect(front.options.map(\.signature) == [nil])
    }

    #if DEBUG
    @Test("the app's signer is the SIMULATED store's too: a scenario's offers can be bought as the App Store's are")
    func signerReachesTheSimulatedStore() async throws {
        let signer = Signer()
        let launch = StoreLaunch.make(
            catalogue: catalogue, offerSigner: signer, arguments: ["App", "-PurchaseScenario", "intro=used; lag=0"], environment: [:])
        #expect(launch.isSimulated)
        guard case let .subscribed(held) = try await launch.store.purchase(monthly, options: PurchaseOptions(offer: .introductoryOverride))
        else {
            Issue.record("expected a subscription")
            return
        }
        #expect(held.offer?.kind == .introductory)
        #expect(signer.requests.map(\.product) == [monthly])
        #expect(launch.simulated?.lastPurchaseOptions?.signature == "signed")

        let unsigned = StoreLaunch.make(
            catalogue: catalogue, arguments: ["App", "-PurchaseScenario", "intro=used"], environment: [:])
        await #expect(throws: PurchaseError.offerNotSigned) {
            try await unsigned.store.purchase(monthly, options: PurchaseOptions(offer: .introductoryOverride))
        }
        #expect(unsigned.simulated?.lastPurchaseOptions == nil)
    }

    @Test("a scenario chooses a SIMULATED store and what it starts with, by argument or by environment")
    func scenario() async {
        let byArgument = StoreLaunch.make(
            catalogue: catalogue, live: { _, _ in OwnsPro() },
            arguments: ["App", "-PurchaseScenario", "owns=trial@13d23h55m"], environment: [:])
        #expect(byArgument.isSimulated)
        let standing = await byArgument.store.knownStanding()
        guard case .onTrial = standing.access(to: pro, at: .now) else {
            Issue.record("expected the trial to lend Pro, got \(standing.access(to: pro, at: .now))")
            return
        }

        let byEnvironment = StoreLaunch.make(
            catalogue: catalogue, live: { _, _ in OwnsPro() }, arguments: [], environment: ["PURCHASE_SCENARIO": ""])
        #expect(byEnvironment.isSimulated)
        #expect(await byEnvironment.store.knownStanding().access(to: pro).isGranted == false)
    }

    @Test("a preview's store is arranged by a scenario's text, and names nothing a release build lacks")
    func preview() async {
        let store = StoreLaunch.preview(catalogue: catalogue, scenario: "owns=pro")
        #expect(await store.knownStanding().access(to: pro).isGranted == true)
        #expect(await StoreLaunch.preview(catalogue: catalogue).knownStanding().access(to: pro).isGranted == false)
    }
    #else
    /// The point of the whole arrangement: in a release build an argument has nothing to
    /// switch on. On macOS anyone can pass a shipped app launch arguments.
    @Test("in a RELEASE build a scenario is not honoured, however it is passed")
    func releaseIgnoresScenarios() async {
        let launch = StoreLaunch.make(
            catalogue: catalogue, live: { _, _ in OwnsPro() },
            arguments: ["App", "-PurchaseScenario", "owns=nothing-that-parses!!"], environment: ["PURCHASE_SCENARIO": "owns=pro"])
        #expect(!launch.isSimulated)
        // On the live store, and not merely "not simulated", which in this build is a constant.
        #expect(await launch.store.knownStanding().access(to: pro).isGranted == true)
        #expect(await StoreLaunch.preview(catalogue: catalogue, scenario: "owns=pro").knownStanding().access(to: pro).isGranted == false)
    }
    #endif
}
