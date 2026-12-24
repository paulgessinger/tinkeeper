import CryptoKit
import Foundation

/// Where this iPhone keeps what belongs to one user of one server, or to nobody without one.
nonisolated struct LocalStore {
    /// For ``LocalAPI``, which without a server keeps its own somewhere else.
    var household: URL { directory.appending(path: "household.sqlite") }
    /// For ``PackagePhotos``.
    var photos: URL { directory.appending(path: "photos", directoryHint: .isDirectory) }
    /// Nobody has used it before, or whoever did has signed out.
    let isNew: Bool
    private let directory: URL

    /// Not backed up by iCloud: the server has everything, and changes that wait for it are only of use on this device.
    static let root = URL.applicationSupportDirectory.appending(path: "local", directoryHint: .isDirectory)

    init(directory: URL) {
        self.directory = directory
        isNew = !FileManager.default.fileExists(atPath: directory.path)
        // If this does not work, neither does the database, which then says why.
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// `user` is anything that tells users apart.
    static func open(server: URL, user: String, in root: URL = root) -> LocalStore {
        open(name(server, user), in: root)
    }

    /// The same, while a household without a server is still in use.
    static func beside(server: URL, user: String, in root: URL = root) -> LocalStore {
        open(name(server, user), in: root, removesOthers: false)
    }

    private static func name(_ server: URL, _ user: String) -> String {
        let digest = SHA256.hash(data: Data("\(server.absoluteString) \(user)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Next to ``LocalAPI``, which keeps everything else.
    static func withoutServer(in root: URL = root) -> LocalStore {
        // Changes that a server does not have yet stay, for signing in there again.
        open("no-server", in: root, removesOthers: false)
    }

    /// Removes what others have left behind, as it is not theirs any more.
    private static func open(_ name: String, in root: URL, removesOthers: Bool = true) -> LocalStore {
        let manager = FileManager.default
        for other in (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where removesOthers && other.lastPathComponent != name {
            try? manager.removeItem(at: other)
        }
        let store = LocalStore(directory: root.appending(path: name, directoryHint: .isDirectory))
        var root = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        return store
    }

    func copyPhotos(to other: LocalStore) {
        let manager = FileManager.default
        try? manager.createDirectory(at: other.photos, withIntermediateDirectories: true)
        for photo in (try? manager.contentsOfDirectory(at: photos, includingPropertiesForKeys: nil)) ?? [] {
            // This keeps their dates.
            try? manager.copyItem(at: photo, to: other.photos.appending(path: photo.lastPathComponent))
        }
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}
