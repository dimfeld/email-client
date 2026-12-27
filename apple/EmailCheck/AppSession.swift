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
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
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
    private var server: SavedServer?
    private(set) var mailbox: Mailbox?
    private(set) var restoring = true
    private(set) var restoreError: String?
    var address: String { server?.connection.address.url.absoluteString ?? "" }

    func restore() async {
        guard mailbox == nil else { return }
        restoring = true
        restoreError = nil
        defer { restoring = false }
        try? FileManager.default.removeItem(at: Self.previewFolder)
        do {
            guard let server = try Credentials.read() else { return }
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
        try? FileManager.default.removeItem(at: Self.previewFolder)
        try Credentials.remove()
        server = nil
        restoreError = nil
    }

    static var previewFolder: URL { URL.temporaryDirectory.appending(path: "EmailCheckPreviews") }

    static func preview(_ data: Data, filename: String) throws -> URL {
        let folder = previewFolder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = filename.components(
            separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        ).joined(separator: "_")
        let path = folder.appending(component: name.isEmpty || name.hasPrefix(".") ? "Attachment" : name)
        try data.write(to: path, options: .atomic)
        return path
    }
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
