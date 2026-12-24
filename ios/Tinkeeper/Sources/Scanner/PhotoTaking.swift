import Foundation

/// Chooses the photo of the package that was scanned last, out of what the camera sees after the barcode.
///
/// Nobody presses a button: any picture is better than none, and one that looks more like the front replaces it.
struct PhotoTaking {
    /// What is held up later is likely the next product.
    static let patience: TimeInterval = 8
    /// Once there is a front, only for a sharper one.
    static let afterFront: TimeInterval = 1.5
    /// Turning a package from its front to the barcode takes about this long.
    static let turning: TimeInterval = 1.5
    private static let margin = 0.15

    let row: ScanRow
    private(set) var photo: PackagePhoto?
    /// What `photo` has replaced.
    private var before: PackagePhoto?
    /// What was seen earlier may be another package.
    private let since: Date
    private var until: Date

    /// `isAsked` if the user wants a new one, for which there is no hurry.
    init(row: ScanRow, at now: Date, isAsked: Bool = false) {
        self.row = row
        since = now
        until = isAsked ? .distantFuture : now + Self.patience
    }

    /// The same, now counted in another row.
    init(_ other: PhotoTaking, in row: ScanRow) {
        self.row = row
        photo = other.photo
        before = other.before
        since = other.since
        until = other.until
    }

    func isOver(at now: Date) -> Bool { now > until }
    func isTooEarly(_ photo: PackagePhoto) -> Bool { photo.takenAt < since }

    /// True if it is better than what there was.
    mutating func add(_ new: PackagePhoto) -> Bool {
        guard !isOver(at: new.takenAt) else { return false }
        if let photo {
            guard new.likeness > photo.likeness + Self.margin else { return false }
            before = photo
        }
        if new.isFront, photo?.isFront != true { until = min(until, new.takenAt + Self.afterFront) }
        photo = new
        return true
    }

    /// The next barcode was read. A front seen just before belongs to that package, whose barcode is on the back.
    /// Gives it away, and goes back to the photo from before.
    mutating func giveAway(at now: Date) -> PackagePhoto? {
        guard let last = photo, let before, now.timeIntervalSince(last.takenAt) < Self.turning else { return nil }
        photo = before
        return last
    }
}
