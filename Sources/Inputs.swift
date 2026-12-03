import AppKit
import ApplicationServices
import EventKit
import Photos
import Vision
import SQLite3

struct Inputs: Codable, Sendable {
    var files: URL?
    var ai: URL?
    var wechat: URL?
    var music: URL?
    var photos = false
    var calendar = false
    var login = false
    var days = 7
    var automatic: Bool?
}

enum MemorySource: String, CaseIterable, Codable, Identifiable, Sendable {
    case mac, ai, wechat, wechatAgent = "wechat-agent", photos, calendar, music

    var id: String { rawValue }
    var title: String {
        switch self {
        case .mac: return "Mac 文本"
        case .ai: return "AI 对话"
        case .wechat: return "微信新消息"
        case .wechatAgent: return "微信逐条（实验）"
        case .photos: return "相册"
        case .calendar: return "日历"
        case .music: return "网易云音乐"
        }
    }

    var summary: String {
        switch self {
        case .mac: return "从本机文稿、桌面、下载和间响的 Notes 目录提取文本标签。"
        case .ai: return "从本机 Codex、Claude 会话和聊天导出中提取标签。"
        case .wechat: return "经辅助功能授权后，读取 Mac 微信会话列表上可见、带明确新时间的文字预览。停留在登录页或窗口不可见时会暂停。"
        case .wechatAgent: return "从本机 Agent WeChat 订阅普通私聊和群聊的新文字。间响跳过补收事件，Agent WeChat 自身仍可能同步并保存它们。"
        case .photos: return "用本机缩略图提取场景标签。读取范围以系统相册授权为准。"
        case .calendar: return "从获授权的本机日历事件提取主题标签。"
        case .music: return "读取网易云 Mac 客户端本地可用的播放记录。"
        }
    }

    var requiresSystemPermission: Bool { self == .photos || self == .calendar || self == .wechat }
}

struct SourcePolicy: Codable, Sendable {
    static let key = "source-policy-v1"
    var enabled: Set<MemorySource> = []
    var ignoreThrough: [String: Date] = [:]
    var wechatAuthorizedAt: Date?
    var wechatAgentAuthorizedAt: Date?

    func permits(_ item: MemoryItem) -> Bool {
        guard let source = MemorySource(rawValue: item.source), enabled.contains(source) else { return false }
        return item.time > (ignoreThrough[item.source] ?? .distantPast)
    }
}

enum Motifs {
    static let affective = Set(["anticipation", "strain", "relief", "unresolved"])
    static let allowed = Set(["focus", "building", "connection", "rest", "transition", "anticipation", "strain",
        "relief", "movement", "nature", "inside", "outside", "night", "daylight", "music", "steady-listening",
        "varied-listening", "study", "unresolved", "quiet", "warmth", "unclear", "scheduled", "vehicle"])
    static let words: [(String, [String])] = [
        ("vehicle", ["汽车", "开车", "摩托车", "跑车", "automobile", "driving", "motorcycle"]),
        ("nature", ["森林", "海边", "山间", "花园", "forest", "beach", "mountain", "garden"]),
        ("study", ["复习", "论文", "阅读", "课程", "seminar", "lecture", "study", "reading", "exam"]),
        ("building", ["构建", "版本", "调试", "修改", "测试", "build", "draft", "design", "debug", "prototype"]),
        ("connection", ["见面", "聊聊", "陪伴", "聚餐", "通话", "团队", "一起", "meeting", "team", "together", "dinner"]),
        ("movement", ["散步", "走路", "出发", "旅行", "地铁", "walk", "train", "travel", "commute"]),
        ("transition", ["交稿", "结束", "开始", "交付", "搬", "submit", "finish", "complete", "launch"]),
        ("rest", ["休息", "放松", "回家", "休假", "rest", "relax", "break", "holiday"]),
        ("anticipation", ["期待", "希望", "盼", "looking forward", "hopeful", "excited"]),
        ("strain", ["焦虑", "有点累", "很累", "紧张", "担心", "stressed", "worried", "tired", "nervous"]),
        ("relief", ["松了", "松一口气", "放心了", "relieved", "relief"]),
        ("unresolved", ["还没", "来不及", "没定", "not sure", "deadline", "uncertain"])
    ]
    static func identify(_ source: String, ownText: Bool) -> [String] {
        let text = source.lowercased()
        let selected = words.filter { entry in
            (ownText || !affective.contains(entry.0)) && entry.1.contains(where: { text.contains($0) })
        }.map(\.0)
        return selected.isEmpty ? ["unclear"] : Array(selected.prefix(4))
    }
}

enum Verdict: String, Sendable { case ok, empty, denied, unavailable, limited, off }
struct Feed: Sendable {
    let name: String
    let verdict: Verdict
    let items: [MemoryItem]
    init(_ name: String, _ verdict: Verdict, _ items: [MemoryItem] = []) {
        self.name = name; self.verdict = verdict; self.items = items
    }
}

struct IngestCheckpoint: Codable, Sendable {
    struct Transcript: Codable, Sendable {
        var offset: UInt64 = 0
        var skippingOversizedRow = false
    }

    var transcripts: [String: Transcript] = [:]
    var photos: Set<String> = []
}

struct IngestBatch: Sendable {
    let feeds: [Feed]
    let checkpoint: IngestCheckpoint
    let hasBacklog: Bool
}

actor Sources {
    static let historyDays = 180
    private let calendar = EKEventStore()
    private let home = FileManager.default.homeDirectoryForCurrentUser

    nonisolated static func systemAllows(_ source: MemorySource) -> Bool {
        switch source {
        case .photos:
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            return status == .authorized || status == .limited
        case .calendar:
            return EKEventStore.authorizationStatus(for: .event) == .fullAccess
        case .wechat: return AXIsProcessTrusted()
        default:
            return true
        }
    }

    nonisolated static func visiblePhotoReferences(_ refs: Set<String>) -> Set<String> {
        guard !refs.isEmpty else { return [] }
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: return refs
        case .limited:
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(refs), options: nil)
            var visible = Set<String>()
            assets.enumerateObjects { asset, _, _ in visible.insert(asset.localIdentifier) }
            return visible
        default: return []
        }
    }

    func requestSystemAccess(for source: MemorySource) async throws -> Bool {
        if Self.systemAllows(source) { return true }
        switch source {
        case .photos:
            let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            return status == .authorized || status == .limited
        case .calendar:
            return try await calendar.requestFullAccessToEvents()
        case .wechat:
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        default:
            return true
        }
    }

    func collect(_ settings: Inputs, policy: SourcePolicy, now: Date,
                 checkpoint: IngestCheckpoint = .init()) -> IngestBatch {
        let cutoff = now.addingTimeInterval(-Double(Self.historyDays) * 86_400)
        let automatic = settings.automatic == true
        let shared = ["Documents", "Desktop", "Downloads"].map { home.appendingPathComponent($0) }
        let imports = home.appendingPathComponent("Library/Application Support/BetweenNotes/Imports")
        var checkpoint = checkpoint
        var hasBacklog = false
        let feeds = MemorySource.allCases.map { source -> Feed in
            guard !Task.isCancelled, policy.enabled.contains(source) else { return Feed(source.rawValue, .off) }
            let floor = policy.ignoreThrough[source.rawValue] ?? .distantPast
            let since = max(cutoff, floor)
            switch source {
            case .mac:
                if automatic {
                    return combine(source.rawValue, folders: [settings.files].compactMap { $0 }
                        + [imports.appendingPathComponent("Notes")] + shared, cutoff: since)
                }
                return readFiles(settings.files, source: source.rawValue, cutoff: since)
            case .ai:
                if automatic {
                    let conversations = scanAI(cutoff: since, now: now, checkpoint: &checkpoint)
                    hasBacklog = hasBacklog || conversations.pending
                    return combine(source.rawValue, folders: [settings.ai].compactMap { $0 }
                        + [imports.appendingPathComponent("AI")] + shared, cutoff: since, extra: conversations.items)
                }
                return readFiles(settings.ai, source: source.rawValue, cutoff: since)
            case .wechat:
                if automatic { return Feed(source.rawValue, .off) }
                return readFiles(settings.wechat, source: source.rawValue, cutoff: since)
            case .wechatAgent:
                return Feed(source.rawValue, .off)
            case .photos:
                guard automatic || settings.photos else { return Feed(source.rawValue, .off) }
                let (feed, pending) = readPhotos(cutoff: since, checkpoint: &checkpoint)
                hasBacklog = hasBacklog || pending
                return feed
            case .calendar:
                guard automatic || settings.calendar else { return Feed(source.rawValue, .off) }
                return readCalendar(cutoff: since, now: now)
            case .music:
                let defaultMusic = home.appendingPathComponent("Library/Application Support/com.netease.163music/Documents/storage/sqlite_storage.sqlite3")
                return readMusic(settings.music ?? (automatic ? defaultMusic : nil), cutoff: automatic ? floor : since)
            }
        }
        return IngestBatch(feeds: feeds, checkpoint: checkpoint, hasBacklog: hasBacklog)
    }

    private func combine(_ source: String, folders: [URL], cutoff: Date, extra: [MemoryItem] = []) -> Feed {
        let feeds = folders.map { readFiles($0, source: source, cutoff: cutoff) }
        var seen = Set<String>()
        let items = (feeds.flatMap(\.items) + extra).sorted { $0.time > $1.time }
            .filter { seen.insert($0.id).inserted }
        let verdict: Verdict = items.isEmpty ? (feeds.allSatisfy { $0.verdict == .unavailable } ? .unavailable : .empty)
            : source == "mac" ? .ok : .limited
        return Feed(source, verdict, items)
    }

    private struct TranscriptFile {
        let url: URL
        let updated: Date
        let size: UInt64
        let isClaude: Bool
        let key: String
    }

    private func scanAI(cutoff: Date, now: Date, checkpoint: inout IngestCheckpoint)
        -> (items: [MemoryItem], pending: Bool) {
        let manager = FileManager.default
        let codex = home.appendingPathComponent(".codex/sessions")
        let claude = home.appendingPathComponent(".claude/projects")
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy/MM/dd"
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey,
                                         .fileSizeKey, .fileResourceIdentifierKey]
        let codexFiles = (0...Self.historyDays).flatMap { offset -> [URL] in
            guard !Task.isCancelled else { return [] }
            let folder = codex.appendingPathComponent(day.string(from: now.addingTimeInterval(-Double(offset) * 86_400)))
            return (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                      options: [.skipsHiddenFiles])) ?? []
        }.filter { $0.lastPathComponent.hasPrefix("rollout-") }
        guard !Task.isCancelled else { return ([], false) }
        let projects = (try? manager.contentsOfDirectory(at: claude, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                          options: [.skipsHiddenFiles])) ?? []
        let claudeFiles = projects.flatMap { folder -> [URL] in
            guard !Task.isCancelled, let r = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  r.isDirectory == true, r.isSymbolicLink != true else { return [] }
            return (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                      options: [.skipsHiddenFiles])) ?? []
        }
        let files = (codexFiles + claudeFiles).compactMap { url -> TranscriptFile? in
            guard !Task.isCancelled, url.pathExtension == "jsonl", let r = try? url.resourceValues(forKeys: keys),
                  r.isRegularFile == true, r.isSymbolicLink != true, let size = r.fileSize, size > 0,
                  let updated = r.contentModificationDate, updated >= cutoff else { return nil }
            let inode = (try? manager.attributesOfItem(atPath: url.path)[.systemFileNumber]) ?? ""
            return TranscriptFile(url: url, updated: updated, size: UInt64(size), isClaude: url.path.hasPrefix(claude.path + "/"),
                                  key: digest(url.path + "|" + String(describing: inode)))
        }.sorted { $0.updated > $1.updated }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        let interesting = ["\"user_message\"", "\"response_item\"", "\"type\":\"user\"", "\"type\":\"assistant\""]
            .map { Data($0.utf8) }
        var budget = 96 * 1024 * 1024
        var output: [MemoryItem] = []
        var pending = false
        for file in files {
            if Task.isCancelled { break }
            var cursor = checkpoint.transcripts[file.key] ?? .init()
            if cursor.offset > file.size { cursor = .init() }
            if cursor.offset == file.size { continue }
            if budget <= 0 {
                pending = true
                break
            }
            let scanned = Self.scanTranscript(file.url, from: cursor, budget: min(budget, 24 * 1024 * 1024)) { row in
                guard interesting.contains(where: { row.range(of: $0) != nil }),
                      let entry = (try? JSONSerialization.jsonObject(with: row)) as? [String: Any],
                      let message = Self.conversationMessage(entry, claude: file.isClaude),
                      let timestamp = entry["timestamp"] as? String,
                      let date = iso.date(from: timestamp) ?? plain.date(from: timestamp),
                      date >= cutoff && date <= now else { return }
                let tags = Motifs.identify(message.text, ownText: message.authored)
                let kind = message.authored ? "author-message" : "assistant-context"
                let minute = Int(date.timeIntervalSince1970 / 60)
                let id = digest("ai-v2|\(file.key)|\(minute)|\(kind)|\(digest(message.text))")
                output.append(MemoryItem(id: id, source: "ai", time: date, tags: tags, kind: kind,
                                         reference: file.url.path + "#" + timestamp))
            }
            checkpoint.transcripts[file.key] = scanned.cursor
            budget -= scanned.bytes
            if scanned.cursor.offset < file.size && scanned.bytes >= min(budget + scanned.bytes, 24 * 1024 * 1024) { pending = true }
        }
        checkpoint.transcripts = checkpoint.transcripts.filter { key, _ in files.contains { $0.key == key } }
        return (output, pending)
    }

    static func scanTranscript(_ url: URL, from start: IngestCheckpoint.Transcript, budget: Int,
                               onRow: (Data) -> Void) -> (cursor: IngestCheckpoint.Transcript, bytes: Int) {
        guard !Task.isCancelled, let file = try? FileHandle(forReadingFrom: url) else { return (start, 0) }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: start.offset)) != nil else { return (start, 0) }
        var current = start.offset
        var completed = start.offset
        var consumed = 0
        var skipping = start.skippingOversizedRow
        var row = Data()
        while !Task.isCancelled, consumed < budget, let chunk = try? file.read(upToCount: min(256 * 1024, budget - consumed)),
              !chunk.isEmpty {
            consumed += chunk.count
            var index = chunk.startIndex
            while index < chunk.endIndex {
                let end = chunk[index...].firstIndex(of: 10) ?? chunk.endIndex
                let count = end - index
                if !skipping {
                    if row.count + count <= 2 * 1024 * 1024 { row.append(contentsOf: chunk[index..<end]) }
                    else { row.removeAll(keepingCapacity: false); skipping = true }
                }
                current += UInt64(count)
                if end == chunk.endIndex {
                    index = end
                } else {
                    if !skipping, !row.isEmpty { onRow(row) }
                    row.removeAll(keepingCapacity: true)
                    skipping = false
                    current += 1
                    completed = current
                    index = chunk.index(after: end)
                }
            }
        }
        let cursor = IngestCheckpoint.Transcript(offset: skipping ? current : completed,
                                                 skippingOversizedRow: skipping)
        return (cursor, consumed)
    }

    static func codexMessage(_ row: [String: Any]) -> String? {
        guard let message = conversationMessage(row, claude: false), message.authored else { return nil }
        return message.text
    }

    private static func conversationMessage(_ row: [String: Any], claude: Bool) -> (text: String, authored: Bool)? {
        let value: Any
        let authored: Bool
        if claude {
            guard row["isSidechain"] as? Bool != true, row["isMeta"] as? Bool != true,
                  let type = row["type"] as? String, ["user", "assistant"].contains(type),
                  let message = row["message"] as? [String: Any], let content = message["content"] else { return nil }
            authored = type == "user"
            value = content
        } else {
            guard let payload = row["payload"] as? [String: Any] else { return nil }
            if row["type"] as? String == "event_msg", payload["type"] as? String == "user_message",
               let message = payload["message"] as? String {
                value = message
                authored = true
            } else if row["type"] as? String == "response_item", payload["type"] as? String == "message",
                      let role = payload["role"] as? String, ["user", "assistant"].contains(role),
                      payload["phase"] as? String != "commentary", let parts = payload["content"] as? [[String: Any]] {
                value = parts
                authored = role == "user"
            } else { return nil }
        }
        let text = (value as? String) ?? (value as? [[String: Any]])?.compactMap { part in
            guard let type = part["type"] as? String, ["text", "input_text", "output_text"].contains(type) else { return nil }
            return part["text"] as? String
        }.joined(separator: "\n") ?? ""
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let metadata = ["# AGENTS.md", "<environment_context>", "<user_instructions>", "<send_user_message_question_reply>",
                        "<permissions instructions>", "<developer", "<agent.", "<system-reminder>"]
        guard !message.isEmpty, !metadata.contains(where: { message.hasPrefix($0) }),
              !message.contains("sk-ant-"), !message.contains("sk-proj-") else { return nil }
        return (message, authored)
    }

    private func readCalendar(cutoff: Date, now: Date) -> Feed {
        let status = EKEventStore.authorizationStatus(for: .event)
        guard status == .fullAccess else { return Feed("calendar", .denied) }
        let predicate = calendar.predicateForEvents(withStart: cutoff, end: now, calendars: nil)
        let events = calendar.events(matching: predicate).sorted { $0.startDate > $1.startDate }
        let items = events.map { event in
            var tags = Motifs.identify(event.title ?? "", ownText: false)
            tags.append("scheduled")
            let time = event.startDate ?? now
            return MemoryItem(id: digest("calendar|\(event.eventIdentifier ?? "")|\(Int(time.timeIntervalSince1970))|\(tags.joined())"),
                              source: "calendar", time: time, tags: tags, kind: "schedule-context", reference: event.eventIdentifier)
        }
        return Feed("calendar", items.isEmpty ? .empty : .ok, items)
    }
    private func readPhotos(cutoff: Date, checkpoint: inout IngestCheckpoint) -> (Feed, Bool) {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return (Feed("photos", .denied), false) }
        let p = PHFetchOptions()
        p.predicate = NSPredicate(format: "creationDate >= %@ AND (mediaType == %d OR mediaType == %d)",
                                  cutoff as NSDate, PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        p.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets = PHAsset.fetchAssets(with: p)
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.isSynchronous = true
        options.deliveryMode = .fastFormat
        let scenes: [(String, [String])] = [
            ("nature", ["water", "forest", "flower", "plant", "tree", "sea", "sky", "mountain"]),
            ("outside", ["street", "city", "building", "outdoor", "landscape"]),
            ("inside", ["interior", "room", "desk", "furniture"]),
            ("movement", ["train", "road", "vehicle", "bicycle"]),
            ("vehicle", ["automobile", "motorcycle", "vehicle", "sports_car"])]
        var list: [MemoryItem] = []
        var pending = false
        var attempted = 0
        var seen = checkpoint.photos
        assets.enumerateObjects { asset, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            let id = digest("photos|" + asset.localIdentifier)
            guard let date = asset.creationDate, !seen.contains(id) else { return }
            if attempted == 96 {
                pending = true
                stop.pointee = true
                return
            }
            attempted += 1
            var imageTags: [String] = []
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 224, height: 224),
                                                   contentMode: .aspectFit, options: options) { image, _ in
                guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
                let req = VNClassifyImageRequest()
                let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                guard (try? handler.perform([req])) != nil else { return }
                let names = (req.results ?? []).filter { $0.confidence >= 0.35 }.prefix(6).map(\.identifier)
                imageTags = scenes.filter { pair in names.contains { n in pair.1.contains(where: { n.contains($0) }) } }.map(\.0)
                if imageTags.isEmpty { imageTags = ["unclear"] }
            }
            seen.insert(id)
            guard !imageTags.isEmpty else { return }
            let kind = asset.mediaType == .video ? "video-thumbnail" : "scene"
            list.append(MemoryItem(id: id, source: "photos", time: date, tags: imageTags, kind: kind,
                                   reference: asset.localIdentifier))
        }
        checkpoint.photos = seen
        let verdict: Verdict = assets.count == 0 ? .empty : pending || list.count < attempted || status == .limited ? .limited : .ok
        return (Feed("photos", verdict, list), pending)
    }

    func readFiles(_ folder: URL?, source: String, cutoff: Date) -> Feed {
        guard !Task.isCancelled, let folder else { return Feed(source, .off) }
        let dir = folder.resolvingSymlinksInPath().standardizedFileURL
        let fields: [URLResourceKey] = [.isSymbolicLinkKey,.isRegularFileKey,.fileSizeKey,.contentModificationDateKey,
                                      .isUbiquitousItemKey,.ubiquitousItemDownloadingStatusKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:fields,
                                                                      options:[.skipsHiddenFiles,.skipsPackageDescendants]) else {
            return Feed(source, .unavailable)
        }
        let known = files.compactMap { url -> (URL, Date)? in
            guard !Task.isCancelled, let r = try? url.resourceValues(forKeys:Set(fields)), r.isRegularFile == true, r.isSymbolicLink != true,
                  let size = r.fileSize, size > 0, size <= (source == "ai" ? 48_000_000 : 4_000_000),
                  let time = r.contentModificationDate, source == "ai" || time >= cutoff,
                  r.isUbiquitousItem != true || r.ubiquitousItemDownloadingStatus == .current else { return nil }
            let ext = url.pathExtension.lowercased()
            if source == "ai" { guard ["conversations.json", "chat.json"].contains(url.lastPathComponent.lowercased()) else { return nil } }
            else if !["txt","md"].contains(ext) || url.lastPathComponent.range(of: "(key|secret|token|credential|passw|密钥|密码)", options:[.regularExpression,.caseInsensitive]) != nil { return nil }
            return (url,time)
        }.sorted { $0.1 > $1.1 }
        var items: [MemoryItem] = []
        for (url, time) in known {
            if Task.isCancelled { break }
            guard let data = try? Data(contentsOf:url) else { continue }
            if source == "ai" { items += extractAI(data, at: url, cutoff:cutoff); continue }
            guard let raw = String(data:data,encoding:.utf8) else { continue }
            let tags = Motifs.identify(raw, ownText: false)
            items.append(MemoryItem(id:digest("\(source)|\(url.path)|\(Int(time.timeIntervalSince1970))|\(digest(raw))"),
                                    source:source,time:time,tags:tags,kind:"document-context",reference:url.path))
        }
        if items.isEmpty { return Feed(source,.empty) }
        return Feed(source,source == "mac" ? .ok : .limited,items)
    }

    private func extractAI(_ data: Data, at url: URL, cutoff: Date) -> [MemoryItem] {
        guard let threads = (try? JSONSerialization.jsonObject(with:data)) as? [[String:Any]] else { return [] }
        var found: [MemoryItem] = []
        for thread in threads {
            if Task.isCancelled { break }
            var messages: [(String, Date, String)] = []
            if let mapping = thread["mapping"] as? [String:[String:Any]] {
                for node in mapping.values {
                    guard let m=node["message"] as? [String:Any],
                          (m["author"] as? [String:Any])?["role"] as? String == "user",
                          let stamp=m["create_time"] as? Double, stamp >= cutoff.timeIntervalSince1970,
                          let parts=(m["content"] as? [String:Any])?["parts"] as? [String] else { continue }
                    messages.append((m["id"] as? String ?? "",Date(timeIntervalSince1970:stamp),parts.joined(separator:" ")))
                }
            }
            if let list=thread["chat_messages"] as? [[String:Any]] {
                let date=ISO8601DateFormatter(); date.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
                let plain=ISO8601DateFormatter()
                for m in list {
                    guard m["sender"] as? String == "human", let t=m["text"] as? String,
                          let dateText=m["created_at"] as? String, let stamp=date.date(from:dateText) ?? plain.date(from:dateText),
                          stamp >= cutoff else { continue }
                    messages.append((m["uuid"] as? String ?? "",stamp,t))
                }
            }
            found += messages.map { id,time,text in
                MemoryItem(id:digest("ai|\(id.isEmpty ? digest(text) : id)|\(Int(time.timeIntervalSince1970))"),
                           source:"ai",time:time,tags:Motifs.identify(text, ownText: true),kind:"author-message",reference:url.path + "#" + id)
            }
        }
        return found.sorted { $0.time > $1.time }
    }

    func readMusic(_ path: URL?, cutoff: Date) -> Feed {
        guard !Task.isCancelled, let path else { return Feed("music", .off) }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path.path,&db,SQLITE_OPEN_READONLY,nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }; return Feed("music",.unavailable)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db,400)
        _=sqlite3_exec(db,"PRAGMA query_only=ON",nil,nil,nil)
        var s: OpaquePointer?
        let sql = "SELECT id, playtime, jsonStr FROM historyTracks WHERE playtime > 0 AND playtime >= ? ORDER BY playtime DESC"
        guard sqlite3_prepare_v2(db,sql,-1,&s,nil) == SQLITE_OK, let s else { return Feed("music",.unavailable) }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_int64(s, 1, Int64(max(0, cutoff.timeIntervalSince1970 * 1000)))
        var found:[MemoryItem]=[]
        while !Task.isCancelled, sqlite3_step(s) == SQLITE_ROW {
            guard let id=sqlite3_column_text(s,0) else { continue }
            let ms=sqlite3_column_int64(s,1)
            let raw = sqlite3_column_text(s, 2).map { Data(String(cString: $0).utf8) } ?? Data()
            let meta = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
            let d = meta?["duration"] as? Int ?? 0
            let tag = d >= 170_000 && d <= 360_000 ? "steady-listening" : "varied-listening"
            let artists = (meta?["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let track = ListeningIdentity(title: meta?["name"] as? String, artists: artists)
            found.append(MemoryItem(id: digest("music|\(String(cString:id))|\(ms)"), source: "music",
                                    time: Date(timeIntervalSince1970: Double(ms)/1000), tags: ["music", tag],
                                    kind: "listening-history", reference: path.path + "#" + String(cString:id), listening: track))
        }
        return Feed("music",found.isEmpty ? .empty : .limited,found)
    }
}
