import Foundation
import Testing
@testable import Tinkeeper

@Suite struct PackagePhotoTests {
    private let api = FakeAPI()
    private let session: ScanSession
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    init() {
        session = ScanSession(api: api)
        session.mode = .putIn
    }

    private func photo(_ likeness: Double, after seconds: TimeInterval) -> PackagePhoto {
        PackagePhoto(jpeg: Data("\(likeness)".utf8), likeness: likeness, takenAt: start + seconds)
    }

    private func scan(_ code: String, after seconds: TimeInterval = 0) async {
        session.scanned(code, at: start + seconds)
        await session.idle()
    }

    @Test func keepsTheOneMostLikeAFront() async {
        await scan("9")
        #expect(session.takesPhotos)
        #expect(session.wantsFront)
        for (likeness, seconds) in [(-1.0, 0.3), (0.2, 1), (-0.5, 1.5)] { session.photoTaken(photo(likeness, after: seconds)) }
        #expect(session.photos["9"]?.likeness == 0.2)
        #expect(session.wantsFront)
        session.photoTaken(photo(1, after: 2))
        #expect(session.photos["9"]?.likeness == 1)
        #expect(!session.wantsFront)
    }

    @Test func anotherScanBringsANewPhoto() async {
        await scan("9")
        session.photoTaken(photo(-0.2, after: 1))
        await scan("9", after: 10)
        session.photoTaken(photo(-1, after: 10.3))
        #expect(session.photos["9"]?.likeness == -1, "The newer one, as neither is a front")
        session.photoTaken(photo(1.4, after: 11))
        await scan("9", after: 20)
        #expect(session.wantsFront)
        session.photoTaken(photo(-1, after: 20.3))
        #expect(session.photos["9"]?.likeness == 1.4, "The side with the barcode does not replace a front")
        session.photoTaken(photo(0.8, after: 21))
        #expect(session.photos["9"]?.likeness == 0.8)
    }

    @Test func removedAndScannedAgainStartsOver() async {
        await scan("9")
        session.photoTaken(photo(1.4, after: 1))
        session.discard(session.rows[0])
        await session.idle()
        #expect(session.rows.isEmpty)
        #expect(session.photos["9"] != nil, "Removing can be undone")
        await scan("9", after: 5)
        #expect(session.photos["9"] == nil)
        session.photoTaken(photo(-1, after: 5.3))
        #expect(session.photos["9"]?.likeness == -1)
    }

    @Test func anotherRowKeepsThePhoto() async {
        await scan("9")
        session.photoTaken(photo(1, after: 1))
        await scan("8", after: 10)
        session.discard(session.rows[0])
        await session.idle()
        await scan("9", after: 20)
        #expect(session.photos["9"]?.likeness == 1)
    }

    @Test func aPictureFromBeforeTheScanIsNotUsed() async {
        await scan("9", after: 10)
        session.photoTaken(photo(1, after: 9.8))
        #expect(session.photos["9"] == nil)
        session.photoTaken(photo(-1, after: 10.2))
        #expect(session.photos["9"]?.likeness == -1)
    }

    @Test func aPhotoFromBeforeTheAnswerIsKept() async {
        session.scanned("9", at: start)
        session.photoTaken(photo(-1, after: 0.1))
        #expect(session.photos["9"] == nil, "It is not known yet whether it is needed")
        await session.idle()
        #expect(session.photos["9"]?.likeness == -1)
    }

    @Test func noneOfKnownProducts() async {
        api.addProduct("Tin", code: "1")
        session.scanned("1", at: start)
        session.photoTaken(photo(1, after: 0.1))
        await session.idle()
        #expect(!session.takesPhotos)
        #expect(session.photos.photos.isEmpty)
    }

    @Test func noneOfWhatIsTakenOut() async {
        session.mode = .takeOut
        await scan("9")
        #expect(!session.takesPhotos)
    }

    @Test func whatIsHeldUpLaterIsTheNextProduct() async {
        await scan("9")
        session.photoTaken(photo(-1, after: 0.3))
        session.photoTaken(photo(1, after: PhotoTaking.patience + 1))
        #expect(session.photos["9"]?.likeness == -1)
        #expect(!session.takesPhotos)
    }

    @Test func aFrontJustBeforeTheNextBarcodeBelongsToThat() async {
        await scan("9")
        session.photoTaken(photo(-1, after: 0.3))
        session.photoTaken(photo(1, after: 4))
        await scan("8", after: 5)
        #expect(session.photos["9"]?.likeness == -1)
        #expect(session.photos["8"]?.likeness == 1)
        #expect(!session.wantsFront)
    }

    @Test func aFrontShownInTimeStays() async {
        await scan("9")
        session.photoTaken(photo(-1, after: 0.3))
        session.photoTaken(photo(1, after: 2))
        await scan("8", after: 5)
        #expect(session.photos["9"]?.likeness == 1)
        #expect(session.photos["8"] == nil)
    }

    @Test func anotherPhotoCanTakeItsTime() async {
        await scan("9")
        session.photoTaken(photo(1, after: 1))
        session.retakePhoto(of: session.rows[0], at: start + 20)
        #expect(session.photos["9"] == nil)
        session.photoTaken(photo(0.1, after: 60))
        #expect(session.photos["9"]?.likeness == 0.1)
    }

    @Test func goneOnceSortedOutOrTakenAway() async {
        await scan("9")
        session.photoTaken(photo(1, after: 1))
        await scan("8", after: 10)
        session.photoTaken(photo(1, after: 11))
        session.changeCount(of: session.rows[0], by: -1)
        await session.idle()
        session.close()
        #expect(session.photos["8"] == nil)
        #expect(session.photos["9"] != nil, "It waits in the inbox")

        let model = SortingModel(
            api: api, scanned: session.waitingItems, locations: session.locations, photos: session.photos)
        model.read = { _, _ in ProductInfo(name: "Potatoes", size: Size(value: 1500, unit: .gram)) }
        await model.load()
        let entry = model.entries[0]
        await model.prepare(entry)
        #expect(entry.onPhoto == nil, "Only a photo taken for that is read")
        entry.details.brand = "REWE"
        await model.readPhoto(photo(0.4, after: 30), of: entry)
        #expect(session.photos["9"]?.takenAt == start + 30)
        #expect(entry.details.info == ProductInfo(name: "Potatoes", brand: "REWE", size: Size(value: 1500, unit: .gram)))
        model.chooseNewParent(for: entry)
        #expect(await model.save(entry))
        #expect(session.photos.photos.isEmpty)
    }

    @Test func anotherPhotoCorrectsTheFirst() async {
        await scan("9")
        let model = SortingModel(
            api: api, scanned: session.waitingItems, locations: session.locations, photos: session.photos)
        await model.load()
        let entry = model.entries[0]
        await model.prepare(entry)
        model.read = { _, _ in ProductInfo(name: "Drillinge", brand: "Drillinge") }
        await model.readPhoto(photo(1, after: 30), of: entry)
        entry.details.name = "Waxy potatoes"
        model.read = { _, _ in ProductInfo(name: "Potatoes", brand: "REWE") }
        await model.readPhoto(photo(1, after: 40), of: entry)
        #expect(entry.details.name == "Waxy potatoes", "Typed by the user")
        #expect(entry.details.brand == "REWE")
        model.read = { _, _ in nil }
        await model.readPhoto(photo(1, after: 50), of: entry)
        #expect(entry.isPhotoUnreadable)
        #expect(entry.details.brand == "REWE")
    }

    @Test func keptOnThePhoneForAWeek() throws {
        let directory = URL.temporaryDirectory.appending(path: "PackagePhotoTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        PackagePhotos(directory: directory).save(photo(1, after: 0), for: "9")
        #expect(PackagePhotos(directory: directory)["9"]?.jpeg == photo(1, after: 0).jpeg)
        #expect(PackagePhotos(directory: directory, now: .now + PackagePhotos.lifetime + 60)["9"] == nil)
        #expect(PackagePhotos(directory: directory)["9"] == nil, "The file is gone")
    }

    @Test(arguments: [(BarcodeLookup.Status.notFound, true), (.found, false), (.unavailable, false)])
    func offersToAddWhatOpenFoodFactsLacks(status: BarcodeLookup.Status, isOffered: Bool) async {
        api.unknown("4337256713443", status, info: status == .found ? ProductInfo(name: "Potatoes") : nil)
        await scan("4337256713443")
        let model = SortingModel(api: api, scanned: session.waitingItems, locations: session.locations)
        await model.load()
        await model.prepare(model.entries[0])
        model.entries[0].details.name = "Waxy potatoes"
        #expect(model.entries[0].contribution?.name == (isOffered ? "Waxy potatoes" : nil))
    }

    @Test func countsNewProductsOnce() async {
        api.addProduct("Tin", code: "1")
        for code in ["9", "8", "9", "1"] { await scan(code) }
        #expect(session.newProducts == 2)
    }
}
