#if os(iOS)
    import Foundation

    struct SharedDrop: Codable, Identifiable, Sendable {
        enum Destination: String, Codable, CaseIterable, Identifiable, Sendable {
            case email = "New Email"
            case note = "New Note"
            case todo = "New To-do"
            var id: Self { self }
        }

        struct File: Codable, Sendable {
            let name: String
            let mimeType: String
            let data: Data
        }

        struct Listing: Identifiable, Codable, Sendable {
            let id: UUID
            let destination: Destination
            let title: String
        }

        static let byteLimit = 25 * 1024 * 1024
        static let itemLimit = 20

        var id = UUID()
        let destination: Destination
        let text: String
        let files: [File]

        var title: String {
            let first = text.split(whereSeparator: \.isNewline).first.map(String.init)
            return String((first ?? files.first?.name ?? "Shared Item").prefix(140))
        }

        private static func folder() throws -> URL {
            guard
                let container = FileManager.default.containerURL(
                    forSecurityApplicationGroupIdentifier: "group.com.dimfeld.EmailCheck")
            else { throw CocoaError(.fileNoSuchFile) }
            return container.appending(path: "Share Inbox", directoryHint: .isDirectory)
        }

        static func pending() throws -> [Listing] {
            let folder = try folder()
            guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles
            )
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .sorted {
                let left = try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate
                let right = try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate
                return (left ?? .distantPast) < (right ?? .distantPast)
            }
            .compactMap { directory in
                let metadata = directory.appending(path: "listing.plist")
                guard let data = try? Data(contentsOf: metadata) else { return nil }
                return try? PropertyListDecoder().decode(Listing.self, from: data)
            }
        }

        static func read(_ listing: Listing) throws -> SharedDrop {
            let directory = try folder().appending(path: listing.id.uuidString)
            let data = try Data(contentsOf: directory.appending(path: "content.plist"))
            return try PropertyListDecoder().decode(Self.self, from: data)
        }

        static func remove(_ listing: Listing) throws {
            try FileManager.default.removeItem(at: folder().appending(path: listing.id.uuidString))
        }

        func stage() throws {
            let folder = try Self.folder()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let draft = folder.appending(path: "." + id.uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: draft) }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let listing = Listing(id: id, destination: destination, title: title)
            try encoder.encode(listing).write(
                to: draft.appending(path: "listing.plist"), options: .completeFileProtection)
            try encoder.encode(self).write(
                to: draft.appending(path: "content.plist"), options: .completeFileProtection)
            try FileManager.default.moveItem(at: draft, to: folder.appending(path: id.uuidString))
        }
    }
#endif
