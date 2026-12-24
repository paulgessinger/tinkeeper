import CryptoKit
import Foundation

/// What this iPhone keeps for one user of one server, for when there is no connection.
nonisolated struct LocalStore {
    let copy: OfflineCopy
    let scans: ScanStore
    /// For ``PackagePhotos``.
    let photos: URL
    private let directory: URL

    /// Not backed up by iCloud: it is only a copy, and the scans are only of use on this device.
    static let root = URL.applicationSupportDirectory.appending(path: "local", directoryHint: .isDirectory)

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        copy = OfflineCopy(file: directory.appending(path: "copy.json"))
        scans = ScanStore(file: directory.appending(path: "scans.json"))
        photos = directory.appending(path: "photos", directoryHint: .isDirectory)
    }

    /// `user` is anything that tells users apart.
    static func open(server: URL, user: String, in root: URL = root) -> LocalStore? {
        let digest = SHA256.hash(data: Data("\(server.absoluteString) \(user)".utf8))
        return open(digest.prefix(16).map { String(format: "%02x", $0) }.joined(), in: root)
    }

    /// Next to ``LocalAPI``, which keeps everything else.
    static func withoutServer(in root: URL = root) -> LocalStore? {
        // Scans that a server does not have yet stay, for signing in there again.
        open("no-server", in: root, removesOthers: false)
    }

    /// Removes what others have left behind, as it is not theirs any more.
    private static func open(_ name: String, in root: URL, removesOthers: Bool = true) -> LocalStore? {
        let manager = FileManager.default
        for other in (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where removesOthers && other.lastPathComponent != name {
            try? manager.removeItem(at: other)
        }
        // Without it the app works as long as there is a connection.
        guard let store = try? LocalStore(directory: root.appending(path: name, directoryHint: .isDirectory)) else {
            return nil
        }
        var root = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        return store
    }

    func remove() {
        // It may still be writing, which must not bring the file back.
        copy.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Scans that the server does not have yet. Written before anything is sent, so that nothing is lost or
/// counted twice if the app is closed at any point.
nonisolated struct ScanStore {
    /// Goes up when ``SavedScan`` changes its meaning. A change that only makes it unreadable is noticed anyway.
    static let version = 1

    private struct Written: Encodable {
        let version: Int
        let scans: [SavedScan]
    }

    private struct Read: Decodable {
        let version: Int
        let scans: [Scan]

        /// Never fails, so that one scan does not take the others with it.
        struct Scan: Decodable {
            let whole: SavedScan?
            let essentials: SavedScan?

            init(from decoder: any Decoder) {
                whole = try? SavedScan(from: decoder)
                essentials = (try? SavedScan.Essentials(from: decoder))?.scan
            }
        }
    }

    let file: URL

    /// Of scans that another version of the app has written, only what is needed to go on with them.
    func load() -> [SavedScan] {
        guard let data = try? Data(contentsOf: file),
              let read = try? JSONDecoder().decode(Read.self, from: data) else { return [] }
        return read.scans.compactMap { read.version == Self.version ? $0.whole ?? $0.essentials : $0.essentials }
    }

    func save(_ scans: [SavedScan]) throws {
        if scans.isEmpty {
            // Not there if nothing was ever saved.
            guard FileManager.default.fileExists(atPath: file.path) else { return }
            try FileManager.default.removeItem(at: file)
        } else {
            try JSONEncoder().encode(Written(version: Self.version, scans: scans)).write(to: file, options: .atomic)
        }
    }
}
