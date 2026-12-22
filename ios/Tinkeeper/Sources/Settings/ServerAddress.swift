import Foundation

/// Turns what somebody types into the address of a server.
nonisolated enum ServerAddress {
    enum Problem: LocalizedError, Equatable {
        case invalid, insecure

        var errorDescription: String? {
            switch self {
            case .invalid: "This is not a server address. Enter something like tinkeeper.example.org."
            case .insecure: "http is only possible for servers on your own network. Use https for this one."
            }
        }
    }

    /// Only scheme, host and port are kept, so that a pasted page address works too.
    static func parse(_ text: String) throws(Problem) -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed.contains("://") ? trimmed : "https://" + trimmed),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = parts.host?.lowercased(), isPlausible(host), parts.port.map({ 1...65535 ~= $0 }) ?? true
        else { throw .invalid }
        guard scheme == "https" || isLocal(host) else { throw .insecure }

        var clean = URLComponents()
        clean.scheme = scheme
        clean.host = host
        if parts.port != (scheme == "https" ? 443 : 80) { clean.port = parts.port }
        guard let url = clean.url else { throw .invalid }
        return url
    }

    /// The address in `tinkeeper://connect?server=…`, if it is one that could also be typed.
    static func inLink(_ link: URL) -> URL? {
        guard link.scheme?.lowercased() == LoginAttempt.callbackScheme, link.host() == "connect" else { return nil }
        let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let servers = items.filter { $0.name == "server" }
        guard servers.count == 1, let text = servers[0].value else { return nil }
        return try? parse(text)
    }

    /// Without the scheme when it is https, which is what people expect.
    static func display(_ url: URL) -> String {
        let text = url.absoluteString
        return url.scheme == "https" ? String(text.dropFirst("https://".count)) : text
    }

    /// Names without a dot, `.local`, and addresses that are never routed on the internet.
    /// 100.64.0.0/10 is included because Tailscale uses it, and encrypts by itself.
    static func isLocal(_ host: String) -> Bool {
        if host.contains(":") {
            let address = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return address == "::1" || address.contains(/^(fe[89ab][0-9a-f]|f[cd][0-9a-f]{2}):/)
        }
        if let ip = ipv4(host) {
            return switch (ip[0], ip[1]) {
            case (10, _), (127, _), (192, 168), (169, 254), (172, 16...31), (100, 64...127): true
            default: false
            }
        }
        return !host.contains(".") || host.hasSuffix(".local")
    }

    private static func isPlausible(_ host: String) -> Bool {
        if host.contains(":") { return true }
        // Digits and dots only must be a real address: "10.0.1" is a typing mistake.
        if host.allSatisfy({ $0.isNumber || $0 == "." }) { return ipv4(host) != nil }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.contains(/[\s%_@]/)
        }
    }

    private static func ipv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 4 else { return nil }
        let numbers = parts.compactMap(\.self).filter { 0...255 ~= $0 }
        return numbers.count == 4 ? numbers : nil
    }
}
