import Foundation

/// Guesses which line names the product: the largest one on the label that is not known to be something else.
enum Names {
    private struct Line {
        var text: String
        var tidy: String
        var x: ClosedRange<Double>
        var y: ClosedRange<Double>
        var height: Double
        var confidence: Float
    }

    /// `anchor` is the line with the weight, which tells the label from what else is printed on the package.
    static func find(in page: Page, near anchor: Int?) -> String? {
        let lines = page.lines.map { line in
            let xs = line.corners.map { $0[0] }, ys = line.corners.map { $0[1] }
            return Line(
                text: line.text, tidy: ShopLabel.tidied(line.text), x: xs.min()!...xs.max()!, y: ys.min()!...ys.max()!,
                height: hypot(line.corners[0][0] - line.corners[3][0], line.corners[0][1] - line.corners[3][1]),
                confidence: line.confidence)
        }
        guard !lines.isEmpty else { return nil }
        var label = Set(anchor.map { [$0] } ?? Array(lines.indices))
        var isGrowing = true
        while isGrowing {
            isGrowing = false
            for index in lines.indices where !label.contains(index) {
                let line = lines[index]
                let isNear = label.contains { other in
                    let other = lines[other], gap = 2.5 * max(line.height, other.height)
                    return line.x.lowerBound - gap < other.x.upperBound && other.x.lowerBound - gap < line.x.upperBound
                        && line.y.lowerBound - gap < other.y.upperBound && other.y.lowerBound - gap < line.y.upperBound
                }
                if isNear {
                    label.insert(index)
                    isGrowing = true
                }
            }
        }
        let top = anchor.map { lines[$0].y.lowerBound } ?? .infinity
        let possible = label.map { lines[$0] }.filter { line in
            let letters = line.tidy.count { $0.isLetter }
            return letters >= 4 && Double(letters) >= 0.7 * Double(line.tidy.count { $0 != " " })
                && line.text.count { $0 == "," } < 2 && line.confidence >= 0.4 && !other.matches(line.tidy)
        }
        // The names in several languages stand below each other in the same size. The first is as good as any.
        let best = possible.map { score($0, top: top) }.max() ?? 0
        return possible.filter { score($0, top: top) >= 0.8 * best }.min { $0.y.lowerBound < $1.y.lowerBound }?.text
    }

    private static func score(_ line: Line, top: Double) -> Double {
        line.height * (line.y.lowerBound < top ? 1 : 0.3) * (line.text.count > 45 ? 0.5 : 1)
    }

    private static let other = Pattern(
        #"\b(?:"# + [
            // Shops, brands and offers
            "MIGROS", "COOP", "NATURAFARM", "NATURAPLAN", "EDEKA", "REWE", "ALDI", "LIDL", "PENNY", "GLOBUS", "SPAR",
            "INTERSPAR", "SUPER U", "LECLERC", "CARREFOUR", "AUCHAN", "CORA", "MONOPRIX", "DELHAIZE", "OPTIGAL",
            "METZGEREI", "FLEISCHEREI", "BOUCHERIE", "CHARCUTERIE", "FACHMETZGEREI", "SB-WARENHAUS", "QUALIT\\w*",
            "ACTION", "AKTION", "AZIONE", "PROMO\\w*", "REDUZIERT", "GRILL FEST",
            // Fields
            "GEWICHT", "NETTO\\w*", "EINWAAGE", "GRUNDPREIS", "\\w*PREIS\\w*", "PRIX", "POIDS", "BETRAG", "INFO", "PESO",
            "HALTBAR", "MINDESTENS", "VERBRAUCH\\w*", "VERKAUFEN", "CONSOMMER", "VENDRE", "CONSERVER", "AUFBEWAHREN",
            "LAGERN", "GEKUHLT", "UNGEOFFNET", "\\w*DATUM", "EMBALL\\w*", "ABGEPACKT", "VERPACKT", "LOT", "CHARGE",
            // Small print
            "ZUTATEN", "INGREDI\\w*", "ENERGI\\w*", "FETT", "\\w*FETTSAUREN", "EIWEI\\w*", "PROTEIN\\w*", "SALZ", "SEL", "ZUCKER",
            "SUCRES?", "GLUCIDES", "LIPIDES", "KOHLENHYDRATE", "NAHRWERT\\w*", "VALEURS?", "MATIERES?", "KCAL", "KJ",
            "HERGESTELLT", "HERSTELLER", "FABRIQUE", "ELABORE", "ORIGINE", "HERKUNFT", "URSPRUNG", "DISTRIBU\\w*", "VERTRIEB",
            "SCHUTZATMOSPHARE", "ATMOSPHERE", "GMBH", "AG", "KG", "SAS", "CEDEX", "STRASSE", "STR", "WWW", "TEL", "SERVICE",
            "TIERWOHL", "HALTUNGSFORM", "STALLHALTUNG", "FRANCAISE?", "VIANDE SUISSE", "SCHWEIZER FLEISCH", "KUNSTSTOFF\\w*",
            "SPUREN", "ENTHALTEN", "ENTHALT", "SERVIERVORSCHLAG", "PENSEZ", "TRI",
            "JUSQU", "DATE", "FR", "CHF", "EUR", "BIS", "CONSERVATEURS?", "FREILANDHALTUNG", "\\w*KULTUREN", "MIKROBIELLES",
            "RAHMSTUFE", "KOCHSALZ\\w*", "LAIT CRU", "ALLERG\\w*", "REDUK\\w*", "FRISCHE", "HANDWERK", "GAULOIS", "LEBENSMITTEL",
            "DURCHSCHNITT\\w*", "TRANCHE", "DEGUSTER", "APRES", "OUVERTURE", "SOUS",
        ].joined(separator: "|") + #")\b"#)
}
