import Foundation
@testable import Tinkeeper
import TinkeeperRules

/// A server with one household that syncs with the real rules, and can be made to fail. It is stricter than the real
/// one: what is late is always refused. ``RealServerTests`` use that one.
actor SyncServer: HTTPTransport {
    enum Failure {
        /// Did not arrive.
        case lost
        /// Was done, but the answer did not come back.
        case answerLost
        case status(Int, headers: [String: String] = [:], code: String? = nil)
        /// Only this many of the commands are done in time.
        case slow(done: Int)
        /// Somebody else is faster.
        case overtaken(by: CommandContent, answerIsLost: Bool = false)
        /// Says that it has done everything, but leaves out the last command.
        case forgetful
        /// Does not understand the command after this many.
        case tooOld(done: Int)
    }

    nonisolated let userId = UUID(), pantry = UUID(), cellar = UUID()
    private var home: Household
    private var log: [(change: Int64, row: String)] = []
    private var results: [String: [String: Any]] = [:]
    private var contents: [String: NSDictionary] = [:]
    /// Changes with a backup.
    private var database = UUID().uuidString
    private var phones: [String: UUID] = [:]
    private var backup: (Household, [(change: Int64, row: String)], [String: [String: Any]])?

    /// Taken in order, one for each request to sync.
    var failures: [Failure?] = []
    var lookups: [String: (Int, String)] = [:]
    var rowsInOnePart = 1000
    /// More than that are too slow.
    var commandsAtOnce = 100
    /// Nothing arrives.
    var isUnreachable = false
    private(set) var requests: [(path: String, commands: Int, hasPosition: Bool)] = []
    private var isHeld = false
    private var held: [CheckedContinuation<Void, Never>] = []

    init() {
        home = try! Household(rows: [], change: 0)
        let rows: [[String: Any]] = [
            ["table": "user", "row": ["id": userId.uuidString.lowercased(), "name": "Demo"]],
            ["table": "location", "row": ["id": pantry.uuidString.lowercased(), "name": "Pantry"]],
            ["table": "location", "row": ["id": cellar.uuidString.lowercased(), "name": "Cellar"]],
        ]
        log = rows.map { (1, Self.text($0)) }
        home = try! home.after(rows: log.map(\.row), change: 1)
    }

    /// Another phone of the same user, with the same or another database.
    nonisolated func phone(
        _ token: String = "phone", at url: URL = SyncServer.newFile, version: String = "1",
        now: @escaping @Sendable () -> Date = { .now }
    ) -> LocalAPI {
        let api = ServerAPI(server: Self.url, token: token, transport: self)
        return LocalAPI(url, server: api, appVersion: version, now: now)
    }

    static nonisolated let url = URL(string: "https://example.org")!
    static nonisolated var newFile: URL { .temporaryDirectory.appending(path: "SyncTests-\(UUID())/household.sqlite") }

    // MARK: Setting up

    func fail(_ failures: Failure?...) { self.failures = failures }
    func fail(_ failures: [Failure?]) { self.failures = failures }
    func setCommandsAtOnce(_ count: Int) { commandsAtOnce = count }
    func setUnreachable(_ isUnreachable: Bool) { self.isUnreachable = isUnreachable }
    func setRowsInOnePart(_ count: Int) { rowsInOnePart = count }
    func backUp() { backup = (home, log, results) }
    /// Without one, everything is as before.
    func restoreBackup() {
        if let backup { (home, log, results) = backup }
        database = UUID().uuidString
    }
    func answer(_ code: String, _ json: String) { lookups[code] = (200, json) }

    func hold() { isHeld = true }
    func release() {
        isHeld = false
        held.forEach { $0.resume() }
        held = []
    }

    /// What somebody else does.
    func make(_ content: CommandContent) throws {
        let command = Command(id: UUID(), madeAt: .now, content: content)
        try apply(String(decoding: JSONEncoder.tinkeeper.encode(command), as: UTF8.self))
    }

    func count() throws -> Int {
        let stock = try JSONDecoder.tinkeeper.decode(Stock.self, from: Data(home.stock(today: "2026-12-24").utf8))
        return stock.parents.reduce(0) { $0 + $1.count }
    }

    var syncs: Int { requests.count { $0.path.hasSuffix("sync") } }

    // MARK: Answering

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let path = request.url!.path()
        let body = try request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        requests.append((path, (body?["commands"] as? [Any])?.count ?? 0, body?["position"] is [String: Any]))
        if isHeld { await withCheckedContinuation { held.append($0) } }
        guard !isUnreachable else { throw URLError(.notConnectedToInternet) }
        func respond(_ status: Int, _ data: Data, _ headers: [String: String] = [:]) -> (Data, URLResponse) {
            (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
        }
        if let code = path.wholeMatch(of: /.*\/barcodes\/(\d+)/)?.1 {
            let (status, json) = lookups[String(code)] ?? (404, "{}")
            return respond(status, Data(json.utf8))
        }
        guard path.hasSuffix("/sync"), let body else { return respond(404, Data()) }
        guard request.httpBody!.count <= 32 * 1024 else { return respond(413, Data()) }
        let failure = failures.isEmpty ? nil : failures.removeFirst()
        switch failure {
        case .lost: throw URLError(.networkConnectionLost)
        case let .status(status, headers, code):
            let error = code.map { ["error": ["code": $0, "message": "No"]] } ?? [:]
            return try respond(status, JSONSerialization.data(withJSONObject: error), headers)
        default: break
        }
        let token = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let answer = try sync(body, phone: phones[token, default: UUID()], failure)
        switch failure {
        case .answerLost, .overtaken(_, answerIsLost: true): throw URLError(.networkConnectionLost)
        default: break
        }
        return try respond(200, JSONSerialization.data(withJSONObject: answer))
    }

    private func sync(_ body: [String: Any], phone: UUID, _ failure: Failure?) throws -> [String: Any] {
        var commands = body["commands"] as! [[String: Any]], needsUpdate = false
        commands = Array(commands.prefix(commandsAtOnce))
        switch failure {
        case let .slow(done): commands = Array(commands.prefix(done))
        case let .tooOld(done):
            needsUpdate = commands.count > done
            commands = Array(commands.prefix(done))
        case let .overtaken(content, _): try make(content)
        default: break
        }
        let results = try commands.enumerated().map { index, command -> [String: Any] in
            let id = command["id"] as! String, content = command["content"] as! NSDictionary
            if let known = self.results[id] {
                if contents[id] == content { return known }
                return ["id": id, "refusal": ["code": "id_reused", "message": "This id was used for something else"]]
            }
            contents[id] = content
            var result: [String: Any] = ["id": id, "refusal": NSNull()]
            if case .forgetful = failure, index == commands.count - 1 { return result }
            do {
                try apply(Self.text(command))
            } catch let RulesError.Refused(_, code, message) {
                result["refusal"] = ["code": code, "message": message]
            }
            self.results[id] = result
            return result
        }

        let position = body["position"] as? [String: Any]
        let startsOver = position?["id"] as? String != database
        let start = startsOver ? 0 : (position?["after"] as? [String: Int])?["index"] ?? position?["index"] as! Int
        let rows = log[start...].prefix(rowsInOnePart)
        let isLast = rows.endIndex == log.count
        return [
            "results": results, "needs_update": needsUpdate, "starts_over": startsOver,
            "rows": try rows.map { try JSONSerialization.jsonObject(with: Data($0.row.utf8)) },
            "position": [
                "change": home.change(), "id": database, "index": rows.endIndex,
                "after": isLast ? NSNull() : ["index": rows.endIndex],
            ] as [String: Any],
            "user_id": userId.uuidString, "device_id": phone.uuidString,
        ]
    }

    private func apply(_ command: String) throws {
        let applied = try home.apply(
            commands: [command], known: [], userId: userId, now: Date.now.formatted(.iso8601))
        home = applied.household
        log += applied.rows.map { (home.change(), $0) }
    }

    private static func text(_ json: Any) -> String {
        try! String(decoding: JSONSerialization.data(withJSONObject: json), as: UTF8.self)
    }
}
