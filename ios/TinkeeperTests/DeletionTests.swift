import Foundation
import Testing
@testable import Tinkeeper

@MainActor @Suite struct ProductListingTests {
    private let api = FakeAPI()

    /// Tomatoes are at home, Rice only has a minimum, and Oil and Salt are not needed.
    private func list() async throws -> ProductList {
        api.addProduct("Mutti Polpa", code: "1", parent: "Tomatoes", lots: [(api.pantry, nil, 2)])
        api.addProduct("Cirio", code: "2", parent: "Tomatoes")
        api.addParent("Rice", minimum: Minimum(value: 2, unit: .items))
        api.addProduct("Basmati", code: "3", parent: "Rice")
        api.addProduct("Monini", code: "4", parent: "Oil")
        api.addProduct("Mutti Olio", code: "5", parent: "Oil")
        api.addParent("Salt")
        return try await api.products()
    }

    private func names(_ entries: [ProductListing.Entry]) -> [String] {
        entries.map { ([$0.parent.name] + $0.products.map(\.displayName)).joined(separator: "/") }
    }

    private func row(_ name: String, in list: ProductList) throws -> ProductSelection.Row {
        for item in list.parents {
            if item.parent.name == name { return .parent(item.id) }
            if let product = item.products.first(where: { $0.displayName == name }) { return .product(product.id, of: item.id) }
        }
        throw CocoaError(.featureUnsupported)
    }

    private func chosen(_ selection: ProductSelection, in list: ProductList) -> [String] {
        selection.items(in: list).map(\.name)
    }

    @Test func filterAndSearch() async throws {
        let list = try await list()
        func entries(_ filter: ProductListing.Filter = .all, _ query: String = "") -> [String] {
            names(ProductListing.entries(in: list, filter: filter, query: query))
        }
        #expect(entries() == ["Oil/Monini/Mutti Olio", "Rice/Basmati", "Salt", "Tomatoes/Cirio/Mutti Polpa"])
        #expect(entries(.unused) == ["Oil/Monini/Mutti Olio", "Salt"])
        #expect(entries(.all, "oil") == ["Oil/Monini/Mutti Olio"])
        #expect(entries(.all, "mutti") == ["Oil/Mutti Olio", "Tomatoes/Mutti Polpa"])
        #expect(entries(.unused, "mutti") == ["Oil/Mutti Olio"])
        #expect(entries(.all, "nothing").isEmpty)
    }

    @Test func aParentIncludesItsProducts() async throws {
        let list = try await list()
        let oil = try row("Oil", in: list), monini = try row("Monini", in: list), olio = try row("Mutti Olio", in: list)
        var selection = ProductSelection()
        selection.change(to: [monini], in: list)
        selection.change(to: [monini, oil], in: list)
        #expect(selection.rows(in: list) == [oil, monini, olio])
        #expect(chosen(selection, in: list) == ["Oil"])

        // Without one of its products it cannot be deleted, but the others can.
        selection.change(to: [oil, olio], in: list)
        #expect(chosen(selection, in: list) == ["Mutti Olio"])
        selection.change(to: [oil, monini, olio], in: list)
        selection.change(to: [monini, olio], in: list)
        #expect(selection.isEmpty)

        // Several at once, with two fingers.
        selection.change(to: [oil, monini, olio], in: list)
        #expect(chosen(selection, in: list) == ["Oil"])
    }

    @Test func everyProductIsNotTheParent() async throws {
        let list = try await list()
        var selection = ProductSelection()
        selection.change(to: [try row("Monini", in: list), try row("Mutti Olio", in: list)], in: list)
        #expect(chosen(selection, in: list) == ["Monini", "Mutti Olio"])
    }

    @Test func allOfWhatIsShownAndNotAtHome() async throws {
        let list = try await list()
        func all(_ filter: ProductListing.Filter, _ query: String) -> [String] {
            let entries = ProductListing.entries(in: list, filter: filter, query: query)
            var selection = ProductSelection()
            selection.chooseAll(of: entries)
            #expect(selection.hasAll(of: entries) == !selection.isEmpty)
            return chosen(selection, in: list)
        }
        #expect(all(.all, "") == ["Oil", "Rice", "Salt", "Cirio"])
        #expect(all(.unused, "") == ["Oil", "Salt"])
        #expect(all(.unused, "salt") == ["Salt"])
        // Its other product does not match, and would go with the parent product.
        #expect(all(.all, "mutti") == ["Mutti Olio"])
        #expect(all(.all, "polpa").isEmpty)
    }

    /// What cannot be seen should not be deleted.
    @Test func searchingLeavesOutWhatIsNotShown() async throws {
        let list = try await list()
        func chosen(after filter: ProductListing.Filter, _ query: String) -> [String] {
            var selection = ProductSelection()
            selection.chooseAll(of: ProductListing.entries(in: list, filter: .all, query: ""))
            selection.keep(ProductListing.entries(in: list, filter: filter, query: query))
            return self.chosen(selection, in: list)
        }
        #expect(chosen(after: .all, "") == ["Oil", "Rice", "Salt", "Cirio"])
        #expect(chosen(after: .unused, "") == ["Oil", "Salt"])
        #expect(chosen(after: .all, "mutti") == ["Mutti Olio"])
    }

    /// Something was put in meanwhile, so it could not be deleted. It has to be seen what that is.
    @Test func whatIsChosenStaysInTheList() async throws {
        let before = try await list()
        var selection = ProductSelection()
        selection.chooseAll(of: ProductListing.entries(in: before, filter: .unused, query: "oil"))
        api.addProduct("Tin", code: "6", parent: "Oil", lots: [(api.pantry, nil, 1)])
        let after = try await api.products()
        #expect(names(ProductListing.entries(in: after, filter: .unused, query: "")) == ["Salt"])
        #expect(names(ProductListing.entries(in: after, filter: .unused, query: "", chosen: selection))
            == ["Oil/Monini/Mutti Olio/Tin", "Salt"])
        #expect(selection.items(in: after).map(\.count) == [1])
    }

    /// Somebody else has given it another name, which does not match the search.
    @Test func anotherNameLeavesTheSelection() async throws {
        let before = try await list()
        var selection = ProductSelection()
        selection.chooseAll(of: ProductListing.entries(in: before, filter: .all, query: "salt"))
        var after = before
        let index = try #require(after.parents.firstIndex { $0.parent.name == "Salt" })
        after.parents[index].parent.name = "Pepper"
        selection.keep(ProductListing.entries(in: after, filter: .all, query: "salt", chosen: selection))
        #expect(selection.isEmpty)
    }

    @Test func onlyWhatIsStillThere() async throws {
        let list = try await list()
        var selection = ProductSelection()
        selection.chooseAll(of: ProductListing.entries(in: list, filter: .unused, query: ""))
        let salt = try #require(list.parents.first { $0.parent.name == "Salt" })
        let left = list.without(parents: [salt.id], products: [])
        selection.keep(left)
        #expect(chosen(selection, in: left) == ["Oil"])
        let oil = try #require(left.parents.first { $0.parent.name == "Oil" })
        let one = left.without(parents: [], products: [oil.products[0].id])
        #expect(one.parents.first { $0.id == oil.id }?.parent.productCount == 1)
    }

    @Test func prompts() async throws {
        let list = try await list()
        func item(_ name: String) throws -> Deletable { Deletable(try #require(list.parents.first { $0.parent.name == name }).parent) }
        #expect(DeletionPrompt(for: []) == nil)

        let oil = try #require(DeletionPrompt(for: [item("Oil")]))
        #expect(oil.title == "Delete the parent product “Oil”?")
        #expect(oil.message == "This also deletes its 2 products. The history stays. This cannot be undone.")
        #expect(try DeletionPrompt(for: [item("Salt")])?.message == "The history stays. This cannot be undone.")

        let home = try #require(DeletionPrompt(for: [item("Tomatoes")]))
        #expect(home.title == "“Tomatoes” cannot be deleted yet")
        #expect(home.message == "2 items are still at home. Take them out first.")

        let cirio = Deletable(try #require(list.parents.last?.products.first))
        let several = try #require(DeletionPrompt(for: [item("Oil"), item("Salt"), item("Tomatoes"), cirio]))
        #expect(several.title == "Delete 5 entries?")
        #expect(several.message == """
        Parent products: Oil; Salt. All their products are deleted with them.

        Products: Cirio

        The history stays. This cannot be undone.

        What is still at home stays.
        """)
        let many = (1...12).map { Deletable(api.addParent("P\($0)")) }
        #expect(DeletionPrompt(for: many)?.message.contains("P9; P10 and 2 more.") == true)
        let failed = try DeletionPrompt.failed([
            DeletionFailure(item: item("Oil"), reason: "No."), DeletionFailure(item: cirio, reason: "Lost.", isUnsure: true),
            DeletionFailure(item: item("Salt"), reason: "No."),
        ])
        #expect(failed.message == """
        Oil; Salt: No.

        Cirio: Lost.

        “Cirio” may have been deleted already. Trying again does no harm.
        """)
    }
}

@MainActor @Suite struct DeletingTests {
    private let api = FakeAPI()
    private let model: AppModel
    private let changes: StockChanges

    init() {
        model = AppModel(api: api)
        changes = StockChanges(api: api, model: model)
    }

    private func parents(_ names: String...) -> [Deletable] { names.map { Deletable(api.addParent($0)) } }

    private func event(_ product: Product) -> StockEvent {
        StockEvent(
            id: UUID(), type: .use, productId: product.id, productName: product.displayName, parent: product.parent,
            delta: -1, userName: "A", createdAt: .now, undoes: nil, undoneBy: nil)
    }

    @Test func deletesAndSaysSo() async throws {
        let tin = api.addProduct("Tin", code: "1"), other = api.addProduct("Jar", code: "2", parent: "Jars")
        changes.confirm(event(tin))
        #expect(changes.canUndo(event(tin)))
        let revision = model.stockRevision
        let failures = await changes.delete([Deletable(try await api.parent(tin.parent.id).parent)])
        #expect(failures == [])
        #expect(changes.confirmation?.text == "Deleted “Parent”")
        #expect(changes.confirmation?.undoes == nil, "What is gone cannot be undone")
        #expect(changes.deletedParents == [tin.parent.id])
        #expect(model.stockRevision == revision + 1)
        #expect(!changes.hasPage(event(tin)))
        #expect(!changes.canUndo(event(tin)))
        #expect(changes.hasPage(event(other)) && changes.canUndo(event(other)))
    }

    @Test func aDeletedProductLeavesItsParent() async throws {
        let tin = api.addProduct("Tin", code: "1")
        #expect(await changes.delete([Deletable(tin)]) == [])
        #expect(changes.hasPage(event(tin)))
        #expect(!changes.canUndo(event(tin)))
        #expect(try await api.parent(tin.parent.id).products.isEmpty)
    }

    /// Somebody has put something in meanwhile.
    @Test func whatIsRefusedDoesNotStopTheRest() async throws {
        let items = parents("A", "B", "C")
        api.addProduct("Tin", code: "1", parent: "B", lots: [(api.pantry, nil, 1)])
        let failures = await changes.delete(items)
        #expect(failures == [DeletionFailure(
            item: items[1], reason: "Some of it is still at home. Take it out first.")])
        #expect(changes.deletedParents == [items[0].id, items[2].id])
        #expect(changes.confirmation?.text == "Deleted 2 entries")
    }

    @Test func aLostAnswerIsAskedForAgain() async throws {
        let items = parents("A", "B")
        api.failures[.deleteParent] = [.answerLost, nil, .lost]
        #expect(await changes.delete(items) == [])
        #expect(api.deletions == [items[0].id, items[0].id, items[1].id, items[1].id])
        #expect(try await api.products().parents.isEmpty)
    }

    @Test func withoutAConnectionTheRestStays() async throws {
        let items = parents("A", "B", "C", "D")
        api.failures[.deleteParent] = [nil, .answerLost, .lost]
        let failures = try #require(await changes.delete(items))
        #expect(failures.map(\.item) == Array(items[1...]))
        #expect(failures.map(\.isUnsure) == [true, false, false])
        #expect(api.deletions.count == 3, "The others would only take as long to fail")
        #expect(changes.deletedParents == [items[0].id])

        // Again with what was left, of which one had arrived.
        #expect(await changes.delete(failures.map(\.item)) == [])
        #expect(try await api.products().parents.isEmpty)
    }

    /// Merged into another one, for example, where its products still are.
    @Test func whatIsGoneAlreadyWasNotDeleted() async {
        api.failures[.deleteParent] = [.rejected("not_found")]
        let items = parents("A")
        #expect(await changes.delete(items) == [DeletionFailure(item: items[0], reason: "This does not exist any more.")])
        #expect(changes.confirmation == nil)
    }

    /// Somebody else has added a product since the question was asked.
    @Test func onlyWhatTheQuestionSaid() async throws {
        let tin = api.addProduct("Tin", code: "1")
        let asked = Deletable(try await api.parent(tin.parent.id).parent)
        api.addProduct("Jar", code: "2")
        let failures = await changes.delete([asked])
        #expect(failures?.map(\.reason) == ["It has other products by now. Look at them first."])
        #expect(try await api.parent(tin.parent.id).products.count == 2)
    }

    /// The page may be gone by then, so it is not kept there.
    @Test func failuresAreReported() async {
        #expect(changes.problem == nil)
        api.failures[.deleteParent] = [.rejected("still_in_stock")]
        await changes.delete(parents("A"))
        #expect(changes.problem?.title == "“A” was not deleted")
        #expect(changes.problem?.request == nil)
        #expect(!changes.isDeleting && !changes.isSending)
    }

    @Test func nothingElseIsSentMeanwhile() async {
        let items = parents("A")
        api.isHeld = true
        let first = Task { await changes.delete(items) }
        while api.deletions.isEmpty { await Task.yield() }
        #expect(changes.isSending)
        #expect(await changes.delete(items) == nil)
        api.release()
        #expect(await first.value == [])
        #expect(api.deletions.count == 1)
    }
}
