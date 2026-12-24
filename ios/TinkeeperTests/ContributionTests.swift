import Foundation
import Testing
@testable import Tinkeeper

@Suite struct ContributionTests {
    private func product(_ codes: [String], lookedUp: ProductInfo? = nil) -> Product {
        Product(
            id: UUID(), parent: ParentRef(id: UUID(), name: "Potatoes"), info: ProductInfo(name: "Waxy potatoes"),
            displayName: "Waxy potatoes", editedFields: [.name], lookedUp: lookedUp,
            barcodes: codes.map { Barcode(code: $0) }, count: 0, lots: [])
    }

    @Test func opensThePageOfTheBarcode() throws {
        let missing = try #require(Contribution(product(["4337256713443", "7610000000001"])))
        #expect(missing.page.absoluteString == "https://world.openfoodfacts.org/product/4337256713443")
        #expect(missing.name == "Waxy potatoes")
    }

    @Test func onlyForWhatIsMissing() {
        #expect(Contribution(product([])) == nil)
        #expect(Contribution(product(["2000000000008"])) == nil)
        #expect(Contribution(product(["4337256713443"], lookedUp: ProductInfo(name: "Kartoffeln"))) == nil)
    }

    @Test func isCalledLikeItsParentWithoutAName() throws {
        var product = product(["4337256713443"])
        product.info.name = nil
        product.displayName = "Potatoes"
        let missing = try #require(Contribution(product))
        #expect(missing.name == "Potatoes")
        #expect(ProductDraft(product).contribution(missing)?.name == "Potatoes")
    }

    @Test func usesWhatIsTyped() throws {
        let product = product(["4337256713443"])
        var draft = ProductDraft(product)
        draft.details.name = " Small potatoes "
        draft.details.brand = "REWE"
        draft.details.size = "2"
        draft.details.unit = .kilogram
        let missing = try #require(Contribution(product))
        let typed = try #require(draft.contribution(missing))
        #expect(typed.name == "Small potatoes")
        #expect(typed.brand == "REWE")
        #expect(typed.size == "2 kg")
    }
}
