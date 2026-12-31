// AppKit hosts the view: `.task` runs only for a view that is in a window. iOS has no
// way to do the same from a package test, and the modifier has no platform branch in it.
#if os(macOS) && !targetEnvironment(macCatalyst)

import AppKit
import PurchaseCore
import PurchaseUI
import SwiftUI
import Synchronization
import Testing

private let pro: ProductID = "com.example.pro"
private let catalogue: Catalogue = [.unlock(pro)]

/// A store front that counts what it is asked, and owns what it is told to.
private final class Counting: StoreFront {
    private let counts = Mutex<(owned: Int, products: Int)>((0, 0))
    let owns: Bool

    init(owns: Bool) { self.owns = owns }

    var ownedReads: Int { counts.withLock { $0.owned } }
    var productReads: Int { counts.withLock { $0.products } }

    func products() async throws(PurchaseError) -> [StoreProduct] {
        counts.withLock { $0.products += 1 }
        return [StoreProduct(id: pro, displayName: "Pro", displayPrice: "9.99", price: 9.99)]
    }
    func ownedProducts() async -> [OwnedProduct] {
        counts.withLock { $0.owned += 1 }
        return owns ? [OwnedProduct(id: pro, originalPurchaseDate: .distantPast)] : []
    }
    func purchase(
        _ id: ProductID, options: PurchaseOptions, confirmation: PurchaseConfirmation
    ) async throws(PurchaseError) -> PurchaseOutcome { .cancelled }
    func restorePurchases() async throws(PurchaseError) -> RestoreOutcome { .completed }
    func transactionUpdates() -> AsyncStream<TransactionUpdate> { AsyncStream { _ in } }
}

/// Which store the root is on: changed, the same view position is handed another store.
@MainActor
@Observable
private final class Chosen {
    var store: PurchaseStore
    var loadsProducts = true
    var redraws = 0
    init(_ store: PurchaseStore) { self.store = store }
}

private struct Root: View {
    let chosen: Chosen

    var body: some View {
        Text("redrawn \(chosen.redraws) times")
            .purchaseStore(chosen.store, loadsProducts: chosen.loadsProducts)
    }
}

@MainActor
@Suite("purchaseStore(_:) starts the store it is given", .timeLimit(.minutes(1)))
struct PurchaseStoreModifierTests {
    /// The view, in a window that is never shown, which is enough for `.task` to run.
    private func host(_ chosen: Chosen) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Root(chosen: chosen))
        window.layoutIfNeeded()
        return window
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    @Test("the store is started, and its prices loaded, when the view appears")
    func starts() async {
        let front = Counting(owns: true)
        let store = PurchaseStore(catalogue: catalogue, front: front)
        let window = host(Chosen(store))
        defer { window.close() }
        #expect(await eventually { store.standing.isKnown && store.productLoad == .loaded })
        #expect(store.standing.access(to: pro).isGranted == true)
        #expect(front.ownedReads == 1)
        #expect(front.productReads == 1)
    }

    @Test("handed ANOTHER store at the same place, that one is started too: not left unknown behind a spinner")
    func startsAReplacement() async {
        let first = PurchaseStore(catalogue: catalogue, front: Counting(owns: false))
        let secondFront = Counting(owns: true)
        let second = PurchaseStore(catalogue: catalogue, front: secondFront)
        let chosen = Chosen(first)
        let window = host(chosen)
        defer { window.close() }
        #expect(await eventually { first.standing.isKnown })
        #expect(!second.standing.isKnown)

        chosen.store = second
        #expect(await eventually { second.standing.isKnown && second.productLoad == .loaded })
        #expect(second.standing.access(to: pro).isGranted == true)
        #expect(secondFront.ownedReads == 1)
    }

    @Test("redrawn with the SAME store, it is not started again, nor its prices loaded again")
    func sameStoreOnce() async {
        let front = Counting(owns: true)
        let store = PurchaseStore(catalogue: catalogue, front: front)
        let chosen = Chosen(store)
        let window = host(chosen)
        defer { window.close() }
        #expect(await eventually { store.productLoad == .loaded })
        for _ in 0..<5 {
            chosen.redraws += 1
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(front.ownedReads == 1)
        #expect(front.productReads == 1)
    }

    @Test("told not to load prices, a replacement store is started and its prices left alone")
    func replacementWithoutPrices() async {
        let secondFront = Counting(owns: true)
        let second = PurchaseStore(catalogue: catalogue, front: secondFront)
        let chosen = Chosen(PurchaseStore(catalogue: catalogue, front: Counting(owns: false)))
        chosen.loadsProducts = false
        let window = host(chosen)
        defer { window.close() }
        #expect(await eventually { chosen.store.standing.isKnown })
        chosen.store = second
        #expect(await eventually { second.standing.isKnown })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(second.productLoad == .notLoaded)
        #expect(secondFront.productReads == 0)
    }
}

#endif
