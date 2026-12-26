import Compression
import Foundation
import GRDB

/// All products of one country on this iPhone, made from the files that `api/products.md` describes. It can be deleted
/// and loaded again at any time.
///
/// Germany has 420,000 products, so this is about size: lists of categories are there once, however many products
/// have them, and barcodes are numbers.
nonisolated struct ProductFile: Sendable {
    /// What is in it
    struct Content: Equatable {
        /// Of the published files, for ``PublishedProducts/needed(_:)``.
        var version: Int
        /// It has the changes of Open Food Facts up to then.
        var coveredUntil: Date
        var count: Int
    }

    private let database: DatabaseQueue

    init(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        database = try DatabaseQueue(path: url.path)
        var migrator = DatabaseMigrator()
        // Whenever the tables change, everything is loaded again.
        migrator.eraseDatabaseOnSchemaChange = true
        migrator.registerMigration("products 1") { db in
            try db.execute(sql: """
                CREATE TABLE content (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    version INTEGER NOT NULL,
                    covered_until INTEGER NOT NULL,
                    count INTEGER NOT NULL
                );
                -- As JSON
                CREATE TABLE lists (id INTEGER PRIMARY KEY, list TEXT NOT NULL UNIQUE);
                CREATE TABLE products (
                    -- With a 1 in front, as barcodes can start with zeros.
                    code INTEGER PRIMARY KEY,
                    lang TEXT,
                    name TEXT,
                    -- In other languages, as JSON
                    names TEXT,
                    brands TEXT,
                    quantity TEXT,
                    amount REAL,
                    unit TEXT,
                    front TEXT,
                    categories INTEGER,
                    packaging INTEGER,
                    packagings INTEGER
                );
                """)
        }
        try migrator.migrate(database)
    }

    func close() throws { try database.close() }

    /// Nil until everything of the first file is there.
    func content() throws -> Content? {
        try database.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM content").map {
                Content(
                    version: $0["version"], coveredUntil: Date(timeIntervalSince1970: $0["covered_until"]),
                    count: $0["count"])
            }
        }
    }

    /// The record in the form of the API of Open Food Facts, or nil if the product is not in here.
    func product(_ code: String) throws -> String? {
        guard let number = Int64("1\(code)") else { return nil }
        let row = try database.read { db in
            try Row.fetchOne(
                db, sql: """
                    SELECT *, (SELECT list FROM lists WHERE id = categories) AS categories_tags,
                        (SELECT list FROM lists WHERE id = packaging) AS packaging_tags,
                        (SELECT list FROM lists WHERE id = packagings) AS packagings_list
                    FROM products WHERE code = ?
                    """, arguments: [number])
        }
        guard let row else { return nil }
        func json(_ column: String) -> Any? {
            (row[column] as String?).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        }
        var product = json("names") as? [String: Any] ?? [:]
        product["code"] = code
        product["lang"] = row["lang"] as String?
        product["product_name"] = row["name"] as String?
        product["brands"] = row["brands"] as String?
        product["quantity"] = row["quantity"] as String?
        product["product_quantity"] = row["amount"] as Double?
        product["product_quantity_unit"] = row["unit"] as String?
        product["categories_tags"] = json("categories_tags")
        product["packaging_tags"] = json("packaging_tags")
        product["packagings"] = json("packagings_list")
        product["image_front_small_url"] = (row["front"] as String?).map { Self.picture(code, $0) }
        return String(decoding: try JSONSerialization.data(withJSONObject: product, options: .sortedKeys), as: UTF8.self)
    }

    /// `front` is the language and the revision of the picture, `de.7`.
    private static func picture(_ code: String, _ front: String) -> String {
        let digits = Array(String(repeating: "0", count: max(0, 13 - code.count)) + code)
        let folder = [digits[0..<3], digits[3..<6], digits[6..<9], digits[9...]].map { String($0) }
        return "https://images.openfoodfacts.org/images/products/\(folder.joined(separator: "/"))/front_\(front).200.jpg"
    }

    /// Takes over what is in one of the published files, or nothing if something is wrong with it.
    func add(_ file: Data, version: Int, coveredUntil: Date) throws {
        try database.write { db in
            try Self.eachBatch(of: file) { batch in
                try Task.checkCancellation()
                for sql in Self.statements { try db.execute(sql: sql, arguments: [batch]) }
            }
            try db.execute(
                sql: "INSERT OR REPLACE INTO content SELECT 1, ?, ?, count(*) FROM products",
                arguments: [version, Int(coveredUntil.timeIntervalSince1970)])
        }
    }

    /// For many lines as one JSON list. SQLite reads them itself, which is much faster than decoding them in Swift.
    private static let statements: [String] = {
        let lists = ["categories_tags", "packaging_tags", "packagings"]
        let added = lists.map {
            """
            INSERT OR IGNORE INTO lists (list)
                SELECT DISTINCT value->'\($0)' FROM json_each(?) WHERE value->'\($0)' IS NOT NULL
            """
        }
        return added + [
            """
            DELETE FROM products WHERE code IN (
                SELECT CAST('1' || (value->>'code') AS INTEGER) FROM json_each(?) WHERE value->>'deleted'
            )
            """,
            """
            INSERT OR REPLACE INTO products
                SELECT CAST('1' || (line.value->>'code') AS INTEGER), line.value->>'lang', line.value->>'product_name',
                    (SELECT nullif(json_group_object(key, value), '{}') FROM json_each(line.value)
                        WHERE key GLOB 'product_name_*'),
                    line.value->>'brands', line.value->>'quantity', line.value->>'product_quantity',
                    line.value->>'product_quantity_unit', line.value->>'front',
                    (SELECT id FROM lists WHERE list = line.value->'categories_tags'),
                    (SELECT id FROM lists WHERE list = line.value->'packaging_tags'),
                    (SELECT id FROM lists WHERE list = line.value->'packagings')
                FROM json_each(?) AS line WHERE line.value->>'deleted' IS NULL
            """,
        ]
    }()

    /// Unpacks the file and passes on its lines, many at a time. Only a small part of it is in memory unpacked.
    private static func eachBatch(of file: Data, _ use: (String) throws -> Void) throws {
        var position = file.startIndex
        let unpacked = try InputFilter(.decompress, using: .lzma) { (length: Int) -> Data? in
            let end = min(position + length, file.endIndex)
            defer { position = end }
            return position == end ? nil : file[position..<end]
        }
        let (newline, comma) = (UInt8(ascii: "\n"), UInt8(ascii: ","))
        // Texts in JSON have no line breaks, so each of them is the end of a product.
        func pass(on lines: Data) throws {
            let list = lines.map { $0 == newline ? comma : $0 }
            if !list.isEmpty { try use("[\(String(decoding: list, as: UTF8.self))]") }
        }
        var rest = Data()
        while let part = try unpacked.readData(ofLength: 128 * 1024), !part.isEmpty {
            rest.append(part)
            guard let end = rest.lastIndex(of: newline) else { continue }
            try pass(on: rest[..<end])
            rest = Data(rest[rest.index(after: end)...])
        }
        try pass(on: rest)
    }
}
