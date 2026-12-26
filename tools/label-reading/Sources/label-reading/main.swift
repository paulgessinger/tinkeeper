import Foundation
import FoundationModels
import Vision

struct StandardError: TextOutputStream {
    mutating func write(_ string: String) { FileHandle.standardError.write(Data(string.utf8)) }
}

var standardError = StandardError()

let arguments = Array(CommandLine.arguments.dropFirst())
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

switch arguments.first {
case "languages":
    print(RecognizeTextRequest().supportedRecognitionLanguages.map(\.maximalIdentifier).sorted())
case "read":
    // read <languages, comma separated> <turn> <picture>...
    for path in arguments.dropFirst(3) {
        do {
            let page = try await Reader.read(
                URL(filePath: path), languages: arguments[1].split(separator: ",").map(String.init),
                turn: Int(arguments[2]) ?? 0)
            print(String(decoding: try encoder.encode(page), as: UTF8.self))
        } catch {
            FileHandle.standardError.write(Data("\(path): \(error)\n".utf8))
        }
    }
case "rules":
    // rules <pages.jsonl> <barcodes.json: picture to barcode>
    let barcodes = try JSONDecoder().decode(
        [String: String].self, from: Data(contentsOf: URL(filePath: arguments[2])))
    for line in try String(contentsOfFile: arguments[1], encoding: .utf8).split(separator: "\n") {
        let page = try JSONDecoder().decode(Page.self, from: Data(line.utf8))
        let answer = RulesAnswer(page, barcode: barcodes[page.picture])
        print(page.picture, String(decoding: try encoder.encode(answer), as: UTF8.self), separator: "\t")
    }
case "names":
    // names <pages.jsonl>: what the app would suggest
    for line in try String(contentsOfFile: arguments[1], encoding: .utf8).split(separator: "\n") {
        let page = try JSONDecoder().decode(Page.self, from: Data(line.utf8))
        print(page.picture, await LabelName.suggest(from: page.lines.map(\.text)) ?? "", separator: "\t")
    }
case "model":
    // model <pages.jsonl> [<folder with the pictures>]: from the recognised text, or from the picture itself
    print(SystemLanguageModel.default.availability, SystemLanguageModel.default.contextSize, to: &standardError)
    for line in try String(contentsOfFile: arguments[1], encoding: .utf8).split(separator: "\n") {
        let page = try JSONDecoder().decode(Page.self, from: Data(line.utf8))
        let start = ContinuousClock.now
        do {
            let answer = arguments.count > 2
                ? try await Model.look(at: URL(filePath: "\(arguments[2])/\(page.picture).jpg"))
                : try await Model.read(page)
            let seconds = (ContinuousClock.now - start) / .seconds(1)
            print(page.picture, seconds, String(decoding: try encoder.encode(answer), as: UTF8.self), separator: "\t")
        } catch {
            print(page.picture, 0, "{}", separator: "\t")
            print(page.picture, error, to: &standardError)
        }
    }
case "fronts":
    // fronts <picture>...: the lines with their size
    for path in arguments.dropFirst() {
        if let sheet = await Fronts.read(URL(filePath: path)) {
            print(String(decoding: try encoder.encode(sheet), as: UTF8.self))
        }
    }
case "front-rules", "front-model":
    // front-rules <fronts.jsonl> <brands.txt>, or front-model <fronts.jsonl> [text | picture | both | app] [<folder>]
    let brands = arguments[0] == "front-rules"
        ? try String(contentsOfFile: arguments[2], encoding: .utf8).split(separator: "\n").map(String.init) : []
    for line in try String(contentsOfFile: arguments[1], encoding: .utf8).split(separator: "\n") {
        let sheet = try JSONDecoder().decode(Fronts.Sheet.self, from: Data(line.utf8))
        if arguments[0] == "front-rules" {
            struct Found: Encodable { var likeness: Double, size: PackageFront.Amount?, brand: String? }
            let found = Found(
                likeness: PackageFront.likeness(sheet.lines), size: PackageFront.size(in: sheet.lines),
                brand: PackageFront.brand(in: sheet.lines, known: brands))
            print(sheet.picture, String(decoding: try encoder.encode(found), as: UTF8.self), separator: "\t")
            continue
        }
        let start = ContinuousClock.now
        do {
            let way = arguments.count > 2 ? arguments[2] : "text"
            let picture = arguments.count > 3 ? URL(filePath: "\(arguments[3])/\(sheet.picture).jpg") : nil
            let answer: PackageText.Answer
            switch (way, picture) {
            case let ("app", picture?):
                guard let image = Fronts.image(picture) else { continue }
                let found = await PackageText.suggest(from: image, lines: sheet.lines, brands: [])
                answer = .init(brand: found.brand, name: found.name)
            case let (way, picture?) where way != "text":
                answer = try await Fronts.look(at: picture, lines: way == "both" ? sheet.lines : nil)
            default: answer = try await PackageText.answer(for: sheet.lines)
            }
            let seconds = (ContinuousClock.now - start) / .seconds(1)
            print(sheet.picture, seconds, String(decoding: try encoder.encode(answer), as: UTF8.self), separator: "\t")
        } catch {
            print(sheet.picture, 0, "{}", separator: "\t")
            print(sheet.picture, error, to: &standardError)
        }
    }
case "receipts" where arguments.count > 1:
    // receipts <folder> [rows]: from the pictures, or from the rows that the iPhone recognized
    try await Receipts.measure(URL(filePath: arguments[1]), useRows: arguments.dropFirst(2).first == "rows")
default:
    print("usage: label-reading languages | receipts <folder> [rows] | read <languages> <turn> <picture>... | rules <pages> <barcodes> | names <pages> | model <pages> [<folder>]")
}
