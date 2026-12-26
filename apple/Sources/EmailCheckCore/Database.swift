import Foundation
import SQLite3

// This connection belongs to one MailCache actor. No statement escapes its call.
final class Database {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { "Cannot update the mail cache. \(message)" }
    }

    enum Value {
        case text(String)
        case number(Int64)
        case bytes(Data)

        static func encode<T: Encodable>(_ value: T) throws -> Value {
            .bytes(try JSONEncoder().encode(value))
        }
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func text(_ index: Int32) -> String {
            String(cString: sqlite3_column_text(statement, index))
        }

        func number(_ index: Int32) -> Int64 {
            sqlite3_column_int64(statement, index)
        }

        func bytes(_ index: Int32) -> Data {
            let count = Int(sqlite3_column_bytes(statement, index))
            guard let ptr = sqlite3_column_blob(statement, index) else { return Data() }
            return Data(bytes: ptr, count: count)
        }

        func decode<T: Decodable>(_ type: T.Type, _ index: Int32 = 0) throws -> T {
            try JSONDecoder().decode(type, from: bytes(index))
        }
    }

    private let connection: OpaquePointer

    init(url: URL) throws {
        var directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try directory.setResourceValues(attributes)
        #if os(iOS)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: directory.path)
        #endif
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Failure(message: "Check the available disk space.")
        }
        connection = handle
        sqlite3_busy_timeout(handle, 2000)
        try script(
            """
            PRAGMA foreign_keys = ON;
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = FULL;
            PRAGMA secure_delete = ON;
            """)
    }

    deinit { sqlite3_close(connection) }

    private func failure() -> Failure {
        Failure(message: String(cString: sqlite3_errmsg(connection)))
    }

    func script(_ sql: String) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    // A DELETE frees pages for SQLite to reuse. Return the space to the device
    // when the user explicitly clears downloads, outside the write transaction.
    func compact() throws {
        try script("PRAGMA wal_checkpoint(TRUNCATE); VACUUM; PRAGMA wal_checkpoint(TRUNCATE);")
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try script("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try script("COMMIT")
            return result
        } catch {
            try? script("ROLLBACK")
            throw error
        }
    }

    func run(_ sql: String, _ args: [Value] = []) throws {
        _ = try query(sql, args) { _ in () }
    }

    func query<T>(_ sql: String, _ args: [Value] = [], row: (Row) throws -> T) throws -> [T] {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
            throw failure()
        }
        defer { sqlite3_finalize(prepared) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in args.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .text(let text):
                result = sqlite3_bind_text(prepared, index, text, Int32(text.utf8.count), transient)
            case .number(let number):
                result = sqlite3_bind_int64(prepared, index, number)
            case .bytes(let data):
                if data.isEmpty {
                    result = sqlite3_bind_zeroblob(prepared, index, 0)
                } else {
                    result = data.withUnsafeBytes { buffer in
                        sqlite3_bind_blob(prepared, index, buffer.baseAddress, Int32(buffer.count), transient)
                    }
                }
            }
            guard result == SQLITE_OK else { throw failure() }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(prepared) {
            case SQLITE_ROW: rows.append(try row(Row(statement: prepared)))
            case SQLITE_DONE: return rows
            default: throw failure()
            }
        }
    }

    func value<T: Decodable>(_ type: T.Type, for key: String) throws -> T? {
        try query("SELECT data FROM state WHERE key = ?", [.text(key)]) { try $0.decode(type) }.first
    }

    func save<T: Encodable>(_ value: T, for key: String) throws {
        try run("INSERT OR REPLACE INTO state(key,data) VALUES (?,?)", [.text(key), try .encode(value)])
    }
}
