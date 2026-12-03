import AppKit
import SwiftUI

@MainActor struct PrivacySettings: View {
    let engine: Engine
    @State private var selected: MemorySource? = .mac
    @State private var policy = SourcePolicy()
    @State private var records: [MemoryItem] = []
    @State private var visibleCount = 60
    @State private var working = false
    @State private var message = ""
    @State private var deletion: Deletion?
    @State private var agentAccount = ""
    @State private var agentToken = ""

    private enum Deletion: Identifiable {
        case record(MemorySource, String)
        case source(MemorySource)

        var id: String {
            switch self {
            case .record(_, let id): return id
            case .source(let source): return source.rawValue
            }
        }

        var title: String {
            switch self {
            case .record: return "删除这条记忆？"
            case .source(let source): return "清空\(source.title)的记忆？"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: $selected) {
                ForEach(MemorySource.allCases) { source in
                    HStack {
                        Text(source.title)
                        Spacer()
                        Text(policy.enabled.contains(source) ? "已开启" : "已暂停")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(source)
                    .accessibilityIdentifier("privacy-source-\(source.id)")
                }
            }
            .frame(width: 185)
            Divider()
            if let selected {
                detail(selected)
            }
        }
        .frame(width: 700, height: 580)
        .onAppear {
            agentAccount = (try? engine.agentWeChatAccount()) ?? ""
            refresh()
        }
        .onChange(of: selected) { _, _ in
            visibleCount = 60
            message = ""
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .alert(item: $deletion) { action in
            Alert(title: Text(action.title),
                  message: Text("删除间响保存的内容，并取消依赖这些记忆的待播作品。源文件、照片和聊天留在原应用。"),
                  primaryButton: .destructive(Text("删除")) { forget(action) },
                  secondaryButton: .cancel(Text("保留")))
        }
    }

    private func detail(_ source: MemorySource) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(source.title).font(.title2)
            Text(source.summary)
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if source == .wechatAgent { agentWeChatConnection }
            Toggle("允许读取", isOn: Binding(
                get: { policy.enabled.contains(source) },
                set: { setAccess(source, enabled: $0) }))
                .toggleStyle(.switch)
                .disabled(working)
                .accessibilityIdentifier("privacy-toggle-\(source.id)")
            if source.requiresSystemPermission {
                let page = source == .wechat ? "系统设置 → 隐私与安全性 → 辅助功能" : "系统设置 → 隐私与安全性"
                let text = Sources.systemAllows(source) ? "系统权限已开放，可在「\(page)」撤销。"
                    : "系统权限尚未开放，请在「\(page)」授权。"
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
            if source == .wechat, policy.wechatAuthorizedAt != nil {
                TimelineView(.periodic(from: .now, by: 3)) { _ in
                    Text(wechatStatusText).font(.callout).foregroundStyle(.secondary)
                }
            }
            Text("暂停会停止读取和使用已有线索，并取消依赖该来源的待播。已保存记忆可以在这里查看或删除。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Text("已保存记忆（\(records.count)）").font(.headline)
                    .accessibilityIdentifier("privacy-memory-count")
                Spacer()
                if source == .wechat || source == .wechatAgent { Button("刷新列表", action: refresh) }
                Button("清空该渠道…", role: .destructive) { deletion = .source(source) }
                    .disabled(working || records.isEmpty)
                    .accessibilityIdentifier("privacy-clear-\(source.id)")
            }
            if records.isEmpty {
                Spacer()
                Text("此渠道还没有保存的记忆。")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(Array(records.prefix(visibleCount)), id: \.id) { record in
                            memoryRow(record, source: source)
                            Divider()
                        }
                        if visibleCount < records.count {
                            Button("载入更多") { visibleCount += 60 }
                        }
                    }
                }
            }
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary) }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var agentWeChatConnection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("请先启动你自己的本机 Agent WeChat，使用单独的 read 令牌。")
                .font(.callout).foregroundStyle(.secondary)
            TextField("账号 ID 或别名", text: $agentAccount)
            HStack {
                SecureField("Agent WeChat 只读令牌", text: $agentToken)
                Button("保存连接") {
                    do {
                        try engine.configureAgentWeChat(account: agentAccount.trimmingCharacters(in: .whitespacesAndNewlines),
                                                       token: agentToken.trimmingCharacters(in: .whitespacesAndNewlines))
                        agentToken = ""
                        message = "连接已保存，可以开启读取。"
                        refresh()
                    } catch { message = error.localizedDescription }
                }
                .disabled(agentToken.isEmpty || agentAccount.isEmpty || working)
            }
            TimelineView(.periodic(from: .now, by: 3)) { _ in
                let status = engine.agentWeChatStatus
                let text = status == .limited ? "已订阅新消息，跳过补收。"
                    : status == .denied ? "令牌不可用，读取已暂停。"
                    : status == .unavailable ? "等待本机服务或重连。"
                    : status == .empty ? "正在连接本机服务。" : "读取已暂停。"
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
        }
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in
            if engine.agentWeChatStatus == .denied && policy.enabled.contains(.wechatAgent) { refresh() }
        }
    }

    private func memoryRow(_ record: MemoryItem, source: MemorySource) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                if let title = record.listening?.title, !title.isEmpty {
                    Text(title)
                    if let artists = record.listening?.artists, !artists.isEmpty {
                        Text(artists.joined(separator: "、")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(record.time.formatted(date: .abbreviated, time: .shortened)).font(.callout)
                Text(record.tags.map { Self.labels[$0] ?? $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            Button("删除…", role: .destructive) { deletion = .record(source, record.id) }
                .disabled(working)
                .accessibilityLabel("删除这条记忆")
                .accessibilityIdentifier("privacy-delete-memory")
        }
    }

    private static let labels: [String: String] = [
        "focus": "专注", "building": "创作与制作", "connection": "交流", "rest": "休息", "transition": "变化",
        "anticipation": "期待", "strain": "紧张或疲惫", "relief": "放松", "movement": "出行", "nature": "自然",
        "inside": "室内", "outside": "户外", "night": "夜间", "daylight": "白天", "music": "音乐",
        "steady-listening": "常规时长", "varied-listening": "其他时长", "study": "学习", "unresolved": "尚未确定",
        "quiet": "安静", "warmth": "温暖", "unclear": "未归类", "scheduled": "日程", "vehicle": "车辆"
    ]

    private var wechatStatusText: String {
        switch engine.wechatStatus {
        case .limited: return "正在监听会话列表上可识别的新文字预览。"
        case .unavailable: return "等待微信登录并显示会话列表。"
        case .denied: return "辅助功能权限不可用，已暂停。"
        default: return "正在建立新消息监听。"
        }
    }

    private func refresh() {
        do {
            policy = try engine.sourcePolicy()
            if policy.wechatAuthorizedAt == nil { policy.enabled.remove(.wechat) }
            if let selected { records = try engine.memories(for: selected) }
            else { records = [] }
        } catch {
            message = error.localizedDescription
        }
    }

    private func setAccess(_ source: MemorySource, enabled: Bool) {
        if !enabled {
            do {
                let canceled = try engine.changeSource(source, .pause)
                message = canceled ? "读取已暂停，相关待播作品已取消。" : "读取已暂停。"
            } catch { message = error.localizedDescription }
            refresh()
            return
        }
        working = true
        Task {
            defer { working = false; refresh() }
            do {
                guard try await engine.sources.requestSystemAccess(for: source) else {
                    message = "系统未开放访问，此渠道保持暂停。"
                    return
                }
                try engine.changeSource(source, .allow)
                message = "已允许读取\(source.title)。"
            } catch { message = error.localizedDescription }
        }
    }

    private func forget(_ action: Deletion) {
        do {
            let canceled: Bool
            switch action {
            case .record(let source, let id): canceled = try engine.changeSource(source, .forgetRecord(id))
            case .source(let source): canceled = try engine.changeSource(source, .forgetAll)
            }
            message = canceled ? "记忆已删除，相关待播作品已取消。" : "记忆已删除。"
        } catch { message = error.localizedDescription }
        refresh()
    }
}
