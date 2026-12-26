import Foundation
import Testing
@testable import Tinkeeper

@Suite struct RenameParentTests {
    private let api = FakeAPI()
    private let info = ProductInfo(
        name: "Hazelnut spread", brand: "Nocciolata", size: Size(value: 350, unit: .gram), shape: .jar)

    private func opened(_ codes: [String] = ["9"]) async throws -> (SortingModel, [SortEntry]) {
        for code in codes {
            api.addWaiting(code, scans: 1, info: info)
            if api.lookups[code] == nil { api.unknown(code, .found, info: info) }
        }
        let model = SortingModel(api: api)
        await model.load()
        for entry in model.entries { await model.prepare(entry) }
        return (model, model.entries)
    }

    private func localAPI() -> LocalAPI {
        let folder = URL.temporaryDirectory.appending(path: "RenameParentTests-\(UUID())")
        let source = OpenFoodFacts(transport: FakeOpenFoodFacts(), pictures: folder.appending(path: "pictures"))
        return LocalAPI(folder.appending(path: "household.sqlite"), firstLocations: ["Pantry", "Cellar"], source: source)
    }

    @Test func offersToRenameWhenSecondProductJoins() async throws {
        let existing = api.addProduct("Nutella", code: "1", parent: "Nutella")
        let parent = try #require(api.parentsById[existing.parent.id])
        let (model, entries) = try await opened()
        let entry = try #require(entries.first)
        await model.choose(parent, for: entry)
        #expect(await model.save(entry))
        #expect(entry.parentToRename?.id == parent.id)
        #expect(entry.parentToRename?.name == "Nutella")
        #expect(entry.parentToRename?.productCount == 1)
        // Stays current in SortingSteps until the rename sheet is dismissed.
        #expect(model.current === entry)
        entry.parentToRename = nil
        #expect(model.current == nil)
    }

    @Test func doesNotOfferForNewParent() async throws {
        let (model, entries) = try await opened()
        let entry = try #require(entries.first)
        model.chooseNewParent(for: entry, named: "Nutella")
        #expect(await model.save(entry))
        #expect(entry.parentToRename == nil)
        #expect(model.current == nil)
    }

    @Test func doesNotOfferForEmptyExistingParent() async throws {
        let parent = api.addParent("Nutella")
        let (model, entries) = try await opened()
        let entry = try #require(entries.first)
        await model.choose(parent, for: entry)
        #expect(await model.save(entry))
        #expect(entry.parentToRename == nil)
        #expect(model.current == nil)
    }

    @Test func doesNotOfferWhenParentAlreadyHasTwoProducts() async throws {
        let first = api.addProduct("Nutella", code: "1", parent: "Hazelnut spread")
        _ = api.addProduct("Nudossi", code: "2", parent: "Hazelnut spread")
        let parent = try #require(api.parentsById[first.parent.id])
        let (model, entries) = try await opened()
        let entry = try #require(entries.first)
        await model.choose(parent, for: entry)
        #expect(await model.save(entry))
        #expect(entry.parentToRename == nil)
    }

    @Test func doesNotOfferWhenAttachingBarcodeToExistingProduct() async throws {
        let first = api.addProduct("Nutella", code: "1", parent: "Nutella")
        let parent = try #require(api.parentsById[first.parent.id])
        let (model, entries) = try await opened()
        let entry = try #require(entries.first)
        await model.choose(parent, for: entry)
        let sibling = try #require(entry.siblings.first)
        entry.attachTo = sibling
        #expect(await model.save(entry))
        #expect(entry.parentToRename == nil)
    }

    @Test func twoSequentialProductsOnlyOfferOnTheFirst() async throws {
        let existing = api.addProduct("Nutella", code: "1", parent: "Nutella")
        let parent = try #require(api.parentsById[existing.parent.id])
        let (model, entries) = try await opened(["8", "9"])
        #expect(entries.count == 2)

        await model.choose(parent, for: entries[0])
        #expect(await model.save(entries[0]))
        #expect(entries[0].parentToRename?.id == parent.id)
        #expect(model.current === entries[0])
        entries[0].parentToRename = nil
        #expect(model.current === entries[1])

        await model.choose(parent, for: entries[1])
        #expect(await model.save(entries[1]))
        #expect(entries[1].parentToRename == nil)
        #expect(model.current == nil)
    }

    @Test func preservesParentToRenameAfterStoreItemsFailure() async throws {
        let existing = api.addProduct("Nutella", code: "1", parent: "Nutella")
        let parent = try #require(api.parentsById[existing.parent.id])
        let (model, entries) = try await opened()
        let entry = try #require(entries.first)
        await model.choose(parent, for: entry)
        api.failures[.resolve] = [.lost]

        #expect(await model.save(entry) == false)
        #expect(entry.product != nil)
        #expect(entry.parentToRename?.id == parent.id)
        #expect(entry.state == .waiting)

        #expect(await model.save(entry))
        #expect(entry.parentToRename?.id == parent.id)
        #expect(entry.state == .done)
    }

    @Test func preservesParentToRenameAfterLostCreateProductAnswer() async throws {
        let existing = api.addProduct("Nutella", code: "1", parent: "Nutella")
        let parent = try #require(api.parentsById[existing.parent.id])
        let (model, entries) = try await opened()
        let entry = try #require(entries.first)
        await model.choose(parent, for: entry)
        api.failures[.createProduct] = [.answerLost]

        #expect(await model.save(entry) == false)
        #expect(entry.product == nil)
        #expect(try await api.parent(parent.id).parent.productCount == 2)

        #expect(await model.save(entry))
        #expect(entry.parentToRename?.id == parent.id)
        #expect(entry.state == .done)
    }

    @Test func keepsCurrentAfterPartialSaveSkippedUntilRenameDismissed() async throws {
        let existing = api.addProduct("Nutella", code: "1", parent: "Nutella")
        let parent = try #require(api.parentsById[existing.parent.id])
        let (model, entries) = try await opened()
        let entry = try #require(entries.first)
        await model.choose(parent, for: entry)
        api.failures[.resolve] = [.lost]

        #expect(await model.save(entry) == false)
        #expect(entry.parentToRename?.id == parent.id)
        model.skip(entry)
        #expect(model.current === entry)
        entry.parentToRename = nil
        #expect(model.current == nil)
    }

    @Test func doesNotOfferWhenCreateProductFails() async throws {
        let existing = api.addProduct("Nutella", code: "1", parent: "Nutella")
        let parent = try #require(api.parentsById[existing.parent.id])
        let (model, entries) = try await opened()
        let entry = try #require(entries.first)
        await model.choose(parent, for: entry)
        api.failures[.createProduct] = [.rejected("invalid_request")]

        #expect(await model.save(entry) == false)
        #expect(entry.parentToRename == nil)
    }

    @Test func productEditorOffersRenameWhenMovingToOneProductParent() async throws {
        let target = api.addProduct("Nutella", code: "1", parent: "Nutella")
        let moved = api.addProduct("Nocciolata", code: "2", parent: "Nocciolata")
        var draft = ProductDraft(moved)
        draft.parent = .existing(ParentRef(id: target.parent.id, name: target.parent.name))

        let rename = await ProductEditor.parentToRename(draft: draft, api: api)
        #expect(rename?.id == target.parent.id)
        #expect(rename?.name == "Nutella")
        #expect(rename?.productCount == 1)
    }

    @Test func productEditorDoesNotOfferRenameWhenStayingOnSameParent() async throws {
        let existing = api.addProduct("Nutella", code: "1", parent: "Nutella")
        let draft = ProductDraft(existing)

        #expect(await ProductEditor.parentToRename(draft: draft, api: api) == nil)
    }

    @Test func productEditorDoesNotOfferRenameWhenMovingToNewParent() async throws {
        let moved = api.addProduct("Nocciolata", code: "2", parent: "Nocciolata")
        var draft = ProductDraft(moved)
        draft.parent = .new(ParentCreate(id: UUID(), name: "Hazelnut spread", defaultLocationId: api.pantry.id))

        #expect(await ProductEditor.parentToRename(draft: draft, api: api) == nil)
    }

    @Test func productEditorDoesNotOfferRenameWhenMovingToTwoProductParent() async throws {
        let target = api.addProduct("Nutella", code: "1", parent: "Hazelnut spread")
        _ = api.addProduct("Nudossi", code: "2", parent: "Hazelnut spread")
        let moved = api.addProduct("Nocciolata", code: "3", parent: "Nocciolata")
        var draft = ProductDraft(moved)
        draft.parent = .existing(ParentRef(id: target.parent.id, name: target.parent.name))

        #expect(await ProductEditor.parentToRename(draft: draft, api: api) == nil)
    }

    @Test func receiptParentToRenameChecksExistingProductCount() async throws {
        let oneProduct = api.addProduct("Nutella", code: "1", parent: "Nutella")
        let twoProducts = api.addProduct("Nudossi", code: "2", parent: "Hazelnut spread")
        _ = api.addProduct("Ovomaltine", code: "3", parent: "Hazelnut spread")
        let empty = api.addParent("Spreads")

        let rename = await ReceiptModel.parentToRename(parentId: oneProduct.parent.id, isNewParent: false, api: api)
        #expect(rename?.id == oneProduct.parent.id)
        #expect(rename?.name == "Nutella")
        #expect(rename?.productCount == 1)

        #expect(await ReceiptModel.parentToRename(parentId: oneProduct.parent.id, isNewParent: true, api: api) == nil)
        #expect(await ReceiptModel.parentToRename(parentId: twoProducts.parent.id, isNewParent: false, api: api) == nil)
        #expect(await ReceiptModel.parentToRename(parentId: empty.id, isNewParent: false, api: api) == nil)
    }

    @Test func updateParentPreservesSettingsAndRejectsDuplicateName() async throws {
        let local = localAPI()
        let locations = try await local.stock().locations
        let cellar = try #require(locations.first { $0.name == "Cellar" })
        let minimum = Minimum(value: 500, unit: .gram)
        let nutella = try await local.createParent(ParentCreate(
            id: UUID(), name: "Nutella", defaultLocationId: cellar.id, minimum: minimum,
            asksForExpiry: true, asksForWeight: true))
        _ = try await local.createParent(ParentCreate(
            id: UUID(), name: "Jam", defaultLocationId: cellar.id))

        let renamed = try await local.updateParent(nutella.id, ParentUpdate(
            name: "Hazelnut spread", defaultLocationId: nutella.defaultLocationId, minimum: nutella.minimum,
            asksForExpiry: nutella.asksForExpiry, asksForWeight: nutella.asksForWeight,
            asksForAmount: nutella.asksForAmount))
        #expect(renamed.name == "Hazelnut spread")
        #expect(renamed.defaultLocationId == cellar.id)
        #expect(renamed.minimum == minimum)
        #expect(renamed.asksForExpiry == true)
        #expect(renamed.asksForWeight == true)

        let reloaded = try await local.parent(nutella.id).parent
        #expect(reloaded.name == "Hazelnut spread")
        #expect(reloaded.defaultLocationId == cellar.id)
        #expect(reloaded.minimum == minimum)
        #expect(reloaded.asksForExpiry == true)
        #expect(reloaded.asksForWeight == true)

        do {
            _ = try await local.updateParent(nutella.id, ParentUpdate(
                name: "jam", defaultLocationId: renamed.defaultLocationId, minimum: renamed.minimum,
                asksForExpiry: renamed.asksForExpiry, asksForWeight: renamed.asksForWeight,
                asksForAmount: renamed.asksForAmount))
            Issue.record("Should have rejected duplicate parent name")
        } catch let APIError.rejected(code, _) {
            #expect(code == "name_taken")
        }
    }
}
