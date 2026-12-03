import Foundation

struct AgentWeChat {
    static let accountKey = "wechat-agent-account"
    static let tokenKey = "wechat-agent-read-token"

    struct Event: Decodable {
        struct Payload: Decodable {
            let origin: String?
            let direction: String?
            let threadId: String?
            let messageId: String?
            let state: String?
            let authentication: String?
        }
        let kind: String
        let createdAt: String
        let data: Payload

        func incoming(after boundary: Date) -> (thread: String, id: String)? {
            guard kind == "message.committed", data.origin == "live", data.direction == "incoming",
                  let occurred = AgentWeChat.date(createdAt), occurred > boundary,
                  let thread = data.threadId, let id = data.messageId,
                  AgentWeChat.validPathPart(thread), AgentWeChat.validPathPart(id),
                  !thread.hasPrefix("gh_"), thread != "filehelper"
            else { return nil }
            return (thread, id)
        }
    }

    struct Message: Decodable {
        let id: String
        let threadId: String
        let direction: String?
        let createdAt: String?
        let type: Int
        let body: String?

        func observation(account: String, thread: String, id: String, after boundary: Date, now: Date) -> MemoryItem? {
            guard self.id == id, threadId == thread, direction == "incoming", type == 1,
                  let sent = createdAt.flatMap(AgentWeChat.date), sent > boundary, sent <= now,
                  let body, !body.isEmpty, body.utf8.count <= 4096,
                  body.range(of: "验证码|verification code|one.time password|sk-ant-|sk-proj-|\\b[0-9]{6,8}\\b",
                             options: [.regularExpression, .caseInsensitive]) == nil
            else { return nil }
            let tags = Motifs.identify(body, ownText: false)
            let kind = thread.hasSuffix("@chatroom") ? "wechat-agent-group" : "wechat-agent-direct"
            return MemoryItem(id: digest("wechat-agent-v1|\(account)|\(id)"),
                              source: MemorySource.wechatAgent.rawValue, time: sent, tags: tags, kind: kind)
        }
    }

    private struct Thread: Decodable {
        struct Classification: Decodable { let category: String; let namespace: String }
        let kind: String
        let classification: Classification?
    }
    private struct Account: Decodable { let authenticated: Bool }

    enum ConnectionError: Error { case unauthorized, unavailable }
    private final class LocalOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func validAccount(_ value: String) -> Bool {
        (1...96).contains(value.utf8.count) && value.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
    }

    static func validToken(_ value: String) -> Bool {
        (32...1024).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func validPathPart(_ value: String) -> Bool {
        (1...1024).contains(value.utf8.count) && value.range(of: "^[A-Za-z0-9_@.-]+$", options: .regularExpression) != nil
            && value != "." && value != ".."
    }

    private static func date(_ value: String) -> Date? {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = format.date(from: value) { return date }
        format.formatOptions = .withInternetDateTime
        return format.date(from: value)
    }

    static func listen(account: String, token: String, authorizedAt: Date,
                       ready: @MainActor () -> Void, receive: @MainActor (MemoryItem) throws -> Void) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        let session = URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard validAccount(account), validToken(token) else { throw ConnectionError.unauthorized }
        let root = "http://127.0.0.1:6174/v1/accounts/\(account)"
        func get(_ suffix: String) -> URLRequest {
            var request = URLRequest(url: URL(string: root + suffix)!)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            return request
        }
        func check(_ response: URLResponse) throws {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 || status == 403 { throw ConnectionError.unauthorized }
            guard status == 200 else { throw ConnectionError.unavailable }
        }

        let decoder = JSONDecoder()
        let (accountData, accountResponse) = try await session.data(for: get(""))
        try check(accountResponse)
        let connectedAccount = try decoder.decode(Account.self, from: accountData)
        guard connectedAccount.authenticated else { throw ConnectionError.unauthorized }
        let (stream, response) = try await session.bytes(for: get("/events/stream?newest=true"))
        try check(response)
        guard response.mimeType == "text/event-stream" else { throw ConnectionError.unavailable }
        let boundary = max(authorizedAt, Date.now)
        await ready()
        for try await line in stream.lines {
            try Task.checkCancellation()
            if line == "event: error" { throw ConnectionError.unavailable }
            guard line.hasPrefix("data: "), line.utf8.count <= 8192,
                  let event = try? decoder.decode(Event.self, from: Data(line.dropFirst(6).utf8))
            else { continue }
            if event.kind == "account.connection" && event.data.state == "auth_required"
                || event.kind == "account.updated" && event.data.authentication == "logged_out" {
                throw ConnectionError.unauthorized
            }
            if event.kind == "account.push" && event.data.state == "reconnecting" { break }
            guard let candidate = event.incoming(after: boundary) else { continue }
            if !candidate.thread.hasSuffix("@chatroom") {
                let (data, response) = try await session.data(for: get("/threads/" + candidate.thread))
                if (response as? HTTPURLResponse)?.statusCode == 404 { continue }
                try check(response)
                guard data.count <= 128_000,
                      let thread = try? decoder.decode(Thread.self, from: data),
                      thread.kind == "direct", thread.classification?.category == "unknown",
                      thread.classification?.namespace == "wechat"
                else { continue }
            }
            let (data, response) = try await session.data(for: get("/messages/" + candidate.id))
            if (response as? HTTPURLResponse)?.statusCode == 404 { continue }
            try check(response)
            guard data.count <= 128_000, let message = try? decoder.decode(Message.self, from: data),
                  let memory = message.observation(account: account, thread: candidate.thread, id: candidate.id,
                                                   after: boundary, now: .now)
            else { continue }
            try Task.checkCancellation()
            try await receive(memory)
        }
    }
}
