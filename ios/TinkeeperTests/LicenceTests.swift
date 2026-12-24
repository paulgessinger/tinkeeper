import Testing
@testable import Tinkeeper

struct LicenceTests {
    @Test func areInTheApp() throws {
        let licences = try Licence.all()
        let names = licences.map(\.name)
        #expect(Set(["GRDB", "UniFFI", "Rust", "serde", "unicode-normalization"]).isSubset(of: names))
        #expect(Set(names).count == names.count)
        #expect(licences.allSatisfy { $0.text.count > 100 })
    }
}
