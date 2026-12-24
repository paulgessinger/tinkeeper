import Foundation
import Testing
@testable import Tinkeeper

@Suite struct LocalStoreTests {
    private let root = URL.temporaryDirectory.appending(path: "LocalStoreTests-\(UUID())")
    private let server = URL(string: "https://example.org")!

    @Test func anotherUserDoesNotGetIt() throws {
        let first = LocalStore.open(server: server, user: "a", in: root)
        #expect(first.isNew)
        try Data("household".utf8).write(to: first.household)
        let again = LocalStore.open(server: server, user: "a", in: root)
        #expect(!again.isNew)
        #expect(again.household == first.household)
        #expect(FileManager.default.fileExists(atPath: again.household.path))
        #expect(LocalStore.open(server: server, user: "b", in: root).isNew)
        #expect(LocalStore.open(server: server, user: "a", in: root).isNew)
    }

    @Test func staysWhileTheAppIsUsedWithoutAServer() {
        _ = LocalStore.open(server: server, user: "a", in: root)
        _ = LocalStore.withoutServer(in: root)
        #expect(!LocalStore.open(server: server, user: "a", in: root).isNew)
    }

    @Test func removing() {
        let store = LocalStore.open(server: server, user: "a", in: root)
        store.remove()
        #expect(LocalStore.open(server: server, user: "a", in: root).isNew)
    }
}

@MainActor @Suite struct PageLoaderTests {
    private let model = AppModel(api: FakeAPI())
    private let page = PageLoader<String>()

    @Test func keepsWhatItHas() async {
        await page.load(model) { throw StorageError(reason: "full") }
        #expect(page.value == nil)
        #expect(page.problem != nil)
        #expect(page.notice == nil, "The page says it instead of its content")
        await page.load(model) { "A" }
        #expect((page.value, page.problem) == ("A", nil))
        await page.load(model) { throw StorageError(reason: "full") }
        #expect(page.value == "A")
        #expect(page.notice != nil)
    }

    @Test func nothingIsLeftOfWhatIsGone() async {
        await page.load(model) { "A" }
        await page.load(model) { throw APIError.rejected(code: "not_found", message: "") }
        #expect(page.value == nil)
        #expect(page.problem != nil)
    }
}
