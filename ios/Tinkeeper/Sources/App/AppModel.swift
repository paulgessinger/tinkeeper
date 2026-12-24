import Foundation
import Observation

@Observable
final class AppModel {
    /// Nil while signed out.
    private(set) var api: (any TinkeeperAPI)?
    /// Nil when running on examples.
    private(set) var server: URL?
    /// Changes whenever the stock may have changed. Pages load again when it does.
    private(set) var stockRevision = 0
    /// Why the user has to sign in again, if it was not their own choice.
    private(set) var signInNotice: String?

    /// From a link of the server's page for new members. Only filled in, never signed in to by itself.
    private(set) var suggestedServer: URL?

    /// Nil if nothing is kept on the phone, as with examples.
    private(set) var local: LocalStore?
    /// Of what the server says. Without a server there is nothing to copy.
    var copy: OfflineCopy? { api is LocalAPI ? nil : local?.copy }
    /// Scans kept on the phone because they could not be sent.
    private(set) var unsentScans = 0
    @ObservationIgnored private var isOffline = false
    @ObservationIgnored private var refresh: Task<Void, Never>?

    /// Nil if sessions are not kept, as with launch arguments.
    @ObservationIgnored private let store: SessionStore?

    init(api: (any TinkeeperAPI)? = nil, server: URL? = nil, store: SessionStore? = nil, local: LocalStore? = nil) {
        self.api = api
        self.server = server
        self.store = store
        self.local = local
        countScans()
    }

    func signedIn(with api: any TinkeeperAPI) {
        self.api = api
        signInNotice = nil
        suggestedServer = nil
    }

    /// Starts a new household on this iPhone, or goes on with the one that is there.
    func startWithoutServer(_ api: LocalAPI = .standard()) async throws {
        _ = try await api.stock()
        local = .withoutServer()
        countScans()
        signedIn(with: api)
    }

    /// Deletes the household on this iPhone, which may be the only copy.
    func eraseHousehold(_ api: LocalAPI) async throws {
        try await api.erase()
        signedOut()
    }

    /// Keeps the session, so that the next launch starts signed in.
    func signedIn(to server: URL, with session: Session) throws {
        try store?.save(session, for: server)
        self.server = server
        local = .open(server: server, user: session.user.id.uuidString)
        countScans()
        signedIn(with: ServerAPI(server: server, token: session.token))
    }

    /// `tinkeeper://connect?server=…`. Does nothing while signed in, so that a link cannot get in the way.
    func open(_ link: URL) {
        guard api == nil, let server = ServerAddress.inLink(link) else { return }
        suggestedServer = server
    }

    /// `keepsScans` if the same user is likely to come back.
    func signedOut(keepsScans: Bool = false) {
        api = nil
        refresh?.cancel()
        refresh = nil
        if !keepsScans { local?.remove() }
        local = nil
        countScans()
        guard let server else { return }
        self.server = nil
        // Without it the app would start with a session that no longer works, which the
        // server then refuses. That is harmless, so there is nothing to tell the user.
        try? store?.removeSession(for: server)
    }

    /// The one place to take errors from the server to. Returns to sign-in if the session has
    /// ended. Otherwise returns what to tell the user, or nil if there is nothing to tell.
    @discardableResult
    func report(_ error: any Error) -> String? {
        if error is CancellationError { return nil }
        if error as? APIError == .signedOut {
            if api != nil {
                signedOut(keepsScans: true)
                signInNotice = String(localized: .signinEnded)
            }
            return nil
        }
        if (error as? APIError)?.isUnreachable == true { isOffline = true }
        return error.localizedDescription
    }

    func stockChanged() {
        stockRevision += 1
        countScans()
    }

    /// For pages that need no more than the names of the places. First those saved on the phone, if there are any.
    func loadLocations(from api: any TinkeeperAPI, _ use: ([Location]) -> Void) async {
        if let stock = await copy?.stock?.value { use(stock.locations) }
        if let stock = try? await api.stock() { use(stock.locations) }
    }

    // MARK: Without a connection

    func reachedServer() {
        isOffline = false
    }

    /// The network is another one, or the app was opened again. Pages that could not be loaded try again.
    func connectionMayBeBack() {
        if isOffline { stockChanged() }
    }

    /// Saves everything that can be shown without a connection. Only loads what has changed.
    func refreshCopy() {
        guard let api, let copy, refresh == nil else { return }
        refresh = Task {
            // Tried again after the next change. Pages say themselves if there is a problem.
            try? await copy.refresh(from: api)
            if !Task.isCancelled { refresh = nil }
        }
    }

    private func countScans() {
        unsentScans = local?.scans.load().count ?? 0
    }

    /// Debug builds can skip signing in with these launch arguments:
    /// `-examples YES`, `-local YES`, or `-server <url> -token <token>`.
    static func atLaunch() -> AppModel {
        #if DEBUG
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if arguments["examples"] as? String == "YES" { return AppModel(api: ExampleAPI()) }
        if arguments["local"] as? String == "YES" { return AppModel(api: LocalAPI.standard(), local: .withoutServer()) }
        if let server = (arguments["server"] as? String).flatMap({ URL(string: $0) }),
           let token = arguments["token"] as? String {
            return AppModel(
                api: ServerAPI(server: server, token: token), server: server, local: .open(server: server, user: token))
        }
        #endif
        return restored(from: SessionStore())
    }

    static func restored(
        from store: SessionStore, household: URL = HouseholdFile.standard, now: Date = .now
    ) -> AppModel {
        guard let server = store.server, let session = try? store.session(for: server), session.expiresAt > now else {
            guard LocalAPI.exists(at: household) else { return AppModel(store: store) }
            return AppModel(api: LocalAPI.standard(household), store: store, local: .withoutServer())
        }
        return AppModel(
            api: ServerAPI(server: server, token: session.token), server: server, store: store,
            local: .open(server: server, user: session.user.id.uuidString))
    }
}
