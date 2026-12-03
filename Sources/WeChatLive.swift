import ApplicationServices
import AppKit

struct WeChatLiveWatermark {
    private var pid: pid_t?
    private var authorization: Date?
    private var onlineSince: Date?
    private var lastPoll: Date?

    mutating func reset() {
        self = Self()
    }

    mutating func boundary(pid: pid_t, authorizedAt: Date, now: Date) -> Date? {
        defer { lastPoll = now }
        guard self.pid == pid, authorization == authorizedAt, let onlineSince, let lastPoll,
              now >= lastPoll, now.timeIntervalSince(lastPoll) <= 24 else {
            self.pid = pid
            authorization = authorizedAt
            onlineSince = now
            return nil
        }
        return max(onlineSince, authorizedAt)
    }
}

enum WeChatPreview {
    static let kind = "wechat-live-preview"

    static func observation(sessionID: String, title: String, after boundary: Date, now: Date,
                            calendar: Calendar = .current) -> MemoryItem? {
        let lines = title.split(whereSeparator: \.isNewline)
        guard lines.count >= 3, let stamp = lines.last,
              let date = currentDayTime(stamp, now: now, calendar: calendar),
              date > boundary, date <= now else { return nil }

        let preview = lines.dropFirst().dropLast().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preview.isEmpty, preview.utf8.count <= 4096,
              preview.range(of: "\\[[^\\]]{1,24}\\]|验证码|verification code|one.time password|sk-ant-|sk-proj-", options: [.regularExpression, .caseInsensitive]) == nil
        else { return nil }
        let tags = Motifs.identify(preview, ownText: false)
        let id = digest("wechat-live-v1|\(sessionID)|\(Int(date.timeIntervalSince1970))|\(digest(preview))")
        return MemoryItem(id: id, source: "wechat", time: date, tags: tags, kind: kind)
    }

    private static func currentDayTime(_ label: Substring, now: Date, calendar: Calendar) -> Date? {
        var time = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if time.hasPrefix("今天") {
            time = time.dropFirst(2).trimmingCharacters(in: .whitespaces)
        }
        var halfDay: String?
        for marker in ["上午", "下午"] where time.hasPrefix(marker) {
            halfDay = marker == "上午" ? "AM" : "PM"
            time = time.dropFirst(2).trimmingCharacters(in: .whitespaces)
        }
        if halfDay == nil {
            for marker in ["AM", "PM"] where time.uppercased().hasSuffix(" " + marker) {
                halfDay = marker
                time = time.dropLast(3).trimmingCharacters(in: .whitespaces)
            }
        }
        let parts = time.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
              parts.joined().utf8.allSatisfy({ (48...57).contains($0) }),
              var hour = Int(parts[0]), let minute = Int(parts[1]), (0..<24).contains(hour), (0..<60).contains(minute)
        else { return nil }
        if let halfDay {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (halfDay == "PM" ? 12 : 0)
        }
        var date = calendar.dateComponents([.year, .month, .day], from: now)
        date.hour = hour
        date.minute = minute
        date.second = 0
        guard let value = calendar.date(from: date), calendar.component(.hour, from: value) == hour else { return nil }
        return value
    }
}

actor WeChatLiveSource {
    private var watermark = WeChatLiveWatermark()
    private var seen = Set<String>()
    private var day: Date?

    func acknowledge(_ items: [MemoryItem]) {
        seen.formUnion(items.map(\.id))
    }

    func poll(authorizedAt: Date, now: Date = .now) -> Feed {
        guard !Task.isCancelled, AXIsProcessTrusted() else {
            watermark.reset()
            return Feed("wechat", .denied)
        }
        guard let client = NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.xinWeChat").first else {
            watermark.reset()
            return Feed("wechat", .unavailable)
        }
        let app = AXUIElementCreateApplication(client.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.20)
        let found = sessionRows(of: app)
        guard !found.isEmpty else {
            watermark.reset()
            return Feed("wechat", .unavailable)
        }

        let today = Calendar.current.startOfDay(for: now)
        if day != today { seen.removeAll(); day = today }
        guard let after = watermark.boundary(pid: client.processIdentifier, authorizedAt: authorizedAt, now: now) else {
            return Feed("wechat", .limited)
        }
        let grouped = Dictionary(grouping: found, by: { $0.0 })
        var items: [MemoryItem] = []
        for (sessionID, rows) in grouped where rows.count == 1 && !Task.isCancelled {
            guard let title = attribute(rows[0].1, kAXTitleAttribute) as? String,
                  let item = WeChatPreview.observation(sessionID: sessionID, title: title, after: after, now: now),
                  !seen.contains(item.id) else { continue }
            items.append(item)
        }
        return Feed("wechat", .limited, items)
    }

    private func sessionRows(of app: AXUIElement) -> [(String, AXUIElement)] {
        let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var queue = windows.prefix(3).map { ($0, 0) }
        var inspected = Set<AXUIElement>()
        var rows: [(String, AXUIElement)] = []
        var cursor = 0
        while cursor < queue.count, cursor < 200, !Task.isCancelled {
            let (element, depth) = queue[cursor]
            cursor += 1
            guard inspected.insert(element).inserted else { continue }
            let identifier = attribute(element, kAXIdentifierAttribute) as? String ?? ""
            if identifier.hasPrefix("session_item_") {
                rows.append((identifier, element))
                continue
            }
            if identifier == "chat_message_list" { continue }
            if depth < 8 {
                let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
                queue += children.prefix(55).map { ($0, depth + 1) }
            }
        }
        return rows
    }

    private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, key as CFString, &result)
        return error == .success ? result : nil
    }
}
