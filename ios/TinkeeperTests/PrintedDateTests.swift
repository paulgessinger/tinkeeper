import Foundation
import Testing
@testable import Tinkeeper

@Suite struct PrintedDateTests {
    private let today = LocalDate("2026-12-22")!

    @Test(arguments: [
        ("12.03.2027", "2027-03-12"), ("12.03.27", "2027-03-12"), ("MHD 12 03 27", "2027-03-12"),
        ("12/03/27 14:05 L1234", "2027-03-12"), ("L 4711 12-03-27", "2027-03-12"), ("2027-03-12", "2027-03-12"),
        ("1. 3. 2027", "2027-03-01"), ("EXP 6.1.27", "2027-01-06"), ("EXP26.01.27", "2027-01-26"), ("12 MÄR 2027", "2027-03-12"), ("12MRZ27", "2027-03-12"),
        ("31 DÉC 27", "2027-12-31"), ("12.O3.2O27", "2027-03-12"), ("12OKT27", "2027-10-12"),
        // Good until the end of the month.
        ("03/27", "2027-03-31"), ("02.2028", "2028-02-29"), ("02 2027", "2027-02-28"), ("Best before SEPT 2028", "2028-09-30"),
        ("EXP 03.27", "2027-03-31"),
        // Followed by the line and the time, on a bag from Lidl.
        ("21 01 27 2 10:43", "2027-01-21"), ("21 01 27 210:43", "2027-01-21"), ("06 04 27 14:05", "2027-04-06"),
        // Without a year.
        ("05.01.", "2027-01-05"), ("zu verbrauchen bis 05.01", "2027-01-05"), ("MHD: 24.12.", "2026-12-24"),
    ])
    func reads(text: String, date: String) {
        #expect(PrintedDate.find(in: [text], today: today)?.description == date)
    }

    @Test(arguments: [
        "400 g", "1.99 €", "3.12", "0800 12 03 27 5", "12 03 27 5", "12 03 27 210", "12 03 27 210:435", "4 000000 002741", "12:30", "Margarine 30", "Fett 10.11 g", "50/50",
        "E6.01.27 -26", "6.01.27", "6. 01. 2027", "I2 MAR 27",
        "31.02.2027", "192.168.12.10", "12.03.2099", "03.27",
        // Passed, so more likely the day it was made.
        "12.03.2026", "11/26", "20.12.",
    ])
    func ignores(text: String) {
        #expect(PrintedDate.find(in: [text], today: today) == nil)
    }

    @Test func passed() {
        func find(_ lines: String...) -> String? { PrintedDate.findPassed(in: lines, today: today)?.description }
        #expect(find("suma de preferință", "21 11 26 210:43", "OSI1263071") == "2026-11-21")
        #expect(find("12.03.26", "MHD 18.04.26") == "2026-04-18")
        #expect(find("12.03.26", "18.04.26") == nil)
        #expect(find("12.03.26", "18.04.27") == nil)
        #expect(find("18.04.27") == nil)
        #expect(find("12.03.14") == nil)
    }

    @Test func severalDates() {
        func find(_ lines: String...) -> String? { PrintedDate.find(in: lines, today: today)?.description }
        #expect(find("12.03.27", "18.04.27") == nil)
        #expect(find("12.03.27", "12.03.2027") == "2027-03-12")
        #expect(find("Produktion 12.03.26", "18.04.27") == "2027-04-18")
        #expect(find("12.03.27", "MHD 18.04.27") == "2027-04-18")
        #expect(find("Mindestens haltbar bis:", "18.04.27", "12.03.27") == "2027-04-18")
        #expect(find() == nil)
    }

    @Test(arguments: [
        ("120327", "2027-03-12"), ("12032027", "2027-03-12"), ("0327", "2027-03-31"), ("032027", "2027-03-31"),
        ("12.3.27", "2027-03-12"), ("100126", "2026-01-10"),
    ])
    func typed(text: String, date: String) {
        #expect(PrintedDate.typed(text, today: today)?.description == date)
    }

    @Test(arguments: ["", "1", "12", "12032", "991327", "abc", "1327"])
    func typedWrongly(text: String) {
        #expect(PrintedDate.typed(text, today: today) == nil)
    }

    @Test func twoReadingsHaveToAgree() throws {
        let one = try #require(LocalDate("2027-03-12")), other = try #require(LocalDate("2027-08-12"))
        var vote = DateVote()
        #expect(vote.add(one) == nil)
        #expect(vote.add(other) == nil)
        #expect(vote.add(nil) == nil)
        #expect(vote.add(other) == other)
        vote.reset()
        #expect(vote.add(other) == nil)
    }
}
