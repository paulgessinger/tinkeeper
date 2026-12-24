import Foundation
import Observation

/// What a package looked like when it was scanned.
nonisolated struct PackagePhoto: Equatable, Sendable {
    var jpeg: Data
    /// See ``PackageFront/likeness(_:)``.
    var likeness: Double
    var takenAt: Date

    var isFront: Bool { likeness >= PackageFront.threshold }
}

/// Photos of products that are not sorted out yet, by barcode. They never leave the phone, and are deleted once their
/// product is sorted out or discarded, or after ``lifetime``.
@Observable
final class PackagePhotos {
    static let lifetime: TimeInterval = 7 * 24 * 60 * 60

    private(set) var photos: [String: PackagePhoto] = [:]
    /// Nil if nothing is kept on the phone.
    @ObservationIgnored private let directory: URL?

    init(directory: URL? = nil, now: Date = .now) {
        self.directory = directory
        guard let directory else { return }
        let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        for file in files ?? [] {
            let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            guard let date, now.timeIntervalSince(date) < Self.lifetime, let jpeg = try? Data(contentsOf: file) else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            // Taken for a front, so that only another front replaces it.
            photos[file.deletingPathExtension().lastPathComponent] = PackagePhoto(
                jpeg: jpeg, likeness: PackageFront.threshold, takenAt: date)
        }
    }

    subscript(code: String) -> PackagePhoto? { photos[code] }

    func save(_ photo: PackagePhoto, for code: String) {
        guard photos[code] != photo else { return }
        photos[code] = photo
        guard let file = file(code), let directory else { return }
        // Without a file it is still there until the app ends.
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? photo.jpeg.write(to: file, options: .atomic)
    }

    func remove(_ code: String) {
        guard photos.removeValue(forKey: code) != nil, let file = file(code) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    private func file(_ code: String) -> URL? {
        guard !code.isEmpty, code.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return directory?.appending(path: "\(code).jpg")
    }
}
