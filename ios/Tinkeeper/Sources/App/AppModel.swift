import Foundation
import Observation

@Observable
final class AppModel {
    /// Nil while signed out.
    private(set) var api: (any TinkeeperAPI)?

    init(api: (any TinkeeperAPI)? = nil) {
        self.api = api
    }

    func signedIn(with api: any TinkeeperAPI) {
        self.api = api
    }

    func signedOut() {
        api = nil
    }

    /// Debug builds can skip signing in with these launch arguments:
    /// `-examples YES`, or `-server <url> -token <token>`.
    static func atLaunch() -> AppModel {
        #if DEBUG
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if arguments["examples"] as? String == "YES" { return AppModel(api: ExampleAPI()) }
        if let server = (arguments["server"] as? String).flatMap({ URL(string: $0) }),
           let token = arguments["token"] as? String {
            return AppModel(api: ServerAPI(server: server, token: token))
        }
        #endif
        return AppModel()
    }
}
