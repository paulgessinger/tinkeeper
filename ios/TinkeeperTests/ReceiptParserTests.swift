import CoreImage
import Foundation
import Testing
import UIKit
@testable import Tinkeeper

/// The receipts are made up, in the layouts the chains print. None is a real one.
@Suite struct ReceiptParserTests {
    static let rewe = """
        R E W E
        Musterstraße 12
        12345 Musterstadt
        01234-567890
        UID Nr.: DE000000000
        EUR
        GOESS.RADL.0,00 6,39 A
        PFAND 0,48 EUR 0,48 A *
        REWE BIO TOM.PASS. 2,58 B
        2 Stk x 1,29
        BANANE CHIQUITA 2,46 B
        1,236 kg x 1,99 EUR/kg
        JA! H-MILCH 3,5% 4,36 B
        4 Stk x 1,09
        KERRYGOLD BUTTER 2,79 B
        RABATT 10% -0,28 B
        TRAGETASCHE 0,25 A
        --------------------------------------
        SUMME EUR 19,03
        ======================================
        Geg. EC-Cash EUR 19,03
        * * Kundenbeleg * *
        Datum: 21.12.2026
        Uhrzeit: 09:15:02 Uhr
        Beleg-Nr. 1111
        Trace-Nr. 222222
        Betrag EUR 19,03
        Steuer % Netto Steuer Brutto
        A= 19,0% 5,98 1,14 7,12
        B= 7,0% 11,13 0,78 11,91
        Gesamtbetrag 17,11 1,92 19,03
        21.12.2026 09:15 Bon-Nr.:4321
        Markt:0001 Kasse:3 Bed.:123456
        REWE Markt GmbH
        """

    private func parse(_ text: String) -> Receipt {
        ReceiptParser.parse(text.components(separatedBy: "\n"))
    }

    @Test func reweReceipt() {
        let receipt = parse(Self.rewe)
        #expect(receipt.chain == .rewe)
        #expect(receipt.date == LocalDate("2026-12-21"))
        #expect(receipt.time == "09:15")
        // Not the number of the card payment.
        #expect(receipt.number == "4321")
        #expect(receipt.currency == .euro)
        #expect(receipt.total == 1903)
        #expect(receipt.addsUp == true)
        #expect(receipt.items.map(\.text) == [
            "GOESS.RADL.0,00", "REWE BIO TOM.PASS.", "BANANE CHIQUITA", "JA! H-MILCH 3,5%", "KERRYGOLD BUTTER",
        ])
        #expect(receipt.lines.last?.kind == .bag)
    }

    @Test func depositBelongsToTheDrink() {
        let radler = parse(Self.rewe).items[0]
        #expect(radler.amount == 639)
        #expect(radler.deposit == 48)
        // Six bottles at 0,08, as 0,48 is no multiple of 0,25 or 0,15.
        #expect((radler.count, radler.countFromDeposit) == (6, true))
    }

    @Test func countsAndWeights() {
        let items = parse(Self.rewe).items
        #expect((items[1].count, items[1].unitPrice) == (2, 129))
        #expect((items[2].grams, items[2].unitPrice, items[2].count) == (1236, 199, 1))
        #expect((items[3].count, items[3].unitPrice) == (4, 109))
    }

    @Test func discountIsTakenOff() {
        let butter = parse(Self.rewe).items[4]
        #expect((butter.amount, butter.discount) == (251, 28))
    }

    /// Recognition read the tax letter of a drawn receipt as the Cyrillic "А".
    @Test func taxLetterThatLooksLatin() {
        let receipt = parse("""
            COOP EIER 3,29 \u{0412}
            TRAGETASCHE 0,25 \u{0410}
            SUMME EUR 3,54
            """)
        #expect(receipt.lines.map(\.kind) == [.item, .bag])
        #expect(receipt.addsUp == true)
    }

    @Test func weightThatDoesNotAddUpIsNotUsed() {
        let receipt = parse("""
            BANANE 2,46 B
            1,236 kg x 2,99 EUR/kg
            SUMME 2,46
            """)
        #expect(receipt.items.first?.grams == nil)
        #expect(receipt.items.first?.amount == 246)
    }

    /// Some chains print how many before the line with the amount.
    @Test func countBeforeTheItem() {
        let receipt = parse("""
            LIDL
            Musterweg 3
            EUR
            3 x 0,89
            Joghurt Natur 2,67 A
            Brot 1,49 A
            Summe 4,16
            21.12.26 18:02
            """)
        #expect(receipt.chain == .lidl)
        #expect(receipt.items.map(\.count) == [3, 1])
        #expect(receipt.items.first?.unitPrice == 89)
        #expect(receipt.date == LocalDate("2026-12-21"))
        #expect(receipt.addsUp == true)
    }

    /// The general rules: another chain, francs with points, tax codes as digits.
    @Test func swissReceipt() {
        let receipt = parse("""
            Musterladen AG
            Bahnhofstrasse 1, 8000 Zürich
            CHF
            Vollmilch 1l 1.95 1
            Zweifel Chips Paprika 4.50 1
            Depot 0.50
            Total CHF 6.95
            24.12.2026 11:30 Beleg 98765
            """)
        #expect(receipt.chain == nil)
        #expect(receipt.currency == .franc)
        #expect(receipt.items.map(\.amount) == [195, 450])
        #expect(receipt.items[1].deposit == 50)
        // One bottle at 0,25 would be two; that is a guess the list says.
        #expect(receipt.items[1].countFromDeposit)
        #expect(receipt.total == 695)
        #expect(receipt.addsUp == true)
        #expect(receipt.number == "98765")
    }

    @Test func fullWidthCharacters() {
        #expect(parse("REWE\nBROT 1,49 A\nSUMME 1,49\nBon-Nr.：4321").number == "4321")
    }

    @Test func missedLineIsNoticed() {
        let receipt = parse("""
            MILCH 1,09 B
            SUMME 3,28
            """)
        #expect(receipt.addsUp == false)
    }

    @Test func returnedBottlesAreNoItem() {
        let receipt = parse("""
            Leergut -0,75
            Brot 2,19 A
            SUMME 1,44
            """)
        #expect(receipt.items.map(\.text) == ["Brot"])
        #expect(receipt.lines.first?.kind == .deposit)
        #expect(receipt.addsUp == true)
    }

    @Test func brandOfAnotherChainAmongTheItemsIsNoChain() {
        #expect(parse("Musterladen\nREWE BIO TOM.PASS. 1,29 B\nSUMME 1,29").chain == nil)
    }

    // MARK: Reading a picture

    @Test func piecesAtTheSameHeightAreOneRow() {
        let rows = ReceiptReader.rows(of: [
            PrintedLine(text: "6,39 A", height: 0.02, top: 0.301, left: 0.7),
            PrintedLine(text: "GOESS.RADL.0,00", height: 0.02, top: 0.3, left: 0.1),
            PrintedLine(text: "PFAND 0,48 EUR", height: 0.02, top: 0.33, left: 0.1),
            PrintedLine(text: "0,48 A *", height: 0.02, top: 0.329, left: 0.7),
        ])
        #expect(rows == ["GOESS.RADL.0,00 6,39 A", "PFAND 0,48 EUR 0,48 A *"])
    }

    @Test func readsADrawnReceipt() async throws {
        let rows = await ReceiptReader.rows(in: try Self.drawn())
        let receipt = ReceiptParser.parse(rows)
        #expect(receipt.chain == .rewe)
        #expect(receipt.total == 1903)
        #expect(receipt.number == "4321", "\(rows.joined(separator: " | "))")
        #expect(receipt.items.count == 5)
        #expect(receipt.addsUp == true)
    }

    /// Photos in the library are stored as the sensor saw them, on their side, and say how to turn them.
    @Test func readsAPhotoStoredOnItsSide() async throws {
        let upright = try Self.drawn()
        let data = NSMutableData()
        let file = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        let onItsSide = upright.oriented(.left)
        let pixels = try #require(CIContext().createCGImage(onItsSide, from: onItsSide.extent))
        CGImageDestinationAddImage(
            file, pixels, [kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue] as CFDictionary)
        #expect(CGImageDestinationFinalize(file))

        let photo = try #require(ReceiptReader.image(from: data as Data))
        #expect(photo.extent.size == upright.extent.size)
        let receipt = ReceiptParser.parse(await ReceiptReader.rows(in: photo))
        #expect(receipt.items.count == 5)
        #expect(receipt.addsUp == true)
    }

    static func drawn() throws -> CIImage {
        let lines = rewe.components(separatedBy: "\n")
        let size = CGSize(width: 1000, height: 60 * lines.count + 100)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let font: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 34, weight: .regular), .foregroundColor: UIColor.black,
            ]
            for (number, line) in lines.enumerated() {
                // The amount stands on the right, as on the paper.
                let y = 50 + 60 * number
                if let split = line.range(of: #" -?\d+,\d{2}( [AB])?( \*)?$"#, options: .regularExpression),
                   !line.hasPrefix("SUMME") {
                    (String(line[..<split.lowerBound]) as NSString).draw(at: CGPoint(x: 40, y: y), withAttributes: font)
                    (String(line[split]).trimmingCharacters(in: .whitespaces) as NSString)
                        .draw(at: CGPoint(x: 700, y: y), withAttributes: font)
                } else {
                    (line as NSString).draw(at: CGPoint(x: 40, y: y), withAttributes: font)
                }
            }
        }
        return CIImage(cgImage: try #require(drawn.cgImage))
    }
}
