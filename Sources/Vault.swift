import Foundation
import CryptoKit
import Security
import LocalAuthentication
import SQLite3

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum Secrets {
    static let service = "studio.jianxiang.local"
    static func read(_ account: String, allowPrompt: Bool = false, from serviceName: String = service) -> Data? {
        var result: CFTypeRef?
        let context = LAContext()
        context.interactionNotAllowed = !allowPrompt
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName, kSecAttrAccount as String: account,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context]
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }
    static func save(_ bytes: Data, _ account: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData as String] = bytes
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
                throw Failure("钥匙串保存失败")
            }
        } else if status != errSecSuccess { throw Failure("钥匙串更新失败") }
    }
    static func encryptionKey(existingDatabase: Bool) throws -> SymmetricKey {
        if let saved = read("vault-v1", allowPrompt: existingDatabase), saved.count == 32 {
            return SymmetricKey(data: saved)
        }
        guard !existingDatabase else { throw Failure("钥匙串中的记忆库密钥暂不可用") }
        let key = SymmetricKey(size: .bits256)
        try save(key.withUnsafeBytes { Data($0) }, "vault-v1")
        return key
    }
    static let claudeFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/BetweenNotes/anthropic.key")

    static func claude() -> String? {
        let fd = open(claudeFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            return errno == ENOENT ? read("claude-v1").flatMap { String(data: $0, encoding: .utf8) } : nil
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
              (1...512).contains(info.st_size),
              let data = try? handle.read(upToCount: 513),
              let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.hasPrefix("sk-ant-") else { return nil }
        return value
    }

    static let cueSpoolStabilityPreference = "useCueSpoolStability"
    static var usesCueSpoolStability: Bool { UserDefaults.standard.bool(forKey: cueSpoolStabilityPreference) }

    static func stability(allowPrompt: Bool = false) -> String? {
        if usesCueSpoolStability { return cueSpoolStability(allowPrompt: allowPrompt) }
        return read("stability-v1", allowPrompt: allowPrompt).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func cueSpoolStability(allowPrompt: Bool) -> String? {
        read("Stability", allowPrompt: allowPrompt, from: "local.bgm-workbench.stability")
            .flatMap { String(data: $0, encoding: .utf8) }
    }

    static func saveClaude(_ value: String) throws {
        var info = stat()
        guard lstat(claudeFile.path, &info) == 0 else {
            guard errno == ENOENT else { throw Failure("无法访问本机 Claude 配置") }
            try save(Data(value.utf8), "claude-v1")
            return
        }
        let temporary = claudeFile.deletingLastPathComponent().appendingPathComponent(".claude-" + UUID().uuidString)
        let bytes = Data((value + "\n").utf8)
        guard FileManager.default.createFile(atPath: temporary.path, contents: bytes,
                                              attributes: [.posixPermissions: 0o600]) else {
            throw Failure("无法保存本机 Claude 配置")
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard rename(temporary.path, claudeFile.path) == 0 else { throw Failure("无法更新本机 Claude 配置") }
    }
}

struct Trace: Sendable {
    let file: URL
    func record(_ phase: String, _ fields: [String: String] = [:]) {
        var row = fields
        row["timeUTC"] = ISO8601DateFormatter().string(from: Date())
        row["phase"] = phase
        guard let json = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        var line = json
        line.append(10)
        let fd = open(file.path, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
}

struct ListeningIdentity: Codable, Sendable {
    let title: String?
    let artists: [String]
}

struct MemoryItem: Codable, Sendable {
    let id: String
    let source: String
    let time: Date
    let tags: [String]
    let kind: String
    let reference: String?
    let listening: ListeningIdentity?

    init(id: String, source: String, time: Date, tags: [String], kind: String, reference: String? = nil,
         listening: ListeningIdentity? = nil) {
        self.id = id
        self.source = source
        self.time = time
        self.tags = tags
        self.kind = kind
        self.reference = reference
        self.listening = listening
    }
}

func digest(_ input: String) -> String {
    SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
}

@MainActor final class Vault {
    private let db: OpaquePointer
    private let key: SymmetricKey
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL, key: SymmetricKey) throws {
        self.key = key
        var connection: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let connection else {
            if let connection { sqlite3_close(connection) }
            throw Failure("无法打开本机记忆库")
        }
        db = connection
        _ = chmod(url.path, 0o600)
        sqlite3_busy_timeout(db, 2500)
        do {
            try run("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA temp_store=MEMORY; PRAGMA secure_delete=ON; CREATE TABLE IF NOT EXISTS values_v1(k TEXT PRIMARY KEY, body BLOB NOT NULL); CREATE TABLE IF NOT EXISTS events_v1(k TEXT PRIMARY KEY, stamp REAL NOT NULL, body BLOB NOT NULL); CREATE INDEX IF NOT EXISTS events_v1_stamp ON events_v1(stamp); CREATE TABLE IF NOT EXISTS forgotten_v1(k TEXT PRIMARY KEY);")
        } catch {
            sqlite3_close(db)
            throw error
        }
    }

    func close() { sqlite3_close(db) }

    func get<T: Decodable>(_ name: String, as type: T.Type = T.self) throws -> T? {
        let s = try statement("SELECT body FROM values_v1 WHERE k=?")
        defer { sqlite3_finalize(s) }
        try check(sqlite3_bind_text(s, 1, name, -1, transient))
        let result = sqlite3_step(s)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw Failure("读取本机设置失败") }
        return try read(s, type)
    }

    func set<T: Encodable>(_ name: String, _ value: T) throws {
        let s = try statement("INSERT INTO values_v1 VALUES(?,?) ON CONFLICT(k) DO UPDATE SET body=excluded.body")
        defer { sqlite3_finalize(s) }
        try bind(s, name, value)
        guard sqlite3_step(s) == SQLITE_DONE else { throw Failure("保存本机设置失败") }
    }

    func transaction<T>(_ action: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let value = try action()
            try run("COMMIT")
            return value
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func valueKeys(prefix: String) throws -> [String] {
        let s = try statement("SELECT k FROM values_v1 WHERE k LIKE ?")
        defer { sqlite3_finalize(s) }
        try check(sqlite3_bind_text(s, 1, prefix + "%", -1, transient))
        var keys: [String] = []
        while true {
            let code = sqlite3_step(s)
            if code == SQLITE_DONE { return keys }
            guard code == SQLITE_ROW, let key = sqlite3_column_text(s, 0) else { throw Failure("无法列出本机记录") }
            keys.append(String(cString: key))
        }
    }

    func removeValue(_ name: String) throws {
        let s = try statement("DELETE FROM values_v1 WHERE k=?")
        defer { sqlite3_finalize(s) }
        try check(sqlite3_bind_text(s, 1, name, -1, transient))
        guard sqlite3_step(s) == SQLITE_DONE else { throw Failure("无法移除本机摘要") }
    }

    func forget(_ ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        let mark = try statement("INSERT OR IGNORE INTO forgotten_v1(k) VALUES(?)")
        defer { sqlite3_finalize(mark) }
        let remove = try statement("DELETE FROM events_v1 WHERE k=?")
        defer { sqlite3_finalize(remove) }
        for id in ids {
            for s in [mark, remove] {
                sqlite3_reset(s)
                try check(sqlite3_bind_text(s, 1, id, -1, transient))
                guard sqlite3_step(s) == SQLITE_DONE else { throw Failure("无法删除本机记忆") }
            }
        }
    }

    func append(_ items: [MemoryItem], checkpoint: IngestCheckpoint? = nil) throws {
        if items.isEmpty && checkpoint == nil { return }
        try transaction {
            let s = try statement("""
                INSERT OR IGNORE INTO events_v1(k,body,stamp)
                SELECT ?1,?2,?3 WHERE NOT EXISTS (SELECT 1 FROM forgotten_v1 WHERE k=?1)
                """)
            defer { sqlite3_finalize(s) }
            for item in items {
                sqlite3_reset(s)
                sqlite3_clear_bindings(s)
                try bind(s, item.id, item)
                try check(sqlite3_bind_double(s, 3, item.time.timeIntervalSince1970))
                guard sqlite3_step(s) == SQLITE_DONE else { throw Failure("写入本机记忆失败") }
                if sqlite3_changes(db) == 0, item.listening != nil {
                    try enrichListening(item)
                }
            }
            if let checkpoint { try set("ingest-180-v1", checkpoint) }
        }
    }

    private func enrichListening(_ item: MemoryItem) throws {
        let query = try statement("SELECT body FROM events_v1 WHERE k=?")
        defer { sqlite3_finalize(query) }
        try check(sqlite3_bind_text(query, 1, item.id, -1, transient))
        guard sqlite3_step(query) == SQLITE_ROW, try read(query, MemoryItem.self).listening == nil else { return }
        let update = try statement("UPDATE events_v1 SET body=?2 WHERE k=?1")
        defer { sqlite3_finalize(update) }
        try bind(update, item.id, item)
        guard sqlite3_step(update) == SQLITE_DONE else { throw Failure("无法更新本机曲目线索") }
    }

    func recent(after: Date, limit: Int = -1) throws -> [MemoryItem] {
        let s = try statement("SELECT body FROM events_v1 WHERE stamp>=? ORDER BY stamp DESC LIMIT ?")
        defer { sqlite3_finalize(s) }
        try check(sqlite3_bind_double(s, 1, after.timeIntervalSince1970))
        try check(sqlite3_bind_int(s, 2, Int32(limit)))
        var list: [MemoryItem] = []
        while true {
            let code = sqlite3_step(s)
            if code == SQLITE_DONE { return list }
            guard code == SQLITE_ROW else { throw Failure("读取本机记忆失败") }
            list.append(try read(s, MemoryItem.self))
        }
    }

    func containsAllEvidence(_ ids: Set<String>) throws -> Bool {
        guard !ids.isEmpty else { return false }
        let s = try statement("SELECT 1 FROM events_v1 WHERE k=?")
        defer { sqlite3_finalize(s) }
        for id in ids {
            sqlite3_reset(s)
            try check(sqlite3_bind_text(s, 1, id, -1, transient))
            let code = sqlite3_step(s)
            if code == SQLITE_DONE { return false }
            guard code == SQLITE_ROW else { throw Failure("无法复查作品依据") }
        }
        return true
    }

    private func read<T: Decodable>(_ s: OpaquePointer, _ type: T.Type) throws -> T {
        guard let blob = sqlite3_column_blob(s, 0) else { throw Failure("无有效加密记录") }
        let encoded = Data(bytes: blob, count: Int(sqlite3_column_bytes(s, 0)))
        let data = try AES.GCM.open(AES.GCM.SealedBox(combined: encoded), using: key)
        return try JSONDecoder().decode(type, from: data)
    }

    private func bind<T: Encodable>(_ s: OpaquePointer, _ name: String, _ value: T) throws {
        guard let sealed = try AES.GCM.seal(JSONEncoder().encode(value), using: key).combined else { throw Failure("本机记录加密失败") }
        try check(sqlite3_bind_text(s, 1, name, -1, transient))
        try check(sealed.withUnsafeBytes { sqlite3_bind_blob(s, 2, $0.baseAddress, Int32($0.count), transient) })
    }

    private func check(_ result: Int32) throws {
        guard result == SQLITE_OK else { throw Failure("本机数据库操作失败") }
    }
    private func run(_ sql: String) throws { try check(sqlite3_exec(db, sql, nil, nil, nil)) }
    private func statement(_ sql: String) throws -> OpaquePointer {
        var s: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &s, nil))
        guard let s else { throw Failure("本机查询准备失败") }
        return s
    }
}
