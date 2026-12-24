import Foundation
import Observation

/// Adding without a barcode: looks for the parent product first, and then leads to putting in one of its products or
/// to the form for a new one. Holds where in that ``AddSheet`` is.
@Observable
final class AddByHand {
    enum Start {
        case search
        /// A new product of this parent product, which was chosen before scanning. Going back leads to the search.
        case productOf(ParentSummary)
        /// Putting in one of its products, or a new one if it has none.
        case parent(ParentDetail)
        /// A new product, with this name for its parent product.
        case named(String)
    }

    enum Page: Hashable { case search, putIn, newProduct }

    let root: Page
    /// Over the first page.
    var path: [Page] = []
    /// Its products are loading until ``detail`` is there.
    private(set) var parent: ParentSummary?
    private(set) var detail: ParentDetail?
    private(set) var problem: String?
    private(set) var form: SortingModel?
    private(set) var locations: [Location]

    let api: any TinkeeperAPI
    /// From the scan of a barcode that cannot be used, or as usual.
    let count: Int
    let expiresOn: LocalDate?
    /// Of one item, in grams.
    let weight: Int?
    /// The line of a receipt that this puts in.
    let receipt: ReceiptMark?

    init(
        api: any TinkeeperAPI, start: Start, count: Int = 1, expiresOn: LocalDate? = nil, weight: Int? = nil,
        locations: [Location], receipt: ReceiptMark? = nil
    ) {
        self.api = api
        self.count = count
        self.expiresOn = expiresOn
        self.weight = weight
        self.receipt = receipt
        self.locations = locations
        switch start {
        case .search, .productOf:
            root = .search
        case let .parent(detail):
            root = detail.products.isEmpty ? .newProduct : .putIn
            parent = detail.parent
            self.detail = detail
        case .named:
            root = .newProduct
        }
        if case let .productOf(parent) = start {
            self.parent = parent
            addNewProduct()
        }
        guard root == .newProduct else { return }
        if case let .named(name) = start { form = newForm(named: name) } else { form = newForm() }
    }

    /// Found by searching.
    func choose(_ parent: ParentSummary) {
        // A second tap while the first is still opening.
        guard path.isEmpty else { return }
        self.parent = parent
        detail = nil
        problem = nil
        if parent.productCount == 0 {
            addNewProduct()
        } else {
            path = [.putIn]
        }
    }

    /// For the parent product that was chosen.
    func loadProducts() async {
        guard detail == nil, let parent else { return }
        problem = nil
        do {
            if locations.isEmpty { locations = try await api.stock().locations }
            let loaded = try await api.parent(parent.id)
            // Somebody may have gone back meanwhile.
            guard self.parent?.id == parent.id, path == [.putIn] else { return }
            self.parent = loaded.parent
            if loaded.products.isEmpty {
                form = newForm()
                path = [.newProduct]
            } else {
                detail = loaded
            }
        } catch is CancellationError {
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Of the parent product that was chosen.
    func addNewProduct() {
        guard path.last != .newProduct else { return }
        form = newForm()
        path.append(.newProduct)
    }

    /// Of a new parent product with this name.
    func addNewProduct(named name: String) {
        guard path.isEmpty else { return }
        form = newForm(named: name)
        path = [.newProduct]
    }

    /// Each form has ids of its own, which it keeps when something is sent again.
    private func newForm(named name: String? = nil) -> SortingModel {
        SortingModel(
            api: api, byHand: count, expiresOn: expiresOn, weight: weight, locations: locations,
            parent: name == nil ? parent : nil, newParentName: name, receipt: receipt)
    }
}
