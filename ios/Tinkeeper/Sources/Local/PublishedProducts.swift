import Foundation

/// Which files there are for a country. This is the manifest of the registry, see `api/products.md`.
nonisolated struct PublishedProducts: Decodable {
    struct File: Equatable {
        /// Such as `sha256:…`
        let digest: String
        let size: Int
        /// Nil for the base, which has all products. The others have what has changed since that version.
        let from: Int?
        let to: Int
    }

    struct Damaged: Error {}

    private struct Layer: Decodable {
        let mediaType: String
        let digest: String
        let size: Int
        let annotations: [String: String]?
    }

    private enum CodingKeys: String, CodingKey { case layers, annotations }

    /// Files of other kinds are for later versions of the app.
    private static let products = "application/vnd.tinkeeper.products.v1.jsonl+xz"
    private static let key = "io.github.paulgessinger.tinkeeper."

    let base: File
    /// The oldest first. Each begins where the one before ends.
    let steps: [File]
    /// They have all changes of Open Food Facts up to then.
    let coveredUntil: Date

    init(from decoder: any Decoder) throws {
        let content = try decoder.container(keyedBy: CodingKeys.self)
        let files = try content.decode([Layer].self, forKey: .layers).filter { $0.mediaType == Self.products }.map {
            guard let to = $0.annotations?[Self.key + "to"].flatMap(Int.init) else { throw Damaged() }
            let from = $0.annotations?[Self.key + "from"].flatMap(Int.init)
            return File(digest: $0.digest, size: $0.size, from: from, to: to)
        }
        let bases = files.filter { $0.from == nil }
        let covered = try content.decode([String: String].self, forKey: .annotations)[Self.key + "covered"]
        guard bases.count == 1, let covered = covered.flatMap(TimeInterval.init) else { throw Damaged() }
        base = bases[0]
        steps = files.filter { $0.from != nil }.sorted { $0.to < $1.to }
        coveredUntil = Date(timeIntervalSince1970: covered)
        guard zip(steps, steps.dropFirst()).allSatisfy({ $0.to == $1.from }),
              steps.first.map({ $0.from! <= base.to }) ?? true, newest >= base.to else { throw Damaged() }
    }

    var newest: Int { steps.last?.to ?? base.to }

    /// The files that bring a phone with this version up to date, in this order. If the first one is the base, it
    /// replaces everything.
    ///
    /// The others can begin before that version: they have the products as they were at their end, so nothing is lost by
    /// adding what is there already.
    func needed(_ version: Int?) -> [File] {
        if version == newest { return [] }
        if let version, version < newest, let first = steps.first?.from, first <= version {
            return steps.filter { $0.to > version }
        }
        return [base] + steps.filter { $0.to > base.to }
    }
}
