import Intents
import UIKit
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var delivery: Delivery?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        let content = request.content
        let job = Delivery(content: content, complete: contentHandler)
        lock.withLock { delivery = job }

        guard let sender = content.userInfo["sender"] as? String,
            let account = content.userInfo["account"] as? String,
            let key = content.userInfo["key"] as? String
        else {
            job.finish()
            return
        }

        let photo = (content.userInfo["photo"] as? String).flatMap(URL.init(string:))
        Task {
            let data = await Self.photoData(photo)
            job.decorate(sender: sender, account: account, key: key, photo: data)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        lock.withLock { delivery }?.finish()
    }

    private static func photoData(_ url: URL?) async -> Data? {
        guard let url, url.scheme == "https", let host = url.host?.lowercased(),
            host == "googleusercontent.com" || host.hasSuffix(".googleusercontent.com")
        else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 4
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (bytes, response) = try await session.bytes(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                http.mimeType?.hasPrefix("image/") == true
            else { return nil }
            let limit = 192 * 1024
            var data = Data()
            for try await byte in bytes.prefix(limit + 1) { data.append(byte) }
            guard data.count <= limit, UIImage(data: data) != nil else { return nil }
            return data
        } catch { return nil }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

// The expiration callback may race the decoration task. Deliver only once.
private final class Delivery: @unchecked Sendable {
    private let content: UNNotificationContent
    private let lock = NSLock()
    private var complete: ((UNNotificationContent) -> Void)?

    init(content: UNNotificationContent, complete: @escaping (UNNotificationContent) -> Void) {
        self.content = content
        self.complete = complete
    }

    func decorate(sender: String, account: String, key: String, photo: Data?) {
        let person = INPerson(
            personHandle: INPersonHandle(value: sender, type: .emailAddress),
            nameComponents: nil, displayName: content.title,
            image: photo.map { INImage(imageData: $0) }, contactIdentifier: nil,
            customIdentifier: nil, isMe: false, suggestionType: .none)
        let recipient = INPerson(
            personHandle: INPersonHandle(value: account, type: .emailAddress),
            nameComponents: nil, displayName: nil, image: nil, contactIdentifier: nil,
            customIdentifier: nil, isMe: true, suggestionType: .none)
        let intent = INSendMessageIntent(
            recipients: [recipient], outgoingMessageType: .outgoingMessageText,
            content: content.body, speakableGroupName: nil, conversationIdentifier: account + "/" + key,
            serviceName: nil, sender: person, attachments: nil)
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.donate(completion: nil)
        finish(try? content.updating(from: intent))
    }

    func finish(_ updated: UNNotificationContent? = nil) {
        let handler = lock.withLock {
            defer { complete = nil }
            return complete
        }
        handler?(updated ?? content)
    }
}
