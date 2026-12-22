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

    /// Nil if sessions are not kept, as with launch arguments.
    @ObservationIgnored private let store: SessionStore?

    init(api: (any TinkeeperAPI)? = nil, server: URL? = nil, store: SessionStore? = nil) {
        self.api = api
        self.server = server
        self.store = store
    }

    func signedIn(with api: any TinkeeperAPI) {
        self.api = api
        signInNotice = nil
        suggestedServer = nil
    }

    /// Keeps the session, so that the next launch starts signed in.
    func signedIn(to server: URL, with session: Session) throws {
        try store?.save(session, for: server)
        self.server = server
        signedIn(with: ServerAPI(server: server, token: session.token))
    }

    /// `tinkeeper://connect?server=…`. Does nothing while signed in, so that a link cannot get in the way.
    func open(_ link: URL) {
        guard api == nil, let server = ServerAddress.inLink(link) else { return }
        suggestedServer = server
    }

    func signedOut() {
        api = nil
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
                signInNotice = "Your session has ended. Please sign in again."
            }
            return nil
        }
        return error.localizedDescription
    }

    func stockChanged() {
        stockRevision += 1
    }

    /// Debug builds can skip signing in with these launch arguments:
    /// `-examples YES`, or `-server <url> -token <token>`.
    static func atLaunch() -> AppModel {
        #if DEBUG
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if arguments["examples"] as? String == "YES" { return AppModel(api: ExampleAPI()) }
        if let server = (arguments["server"] as? String).flatMap({ URL(string: $0) }),
           let token = arguments["token"] as? String {
            return AppModel(api: ServerAPI(server: server, token: token), server: server)
        }
        #endif
        return restored(from: SessionStore())
    }

    static func restored(from store: SessionStore, now: Date = .now) -> AppModel {
        guard let server = store.server, let session = try? store.session(for: server),
              session.expiresAt > now else { return AppModel(store: store) }
        return AppModel(api: ServerAPI(server: server, token: session.token), server: server, store: store)
    }
}
