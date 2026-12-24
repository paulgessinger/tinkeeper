import Foundation
import Testing
@testable import Tinkeeper

@Suite struct ScannedCodeTests {
    /// The same as `is_shop_internal` on the server.
    @Test func barcodesOfShops() {
        for code in ["2010694000970", "0210694000978", "0410694000976", "01234565"] {
            #expect(ScannedCode.isShopInternal(code), "\(code)")
        }
        for code in ["4000000002741", "20123451", "0012345678905", ""] {
            #expect(!ScannedCode.isShopInternal(code), "\(code)")
        }
    }

    @Test(arguments: [
        ("04252614", "042100005264"), ("01234565", "012345000065"), ("01234505", "012000003455"),
        ("01234531", "012300000451"), ("01234543", "012340000053"), ("425261", "042100005264"),
    ])
    func expandsUPCE(short: String, long: String) {
        #expect(ScannedCode.expandingUPCE(short) == long)
        #expect(ScannedCode.isValid(long))
    }

    @Test(arguments: ["04252615", "24252614", "4252", "42526a", "٠٤٢٥٢٦١٤", ""])
    func refusesWrongUPCE(code: String) {
        #expect(ScannedCode.expandingUPCE(code) == nil)
    }

    @Test func typed() {
        #expect(ScannedCode.typed(" 4 000000 002741 ") == "4000000002741")
        #expect(ScannedCode.typed("4000000002742") == nil)
        #expect(ScannedCode.typed("40170725") == "40170725")
        #expect(ScannedCode.typed("04252614") == "042100005264")
        #expect(ScannedCode.typed("400000000274") == nil)
        #expect(ScannedCode.typed("") == nil)
    }
}

@Suite struct ScanRepeatFilterTests {
    /// `#expect` cannot call mutating functions.
    private final class Filter {
        var filter = RepeatFilter()
        func isNew(_ code: String, at now: ContinuousClock.Instant) -> Bool { filter.isNew(code, at: now) }
        func pause(at now: ContinuousClock.Instant) { filter.pause(at: now) }
        func resume(at now: ContinuousClock.Instant) { filter.resume(at: now) }
    }

    private let start = ContinuousClock.now

    @Test func staysInView() {
        let filter = Filter()
        #expect(filter.isNew("a", at: start))
        // Seen all the time, for much longer than the gap.
        for step in 1...100 { #expect(!filter.isNew("a", at: start + .milliseconds(100 * step))) }
    }

    @Test func countsAgainAfterTheGap() {
        let filter = Filter()
        #expect(filter.isNew("a", at: start))
        #expect(!filter.isNew("a", at: start + .milliseconds(1400)))
        #expect(!filter.isNew("a", at: start + .milliseconds(2900)))
        #expect(filter.isNew("a", at: start + .milliseconds(4401)))
    }

    @Test func barcodesAreIndependent() {
        let filter = Filter()
        #expect(filter.isNew("a", at: start))
        #expect(filter.isNew("b", at: start + .milliseconds(100)))
        #expect(!filter.isNew("a", at: start + .milliseconds(200)))
    }

    @Test func aSheetDoesNotCountAsOutOfView() {
        let filter = Filter()
        #expect(filter.isNew("a", at: start))
        filter.pause(at: start + .milliseconds(500))
        filter.resume(at: start + .seconds(20))
        #expect(!filter.isNew("a", at: start + .seconds(21)))
        #expect(filter.isNew("a", at: start + .seconds(23)))
    }

    @Test func goneBeforeTheSheet() {
        let filter = Filter()
        #expect(filter.isNew("a", at: start))
        filter.pause(at: start + .seconds(2))
        filter.resume(at: start + .seconds(3))
        #expect(filter.isNew("a", at: start + .seconds(3)))
    }
}
