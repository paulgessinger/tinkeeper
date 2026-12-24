import Foundation
import Testing
@testable import Tinkeeper

@Suite struct ServerAddressTests {
    @Test(arguments: [
        ("tinkeeper.example.org", "https://tinkeeper.example.org"),
        ("  Tinkeeper.Example.org/ ", "https://tinkeeper.example.org"),
        ("https://food.example.org:8443/login?x=1", "https://food.example.org:8443"),
        ("https://food.example.org:443", "https://food.example.org"),
        ("https://me:secret@food.example.org", "https://food.example.org"),
        ("localhost:8377", "https://localhost:8377"),
        ("http://localhost:8377", "http://localhost:8377"),
        ("http://nas.local", "http://nas.local"),
        ("http://nas", "http://nas"),
        ("http://192.168.1.5:8377", "http://192.168.1.5:8377"),
        ("http://100.101.102.103", "http://100.101.102.103"),
        ("http://[fd7a:115c::1]:8377", "http://[fd7a:115c::1]:8377"),
    ])
    func accepts(text: String, url: String) throws {
        #expect(try ServerAddress.parse(text).absoluteString == url)
    }

    @Test(arguments: ["http://example.org", "http://172.32.0.1", "http://8.8.8.8", "http://100.128.0.1",
                      "http://local.example.org", "http://10.example.org", "http://[2001:db8::1]"])
    func refusesPlainHTTPOutside(text: String) {
        #expect(throws: ServerAddress.Problem.insecure) { try ServerAddress.parse(text) }
    }

    @Test(arguments: ["", "   ", "ftp://example.org", "https://", "two words", "a..b", "10.0.1", "example.org:99999"])
    func refusesNonsense(text: String) {
        #expect(throws: ServerAddress.Problem.invalid) { try ServerAddress.parse(text) }
    }

    @Test func display() throws {
        #expect(ServerAddress.display(try ServerAddress.parse("example.org")) == "example.org")
        #expect(ServerAddress.display(try ServerAddress.parse("http://nas")) == "http://nas")
    }

    @Test(arguments: [
        ("tinkeeper://connect?server=https%3A%2F%2Ffood.example.org", "https://food.example.org"),
        ("tinkeeper://connect?server=https://food.example.org:8443/", "https://food.example.org:8443"),
        ("tinkeeper://connect?server=http%3A%2F%2Ffood.example.org", nil),
        ("tinkeeper://connect?server=", nil),
        ("tinkeeper://connect", nil),
        ("tinkeeper://connect?server=a.example.org&server=b.example.org", nil),
        ("tinkeeper://login?server=food.example.org", nil),
        ("https://connect?server=food.example.org", nil),
    ])
    func link(link: String, server: String?) throws {
        #expect(ServerAddress.inLink(try #require(URL(string: link)))?.absoluteString == server)
    }
}

@Suite struct LoginAttemptTests {
    let server = URL(string: "https://example.org")!

    /// RFC 7636, appendix B.
    @Test func challenge() {
        #expect(
            PKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
                == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func randomValues() {
        let values = Set((0..<100).map { _ in PKCE.random() })
        #expect(values.count == 100)
        #expect(values.allSatisfy { $0.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil })
    }

    @Test func loginPage() {
        let attempt = LoginAttempt(
            server: server, state: "s", verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        #expect(
            attempt.url.absoluteString
                == "https://example.org/login?client=app&state=s"
                + "&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func callback() throws {
        let attempt = LoginAttempt(server: server, state: "s", verifier: "v")
        let url = try #require(URL(string: "tinkeeper://login?code=c%2B1&state=s"))
        #expect(try attempt.exchange(for: url) == LoginExchange(code: "c+1", codeVerifier: "v"))
    }

    @Test(arguments: [
        "tinkeeper://login?code=c&state=other", "tinkeeper://login?code=c", "tinkeeper://login?state=s",
        "tinkeeper://login?code=&state=s", "tinkeeper://other?code=c&state=s", "https://login?code=c&state=s",
        "tinkeeper://login?code=c&state=s&state=other",
    ])
    func refusesOtherAnswers(text: String) throws {
        let attempt = LoginAttempt(server: server, state: "s", verifier: "v")
        let url = try #require(URL(string: text))
        #expect(throws: LoginAttempt.Problem.wrongAnswer) { try attempt.exchange(for: url) }
    }
}

@MainActor final class MemorySecrets: SecretStore {
    var items: [String: Data] = [:]
    /// Nothing can be written for these.
    var broken: Set<String> = []
    func read(_ account: String) throws -> Data? { items[account] }
    func write(_ data: Data, for account: String) throws {
        guard !broken.contains(account) else { throw KeychainError(status: -1) }
        items[account] = data
    }
    func delete(_ account: String) throws { items[account] = nil }
}

/// Some of them use the folder of the app, which has one user at a time.
@MainActor @Suite(.serialized) struct SessionTests {
    let server = URL(string: "https://example.org")!

    private func store() throws -> (SessionStore, MemorySecrets) {
        let name = "SessionTests.\(UUID())"
        let secrets = MemorySecrets()
        return (SessionStore(keychain: secrets, defaults: try #require(UserDefaults(suiteName: name))), secrets)
    }

    private func session(expires: Date) throws -> Session {
        let example: Session = try ExampleAPI.load("session")
        return Session(token: example.token, expiresAt: expires, user: example.user)
    }

    @Test func connectLink() throws {
        let link = try #require(URL(string: "tinkeeper://connect?server=https://food.example.org"))
        let model = AppModel()
        model.open(link)
        #expect(model.suggestedServer?.absoluteString == "https://food.example.org")
        #expect(model.api == nil)

        model.signedIn(with: ExampleAPI())
        #expect(model.suggestedServer == nil)
        model.open(link)
        #expect(model.suggestedServer == nil)
    }

    @Test func survivesALaunch() throws {
        let (store, _) = try store()
        let model = AppModel(store: store)
        try model.signedIn(to: server, with: session(expires: .now + 1000))
        let next = AppModel.restored(from: store, household: household)
        #expect(next.api != nil)
        #expect(next.server == server)
        #expect((next.api as? LocalAPI)?.isAlone == false)
        #expect(next.syncing != nil)
    }

    /// Changes that were not sent stay for signing in again, but not after signing out.
    @Test func whatIsKeptAfterASession() async throws {
        let (store, _) = try store()
        let receipt = UUID(), found = FoundProduct(code: "1", info: ProductInfo())
        let model = AppModel(store: store)
        try model.signedIn(to: server, with: session(expires: .now + 1000))
        let file = try #require(model.local?.household)
        _ = try HouseholdFile(file)
        ReceiptBarcodes().save([receipt: found], for: receipt)
        model.report(APIError.signedOut)
        #expect(FileManager.default.fileExists(atPath: file.path))

        try model.signedIn(to: server, with: session(expires: .now + 1000))
        #expect(!ReceiptBarcodes().load(receipt).isEmpty)
        await model.signOut()
        #expect(model.api == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(ReceiptBarcodes().load(receipt).isEmpty)
    }

    private let household = URL.temporaryDirectory.appending(path: "SessionTests-\(UUID())/household.sqlite")

    @Test func expiredSessionIsNotUsed() throws {
        let (store, _) = try store()
        try store.save(session(expires: .now - 1), for: server)
        #expect(AppModel.restored(from: store, household: household).api == nil)
    }

    @Test func startsWithoutAServer() async throws {
        let (store, _) = try store()
        let model = AppModel(store: store)
        try await model.startWithoutServer(.standard(household))
        #expect(model.api is LocalAPI)
        #expect(model.syncing == nil)

        let next = AppModel.restored(from: store, household: household)
        let api = try #require(next.api as? LocalAPI)
        #expect(try await api.stock().locations.map(\.name) == ["Cellar", "Freezer", "Fridge", "Pantry"])
        #expect(next.server == nil)

        try await next.eraseHousehold(api)
        #expect(next.api == nil)
        #expect(AppModel.restored(from: store, household: household).api == nil)
    }

    @Test func aProblemWithStartingIsShown() async throws {
        let model = AppModel()
        await #expect(throws: (any Error).self) {
            try await model.startWithoutServer(.standard(URL(filePath: "/nowhere/household.sqlite")))
        }
        #expect(model.api == nil)
    }

    @Test func signingOutForgetsTheSessionButNotTheServer() throws {
        let (store, secrets) = try store()
        let model = AppModel(store: store)
        try model.signedIn(to: server, with: session(expires: .now + 1000))
        #expect(model.report(APIError.signedOut) == nil)
        #expect(model.api == nil)
        #expect(model.signInNotice != nil)
        #expect(secrets.items.isEmpty)
        #expect(store.server == server)
    }

    @Test func otherErrorsAreForTheUser() {
        let model = AppModel(api: ExampleAPI())
        #expect(model.report(APIError.rejected(code: "x", message: "Too bad")) == "This was refused: Too bad")
        #expect(model.report(CancellationError()) == nil)
        #expect(model.api != nil)
    }

    @Test func keychain() throws {
        let keychain = Keychain(service: "Tinkeeper.Tests.\(UUID())")
        #expect(try keychain.read("a") == nil)
        try keychain.write(Data("one".utf8), for: "a")
        try keychain.write(Data("two".utf8), for: "a")
        #expect(try keychain.read("a") == Data("two".utf8))
        try keychain.delete("a")
        #expect(try keychain.read("a") == nil)
    }
}
