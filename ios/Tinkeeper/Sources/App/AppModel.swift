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
    /// Nil without a server.
    private(set) var syncing: Syncing?

    /// Goes up with every other ``api``. Pages belong to one of them.
    private(set) var apiNumber = 0

    /// The household on this iPhone is being taken to a server. Shown over all pages.
    var connecting: Connecting?
    /// The server that it is on its way to, also while nobody goes on with that.
    var unfinishedServer: URL?

    /// Nil if sessions are not kept, as with launch arguments.
    @ObservationIgnored let store: SessionStore?
    /// Where ``LocalStore`` keeps what belongs to users of servers.
    @ObservationIgnored let stores: URL
    @ObservationIgnored private let transport: any HTTPTransport

    init(
        api: (any TinkeeperAPI)? = nil, server: URL? = nil, store: SessionStore? = nil, local: LocalStore? = nil,
        stores: URL = LocalStore.root, transport: any HTTPTransport = ServerAPI.session
    ) {
        self.server = server
        self.store = store
        self.local = local
        self.stores = stores
        self.transport = transport
        if let api { use(api) }
    }

    func api(for server: URL, token: String, in local: LocalStore) -> LocalAPI {
        LocalAPI(local.household, server: ServerAPI(server: server, token: token, transport: transport))
    }

    func signedIn(with api: any TinkeeperAPI) {
        use(api)
        signInNotice = nil
        suggestedServer = nil
    }

    private func use(_ api: any TinkeeperAPI) {
        self.api = api
        apiNumber += 1
        syncing?.stop()
        syncing = (api as? LocalAPI).flatMap { api in
            api.isAlone ? nil : Syncing(
                api, onNews: { [weak self] in self?.stockChanged() }, onProblem: { [weak self] in self?.report($0) })
        }
    }

    /// Starts a new household on this iPhone, or goes on with the one that is there.
    func startWithoutServer(_ api: LocalAPI = .standard()) async throws {
        _ = try await api.stock()
        local = .withoutServer(in: stores)
        signedIn(with: api)
    }

    /// Deletes the household on this iPhone, which may be the only copy.
    func eraseHousehold(_ api: LocalAPI) async throws {
        try await api.erase()
        local?.remove()
        await Connecting(api, model: self).forget()
        signedOut()
    }

    // MARK: Connecting a household

    /// Takes the household on this iPhone to a server, or goes on with that. Does nothing without such a household.
    func connect(to suggested: URL? = nil) {
        guard let phone = api as? LocalAPI, phone.isAlone else { return }
        if let connecting {
            if let suggested { connecting.suggest(suggested) }
        } else {
            connecting = Connecting(phone, model: self, suggested: suggested)
        }
    }

    /// The server has everything of the household on this iPhone, and nothing here uses that any more.
    func connected(_ login: PendingLogin) {
        let phone = api as? LocalAPI
        // If this does not work, the next launch tries again, and needs the household to know that.
        let isKept = store == nil || (try? store?.finish(login)) != nil
        unfinishedServer = nil
        ReceiptBarcodes().removeAll()
        enter(login.server, with: login.session)
        if isKept { Task { try? await phone?.erase(keepingPictures: true) } }
    }

    // MARK: Signing in and out

    /// Keeps the session, so that the next launch starts signed in.
    func signedIn(to server: URL, with session: Session) throws {
        try store?.save(session, for: server)
        enter(server, with: session)
    }

    private func enter(_ server: URL, with session: Session) {
        self.server = server
        let local = LocalStore.open(server: server, user: session.user.id.uuidString, in: stores)
        if local.isNew { ReceiptBarcodes().removeAll() }
        self.local = local
        signedIn(with: api(for: server, token: session.token, in: local))
    }

    /// `tinkeeper://connect?server=…`. Does nothing while signed in, so that a link cannot get in the way.
    func open(_ link: URL) {
        guard let server = ServerAddress.inLink(link) else { return }
        if api == nil { suggestedServer = server } else { connect(to: server) }
    }

    /// The user is done here. Changes that the server does not have are lost.
    func signOut() async {
        // Otherwise an answer on its way could bring the files back.
        try? await (api as? LocalAPI)?.close()
        await (api as? LocalAPI)?.removePictures()
        local?.remove()
        ReceiptBarcodes().removeAll()
        signedOut()
    }

    /// Whatever is on the phone stays there, for the same user to come back to.
    private func signedOut() {
        if let api = api as? LocalAPI { Task { try? await api.close() } }
        syncing?.stop()
        (api, syncing, local) = (nil, nil, nil)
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
                signedOut()
                signInNotice = String(localized: .signinEnded)
            }
            return nil
        }
        return error.localizedDescription
    }

    func stockChanged() { stockRevision += 1 }

    /// The locations, for pages that need no more than their names.
    func loadLocations(from api: any TinkeeperAPI, _ use: ([Location]) -> Void) async {
        if let stock = try? await api.stock() { use(stock.locations) }
    }

    /// Does nothing without a server.
    func sync() async { await syncing?.sync() }

    /// What to say above a page: what is wrong with itself, or that this phone is behind the server.
    func notice(_ own: PageNotice?) -> PageNotice? { own ?? syncing?.notice }

    /// Debug builds can skip signing in with these launch arguments:
    /// `-examples YES`, `-local YES`, or `-server <url> -token <token>`.
    static func atLaunch() -> AppModel {
        #if DEBUG
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if arguments["examples"] as? String == "YES" { return AppModel(api: ExampleAPI()) }
        if arguments["local"] as? String == "YES" { return AppModel(api: LocalAPI.standard(), local: .withoutServer()) }
        if let server = (arguments["server"] as? String).flatMap({ URL(string: $0) }),
           let token = arguments["token"] as? String {
            let local = LocalStore.open(server: server, user: token)
            let api = LocalAPI(local.household, server: ServerAPI(server: server, token: token))
            return AppModel(api: api, server: server, local: local)
        }
        #endif
        return restored(from: SessionStore())
    }

    static func restored(
        from store: SessionStore, household: URL = HouseholdFile.standard, stores: URL = LocalStore.root,
        transport: any HTTPTransport = ServerAPI.session, now: Date = .now
    ) -> AppModel {
        let connection = LocalAPI.connection(at: household)
        var login = store.server.flatMap { server in
            (try? store.session(for: server)).map { PendingLogin(server: server, session: $0) }
        }
        if let connection, connection.isFinished {
            // Only the end is missing, see `connected`.
            do {
                if let pending = try store.pendingLogin(), pending.server == connection.server {
                    login = pending
                    try store.finish(pending)
                } else {
                    // On another iPhone, from a backup
                    store.remember(connection.server)
                }
                try FileManager.default.removeItem(at: household.deletingLastPathComponent())
            } catch {}
        }
        let model = AppModel(store: store, stores: stores, transport: transport)
        if let login, login.session.expiresAt > now {
            model.enter(login.server, with: login.session)
        } else if connection?.isFinished != true, LocalAPI.exists(at: household) {
            model.local = .withoutServer(in: stores)
            model.use(LocalAPI.standard(household))
            model.unfinishedServer = connection?.server
        }
        return model
    }
}
