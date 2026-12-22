import CryptoKit
import Foundation

/// Proof that the app which redeems the code is the one that asked for it (RFC 7636).
nonisolated enum PKCE {
    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// 256 random bits, 43 characters. SymmetricKey takes them from the system's secure source.
    static func random() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { base64URL(Data($0)) }
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// One attempt to sign in, see "Signing in" in `api/README.md`.
nonisolated struct LoginAttempt {
    enum Problem: LocalizedError, Equatable {
        case wrongAnswer

        var errorDescription: String? { "The server's answer does not belong to this sign-in. Please try again." }
    }

    static let callbackScheme = "tinkeeper"

    let server: URL
    let state: String
    let verifier: String

    init(server: URL, state: String = PKCE.random(), verifier: String = PKCE.random()) {
        self.server = server
        self.state = state
        self.verifier = verifier
    }

    var url: URL {
        server.appending(path: "login").appending(queryItems: [
            URLQueryItem(name: "client", value: "app"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: PKCE.challenge(for: verifier)),
        ])
    }

    /// What to exchange for a session, after `tinkeeper://login?code=…&state=…` was opened.
    func exchange(for callback: URL) throws(Problem) -> LoginExchange {
        let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false)
        func value(_ name: String) -> String? {
            let items = parts?.queryItems?.filter { $0.name == name } ?? []
            return items.count == 1 ? items[0].value : nil
        }
        guard callback.scheme == Self.callbackScheme, callback.host() == "login",
              value("state") == state, let code = value("code"), !code.isEmpty
        else { throw .wrongAnswer }
        return LoginExchange(code: code, codeVerifier: verifier)
    }
}
