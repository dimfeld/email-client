import Foundation

struct AvatarSource: Codable, Hashable, Sendable {
    let account: String
    let address: String

    init?(account: String, header: String) {
        let mailbox = header.lastIndex(of: "<").map { String(header[header.index(after: $0)...]) } ?? header
        guard let address = RemoteImageRules.address(mailbox) else { return nil }
        self.account = account
        self.address = address
    }
}

actor AvatarCache {
    private struct Entry {
        let data: Data?
        let expires: Date
    }

    private var cached: [AvatarSource: Entry] = [:]
    private var loading: [AvatarSource: Task<Data?, Error>] = [:]

    func image(for source: AvatarSource, service: any MailService, online: Bool) async -> Data? {
        if let entry = cached[source], !online || entry.expires > .now { return entry.data }
        guard online else { return nil }
        if let task = loading[source] { return try? await task.value }
        let task = Task { try await service.avatar(source) }
        loading[source] = task
        defer { loading[source] = nil }
        do {
            let data = try await task.value
            let lifetime: TimeInterval = data == nil ? 15 * 60 : 24 * 60 * 60
            cached[source] = Entry(data: data, expires: .now.addingTimeInterval(lifetime))
            if cached.count > 256, let oldest = cached.min(by: { $0.value.expires < $1.value.expires }) {
                cached.removeValue(forKey: oldest.key)
            }
            return data
        } catch { return cached[source]?.data }
    }
}
