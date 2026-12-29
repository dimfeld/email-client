import Foundation
import Network
import Observation
import Security

private struct SavedServer: Codable {
    let connection: Connection
    let cacheID: UUID

    var folder: URL {
        URL.applicationSupportDirectory.appending(path: "EmailCheck").appending(path: cacheID.uuidString)
    }
    var database: URL { folder.appending(path: "mail.sqlite") }
}

private enum Credentials {
    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            let description = SecCopyErrorMessageString(status, nil) as String? ?? "Error \(status)"
            return "Cannot access the Email Check token in Keychain. \(description)"
        }
    }

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Bundle.main.bundleIdentifier ?? "com.dimfeld.EmailCheck",
            kSecAttrAccount as String: "Email Check server",
        ]
    }

    static func read() throws -> SavedServer? {
        var query = self.query
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw Failure(status: status)
        }
        return try JSONDecoder().decode(SavedServer.self, from: data)
    }

    static func save(_ server: SavedServer) throws {
        var item = query
        let data = try JSONEncoder().encode(server)
        item[kSecValueData as String] = data
        #if os(iOS)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}

@Observable @MainActor
final class AppSession {
    static let shared = AppSession()
    private var server: SavedServer?
    private var restoreTask: Task<Void, Never>?
    private(set) var mailbox: Mailbox?
    private(set) var restoring = true
    private(set) var restoreError: String?
    var route: AppRoute?
    var address: String { server?.connection.address.url.absoluteString ?? "" }

    func restore() async {
        if let restoreTask {
            await restoreTask.value
            return
        }
        guard mailbox == nil else { return }
        let task = Task { await loadSavedServer() }
        restoreTask = task
        await task.value
        restoreTask = nil
    }

    private func loadSavedServer() async {
        restoring = true
        restoreError = nil
        defer { restoring = false }
        try? FileManager.default.removeItem(at: Self.previewFolder)
        do {
            guard let server = try Credentials.read() else { return }
            #if os(iOS)
                // Upgrade credentials saved before background refresh was available.
                try? Credentials.save(server)
            #endif
            self.server = server
            await ApplePush.shared.activate(server.connection)
            let cache = try MailCache(url: server.database, serverId: server.connection.serverId)
            mailbox = try await Mailbox(cache: cache, service: ServerAPI(connection: server.connection))
        } catch {
            restoreError = error.localizedDescription
        }
    }

    func connect(address: String, token: String) async throws {
        let address = try ServerAddress(address: address, token: token)
        let connection = try await ServerAPI.connect(address)
        if let server {
            guard connection.serverId == server.connection.serverId else { throw MailError.wrongServer }
        }
        guard mailbox?.busy != true else { throw MailError.busy }
        let saved = SavedServer(connection: connection, cacheID: server?.cacheID ?? UUID())
        let cache = try MailCache(url: saved.database, serverId: connection.serverId)
        let box = try await Mailbox(cache: cache, service: ServerAPI(connection: connection))
        try Credentials.save(saved)
        mailbox?.stop()
        server = saved
        mailbox = box
        await ApplePush.shared.activate(saved.connection)
    }

    func disconnect() async throws {
        guard mailbox?.busy != true else { throw MailError.busy }
        if ApplePush.shared.busy { throw MailError.busy }
        if ApplePush.shared.enabled { try await ApplePush.shared.disable() }
        await ApplePush.shared.activate(nil)
        if let server, FileManager.default.fileExists(atPath: server.folder.path) {
            try FileManager.default.removeItem(at: server.folder)
        }
        mailbox?.stop()
        mailbox = nil
        SavedMailSpotlight.shared.update(nil)
        try? FileManager.default.removeItem(at: Self.previewFolder)
        try Credentials.remove()
        server = nil
        restoreError = nil
    }

    static var previewFolder: URL { URL.temporaryDirectory.appending(path: "EmailCheckPreviews") }

    #if os(iOS)
        private func sharedFileURL(kind: Organizer, id: Int, createdAt: String) -> URL? {
            let version = Data(createdAt.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
            return server?.folder.appending(path: "Shared Files").appending(path: kind.rawValue)
                .appending(path: "\(id)-\(version).plist")
        }

        func saveSharedFiles(_ files: [SharedDrop.File], kind: Organizer, id: Int, createdAt: String) throws {
            guard let url = sharedFileURL(kind: kind, id: id, createdAt: createdAt)
            else { throw IntegrationError.noConnection }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(files).write(to: url, options: [.atomic, .completeFileProtection])
        }

        func sharedFiles(kind: Organizer, id: Int, createdAt: String) -> [SharedDrop.File] {
            guard let url = sharedFileURL(kind: kind, id: id, createdAt: createdAt), let bytes = try? Data(contentsOf: url)
            else { return [] }
            return (try? PropertyListDecoder().decode([SharedDrop.File].self, from: bytes)) ?? []
        }

        func removeSharedFiles(kind: Organizer, id: Int, createdAt: String) {
            if let url = sharedFileURL(kind: kind, id: id, createdAt: createdAt) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    #endif

    static func preview(_ data: Data, filename: String) throws -> URL {
        let folder = previewFolder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appending(component: attachmentFilename(filename))
        try data.write(to: path, options: .atomic)
        return path
    }

    static func attachmentFilename(_ filename: String) -> String {
        let name = filename.components(
            separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        ).joined(separator: "_")
        return name.isEmpty || name.hasPrefix(".") ? "Attachment" : name
    }

    #if os(macOS)
        static func saveToDownloads(_ data: Data, filename: String) throws -> URL {
            let folder = try FileManager.default.url(
                for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let name = attachmentFilename(filename)
            let stem = (name as NSString).deletingPathExtension
            let fileExtension = (name as NSString).pathExtension
            var number = 1
            var destination = folder.appending(component: name)
            while true {
                do {
                    try data.write(to: destination, options: .withoutOverwriting)
                    return destination
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    number += 1
                    destination = folder.appending(component: "\(stem) \(number)")
                    if !fileExtension.isEmpty {
                        destination.appendPathExtension(fileExtension)
                    }
                }
            }
        }
    #endif
}

enum Connectivity {
    static func changes() -> AsyncStream<Bool> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                continuation.yield(path.status == .satisfied)
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "EmailCheck.network"))
        }
    }
}
