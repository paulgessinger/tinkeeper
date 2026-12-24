import Foundation

/// Of code by others that is part of the app.
nonisolated struct Licence: Decodable, Hashable, Identifiable {
    let name: String
    let text: String

    var id: String { name }

    static func all(in bundle: Bundle = .main) throws -> [Licence] {
        try ["licences", "rust-licences"].flatMap { name in
            guard let file = bundle.url(forResource: name, withExtension: "json") else {
                throw CocoaError(.fileNoSuchFile)
            }
            return try JSONDecoder().decode([Licence].self, from: Data(contentsOf: file))
        }
    }
}
