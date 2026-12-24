import Foundation

// What `POST /api/v1/sync` takes and returns, see "Syncing" in `api/README.md`.

/// The place of a phone in what the server has to say. Only sent back, so it is kept as it came.
nonisolated struct SyncPosition: Equatable {
    /// The JSON of the server
    let text: String
    /// The number of the household
    let change: Int64
    /// More is to come, and the rows so far do not fit together.
    let hasMore: Bool

    init(_ text: String) throws {
        struct Content: Decodable {
            struct Place: Decodable {}
            let change: Int64
            let after: Place?
        }
        let content = try JSONDecoder.tinkeeper.decode(Content.self, from: Data(text.utf8))
        (self.text, change, hasMore) = (text, content.change, content.after != nil)
    }
}

nonisolated struct SyncAnswer {
    struct Refusal: Codable, Equatable {
        let code: String
        let message: String
    }

    struct Result: Decodable, Equatable {
        /// Of the command
        let id: UUID
        let refusal: Refusal?
    }

    private struct Rest: Decodable {
        let results: [Result]
        let needsUpdate: Bool
        let startsOver: Bool
        let userId: UUID
        let deviceId: UUID
    }

    let results: [Result]
    /// The first command without a result is from a newer app than the server knows.
    let needsUpdate: Bool
    /// The rows start from the beginning, so all others go.
    let startsOver: Bool
    /// One text for each. Only the rules know what is in them.
    let rows: [String]
    let position: SyncPosition
    /// Whoever is signed in
    let userId: UUID
    /// What events of this phone have.
    let deviceId: UUID

    init(_ data: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["rows"] as? [Any], let position = object["position"] as? [String: Any]
        else { throw CocoaError(.coderReadCorrupt) }
        func text(_ value: Any) throws -> String {
            try String(decoding: JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }
        let rest = try JSONDecoder.tinkeeper.decode(Rest.self, from: data)
        (results, needsUpdate, startsOver) = (rest.results, rest.needsUpdate, rest.startsOver)
        (userId, deviceId) = (rest.userId, rest.deviceId)
        self.rows = try rows.map(text)
        self.position = try SyncPosition(text(position))
    }

    /// The commands are JSON already.
    static func request(position: SyncPosition?, commands: [String]) -> Data {
        Data(#"{"position":\#(position?.text ?? "null"),"commands":[\#(commands.joined(separator: ","))]}"#.utf8)
    }
}

/// Why nothing is synced, apart from what every request can run into.
nonisolated enum SyncError: LocalizedError, Equatable {
    /// The server does not know how to sync.
    case serverTooOld
    /// It does not know a change that this app has made. Nothing is lost.
    case needsUpdate
    /// The last request of this phone still runs there.
    case busy(seconds: Int)

    var errorDescription: String? {
        switch self {
        case .serverTooOld: String(localized: .syncServerTooOld)
        case .needsUpdate: String(localized: .syncNeedsUpdate)
        case .busy: String(localized: .syncBusy)
        }
    }
}
