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
default:
    print("usage: label-reading languages | read <languages> <turn> <picture>... | rules <pages> <barcodes> | names <pages> | model <pages> [<folder>]")
}
