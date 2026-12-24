import Foundation
import Testing
@testable import Tinkeeper

@Suite struct InboxSortingTests {
    private let api = FakeAPI()
    private let info = ProductInfo(
        name: "Oat drink", brand: "Oatly", size: Size(value: 1000, unit: .millilitre), shape: .carton)

    private func opened(scans: [Int] = [1]) async throws -> (SortingModel, SortEntry) {
        for count in scans { api.addWaiting("9", scans: count, info: info) }
        if api.lookups["9"] == nil { api.unknown("9", .found, info: info) }
        let model = SortingModel(api: api)
        await model.load()
        let entry = try #require(model.current)
        await model.prepare(entry)
        return (model, entry)
    }

    private func product() throws -> Product {
        try #require(api.productsById.values.first { $0.barcodes.contains { $0.code == "9" } })
    }

    @Test func prefilled() async throws {
        let parent = api.addParent("Oat milk")
        api.unknown("9", .found, info: info, suggested: parent)
        let (_, entry) = try await opened(scans: [1, 2])
        #expect(entry.details.name == "Oat drink")
        #expect(entry.details.size == "1")
        #expect(entry.details.unit == .litre)
        #expect(entry.scans == 3)
        #expect(entry.isSuggestion)
        #expect(entry.parentName == "Oat milk")
        #expect(entry.locationId == api.pantry.id)
        #expect(entry.edits == ProductInfo())
        #expect(entry.clearedFields.isEmpty)
    }

    @Test func itemsKeepTheirDates() async throws {
        let early = try #require(LocalDate("2027-03-12")), late = try #require(LocalDate("2028-01-31"))
        api.addWaiting("9", scans: 1, expiresOn: early)
        api.addWaiting("9", scans: 2, expiresOn: late)
        let (model, entry) = try await opened(scans: [])
        #expect(entry.hasSeveralDates)
        model.chooseNewParent(for: entry)
        entry.newParent.name = "Oat milk"
        #expect(await model.save(entry))
        let lots = api.stockLots(of: try product())
        #expect(Dictionary(uniqueKeysWithValues: lots.map { ($0.expiresOn, $0.count) }) == [early: 1, late: 2])
    }

    @Test func oneDateForAll() async throws {
        let early = try #require(LocalDate("2027-03-12")), late = try #require(LocalDate("2028-01-31"))
        api.addWaiting("9", scans: 1, expiresOn: early)
        api.addWaiting("9", scans: 1, expiresOn: nil)
        let (model, entry) = try await opened(scans: [])
        entry.chooseExpiry(late)
        #expect(!entry.hasSeveralDates)
        model.chooseNewParent(for: entry)
        entry.newParent.name = "Oat milk"
        #expect(await model.save(entry))
        #expect(api.stockLots(of: try product()).map(\.expiresOn) == [late])
    }

    @Test func newParentAndProduct() async throws {
        let (model, entry) = try await opened(scans: [1, 1])
        #expect(entry.problem != nil)
        model.chooseNewParent(for: entry)
        #expect(entry.newParent.name == "Oat drink")
        entry.newParent.name = "Oat milk"
        entry.newParent.minimum = MinimumDraft(Minimum(value: 2, unit: .items))
        model.setDefaultLocation(api.cellar.id, for: entry)
        entry.details.brand = "Oatly AB"
        entry.itemsPerScan = 6
        #expect(await model.save(entry))

        #expect(api.log.filter { [.createParent, .createProduct, .resolve].contains($0) }
            == [.createParent, .createProduct, .resolve, .resolve])
        #expect(api.parentRequests[0].minimum == Minimum(value: 2, unit: .items))
        #expect(api.productRequests[0].edits == ProductInfo(brand: "Oatly AB"), "Only what was changed")
        #expect(api.productRequests[0].barcode == Barcode(code: "9", itemsPerScan: 6))
        let made = try product()
        #expect(api.count(of: made) == 12)
        #expect(api.stockLots(of: made).map(\.locationId) == [api.cellar.id])
        #expect(api.inboxItems.isEmpty)
        #expect(entry.state == .done)
        #expect(model.current == nil)
    }

    @Test func editsAndClearedFields() async throws {
        let (model, entry) = try await opened()
        await model.choose(api.addParent("Oat milk"), for: entry)
        entry.details.brand = " "
        entry.details.size = "0,75"
        entry.details.shape = .bottle
        entry.details.look = PackageLook(drawing: "bottle", palette: "wine")
        #expect(await model.save(entry))
        #expect(api.productRequests[0].edits == ProductInfo(size: Size(value: 750, unit: .millilitre), shape: .bottle,
            look: PackageLook(drawing: "bottle", palette: "wine")))
        #expect(api.productUpdates == [ProductUpdate(clear: [.brand])])
    }

    @Test func wrongSizeIsNotSent() async throws {
        let (model, entry) = try await opened()
        await model.choose(api.addParent("Oat milk"), for: entry)
        entry.details.size = "much"
        #expect(await model.save(entry) == false)
        #expect(api.productRequests.isEmpty)
    }

    @Test(arguments: [FakeAPI.Call.createParent, .createProduct, .updateProduct, .resolve, .send], [true, false])
    func continuesWhereItStopped(step: FakeAPI.Call, arrived: Bool) async throws {
        let (model, entry) = try await opened(scans: [1, 1])
        model.chooseNewParent(for: entry, named: "Oat milk")
        entry.details.brand = ""
        entry.scans = 5
        // For resolving, the second item fails.
        api.failures[step] = (step == .resolve ? [nil] : []) + [arrived ? .answerLost : .lost]
        #expect(await model.save(entry) == false)
        #expect(entry.message != nil)
        #expect(entry.hasStarted)
        #expect(entry.state == .waiting)

        #expect(await model.save(entry))
        #expect(api.parentsById.count == 1)
        #expect(api.productsById.count == 1)
        #expect(Set(api.parentRequests.map(\.id)).count == 1)
        #expect(Set(api.productRequests.map(\.id)).count == 1)
        #expect(Set(api.resolveRequests.map(\.eventId)).count == 2)
        #expect(Set(api.sent.map(\.id)).count == 1)
        #expect(api.count(of: try product()) == 5)
        #expect(api.inboxItems.isEmpty)
    }

    @Test func takenNameLeadsToTheExistingParent() async throws {
        let parent = api.addParent("Oat Milk")
        let (model, entry) = try await opened()
        model.chooseNewParent(for: entry, named: "oat milk")
        #expect(await model.save(entry) == false)
        #expect(entry.parentName == "Oat Milk")
        #expect(entry.message?.contains("Oat Milk") == true)
        #expect(await model.save(entry))
        #expect(try product().parent.id == parent.id)
        #expect(api.parentsById.count == 1)
    }

    @Test func attachesToAnExistingProduct() async throws {
        let known = api.addProduct("Oat drink", code: "1", parent: "Oat milk")
        let (model, entry) = try await opened()
        await model.choose(try #require(api.parentsById.values.first), for: entry)
        #expect(entry.siblings.map(\.id) == [known.id])
        entry.attachTo = entry.siblings[0]
        #expect(await model.save(entry))
        #expect(api.productRequests.isEmpty)
        #expect(api.count(of: known) == 1)
        #expect(api.productsById[known.id]?.barcodes.count == 2)
    }

    @Test func fewerThanScanned() async throws {
        let (model, entry) = try await opened(scans: [3])
        await model.choose(api.addParent("Oat milk"), for: entry)
        entry.scans = 1
        entry.itemsPerScan = 2
        #expect(await model.save(entry))
        #expect(api.count(of: try product()) == 2)
    }

    @Test func alreadySortedOutBySomebodyElse() async throws {
        let (model, entry) = try await opened()
        await model.choose(api.addParent("Oat milk"), for: entry)
        let theirs = api.addProduct("Oat drink", code: "9", parent: "Plant milk", itemsPerScan: 2)
        #expect(await model.save(entry) == false)
        #expect(entry.product?.id == theirs.id)
        #expect(entry.itemsPerScan == 2)
        #expect(await model.save(entry))
        #expect(api.count(of: theirs) == 2)
    }

    @Test func knownWhenOpened() async throws {
        let known = api.addProduct("Oat drink", code: "9", parent: "Oat milk")
        let (model, entry) = try await opened()
        #expect(entry.problem == nil)
        #expect(await model.save(entry))
        #expect(api.productRequests.isEmpty)
        #expect(api.count(of: known) == 1)
    }

    @Test func skipAndDiscard() async throws {
        api.addWaiting("8")
        let (model, first) = try await opened()
        model.skip(first)
        #expect(api.inboxItems.count == 2)
        let second = try #require(model.current)
        #expect(second.code == "9")
        api.failures[.discard] = [.lost]
        #expect(await model.discard(second) == false)
        #expect(second.message != nil)
        #expect(await model.discard(second))
        #expect(api.inboxItems.map(\.code) == ["8"])
        #expect(model.current == nil)
        #expect(model.waiting.count == 1)
    }

    @Test func worksWithoutALookup() async throws {
        api.failures[.lookUp] = [.lost]
        let (_, entry) = try await opened()
        #expect(entry.isPrepared)
        #expect(entry.details.name == "Oat drink")
    }

    @Test func loadingFails() async {
        api.failures[.inbox] = [.lost]
        let model = SortingModel(api: api)
        await model.load()
        guard case .failed = model.phase else { Issue.record("Should have failed"); return }
        await model.load()
        #expect(model.phase == .ready)
    }

    @Test func fromAScanSession() async throws {
        api.addWaiting("7")
        let session = ScanSession(api: api)
        session.mode = .putIn
        session.scanned("9")
        session.scanned("9")
        await session.idle()
        let model = SortingModel(api: api, scanned: session.waitingItems, locations: session.locations)
        api.failures[.inbox] = [.lost]
        await model.load()
        #expect(model.entries.map(\.code) == ["9"], "Not what was waiting before")
        #expect(model.entries.first?.scans == 2)
    }

    @Test func olderItemsWithTheSameBarcodeComeAlong() async throws {
        api.addWaiting("9", scans: 2)
        let session = ScanSession(api: api)
        session.mode = .putIn
        session.scanned("9")
        await session.idle()
        let model = SortingModel(api: api, scanned: session.waitingItems, locations: session.locations)
        await model.load()
        let entry = try #require(model.entries.first)
        #expect(entry.scans == 3)
        #expect(entry.olderScans == 2)
        await model.prepare(entry)
        await model.choose(api.addParent("Oat milk"), for: entry)
        #expect(await model.save(entry))
        #expect(api.count(of: try product()) == 3)
    }

    // MARK: Weights and pieces

    @Test func weightDependsOnParentAndSize() async throws {
        let (model, entry) = try await opened()
        await model.choose(api.addParent("Cherries", asksForWeight: true), for: entry)
        entry.weight.text = "500"
        #expect(!entry.asksForWeight, "It has a size")
        #expect(entry.itemWeight == nil)
        entry.details.size = ""
        #expect(entry.asksForWeight)
        #expect(entry.itemWeight == 500)

        model.chooseNewParent(for: entry, named: "Plums")
        #expect(!entry.asksForWeight)
        entry.newParent.asksForWeight = true
        #expect(entry.asksForWeight)
    }

    @Test func weightOfAnExistingProduct() async throws {
        let bag = api.addProduct("Bag", code: "1", parent: "Cherries", asksForWeight: true)
        let box = api.addProduct("Box", code: "2", parent: "Cherries", size: Size(value: 400, unit: .gram))
        let (model, entry) = try await opened()
        await model.choose(try #require(api.parentsById[bag.parent.id]), for: entry)
        entry.attachTo = entry.siblings.first { $0.id == box.id }
        #expect(!entry.asksForWeight)
        entry.attachTo = entry.siblings.first { $0.id == bag.id }
        #expect(entry.asksForWeight, "The size in the form is not of this product")
    }

    @Test func weightIsSentForEveryItem() async throws {
        let (model, entry) = try await opened(scans: [1, 2])
        await model.choose(api.addParent("Cherries", asksForWeight: true), for: entry)
        entry.details.size = ""
        entry.weight.text = "much"
        #expect(entry.problem != nil)
        #expect(await model.save(entry) == false)
        #expect(api.productRequests.isEmpty)
        entry.weight = WeightDraft(480)
        entry.scans = 4
        #expect(await model.save(entry))
        #expect(api.resolveRequests.map(\.weight) == [480, 480])
        #expect(api.stockLots(of: try product()).map(\.weight) == [480], "Also the one more than was scanned")
        #expect(api.count(of: try product()) == 4)
    }

    @Test func weightCountsTowardsTheMinimum() async throws {
        let (model, entry) = try await opened()
        let kilogram = Minimum(value: 1000, unit: .gram)
        await model.choose(api.addParent("Cherries", minimum: kilogram, asksForWeight: true), for: entry)
        #expect(entry.uncountedMinimum == kilogram)
        entry.details.size = ""
        #expect(entry.uncountedMinimum == kilogram)
        entry.weight.text = "500"
        #expect(entry.uncountedMinimum == nil)
    }

    @Test func piecesAreWhole() async throws {
        let (model, entry) = try await opened()
        await model.choose(api.addParent("Eggs"), for: entry)
        entry.details.unit = .pieces
        entry.details.size = "2,5"
        #expect(entry.problem.map { String(localized: $0) } == String(localized: .sortProblemPieces))
        entry.details.size = "6"
        #expect(await model.save(entry))
        #expect(api.productRequests[0].edits.size == Size(value: 6, unit: .pieces))
    }

    @Test func byHand() async throws {
        let model = SortingModel(api: api, byHand: 2, locations: [api.pantry])
        await model.load()
        let entry = try #require(model.current)
        entry.details.name = "Cheese"
        model.chooseNewParent(for: entry)
        api.failures[.send] = [.answerLost]
        #expect(await model.save(entry) == false)
        #expect(await model.save(entry))
        #expect(api.productRequests[0].barcode == nil)
        #expect(api.sent[0] == api.sent[1])
        #expect(api.count(of: try #require(api.productsById.values.first)) == 2)
        #expect(!api.log.contains(.inbox))
    }
}
