import AppKit
import CryptoKit
import ServiceManagement
import SwiftUI

@MainActor struct Setup: View {
    let log: Trace
    let start: (Inputs) throws -> Void
    let preview: (Inputs) async throws -> URL
    let manageSources: () -> Void
    @State private var inputs = Inputs(automatic: true)
    @State private var key = ""
    @State private var verifying = false
    @State private var verified = Secrets.claude() != nil
    @State private var stabilityKey = ""
    @State private var usingCueSpool = Secrets.usesCueSpoolStability
    @State private var stabilityVerified = Secrets.usesCueSpoolStability || Secrets.stability() != nil
    @State private var message = ""
    @State private var generating = false
    @State private var audio: URL?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("间响").font(.system(size: 37, weight: .light, design: .serif))
                    Text("接下来的一段时间里，有一刻会响起一首为你写的纯音乐。")
                        .font(.system(size: 15)).foregroundStyle(.secondary)
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("连接 Claude").font(.headline)
                    Text("前往 Anthropic Console 创建 API 密钥。若账户需要充值，在官方账单页购买 API 额度，再回到这里。Claude 订阅和 API 账单独立。")
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 16) {
                        Link("申请 API 密钥", destination: URL(string: "https://platform.claude.com/keys/api-keys")!)
                        Link("查看与购买 API 额度", destination: URL(string: "https://platform.claude.com/spending/billing")!)
                    }
                    HStack {
                        SecureField("粘贴 Claude API 密钥", text: $key)
                        Button(verifying ? "正在验证…" : "验证并保存") { connect() }
                            .disabled(verifying || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if verified { Label("已加载本机密钥", systemImage: "checkmark.shield").foregroundStyle(.secondary) }

                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("连接 Stable Audio").font(.headline)
                    Text("同 CueSpool 一样，由 Stable Audio 3.0 生成纯音乐。")
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 16) {
                        Link("申请 Stability API 密钥", destination: URL(string: "https://platform.stability.ai/account/keys")!)
                        Link("查看 Stability 账单", destination: StabilityMedia.creditsPage)
                    }
                    HStack {
                        SecureField("粘贴 Stability API 密钥", text: $stabilityKey)
                        Button("验证并保存") { connectStability() }
                            .disabled(verifying || stabilityKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if stabilityVerified {
                        Label(usingCueSpool ? "使用本机 CueSpool 的 Stability 账户" : "已加载 Stable Audio 密钥",
                              systemImage: "checkmark.shield").foregroundStyle(.secondary)
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 9) {
                    Text("来源与记忆").font(.headline)
                    Text("选择间响可以读取的来源，查看或删除本机保存的记忆。")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("管理来源与记忆…", action: manageSources)
                        .accessibilityIdentifier("open-privacy-settings")
                }
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    Stepper("未来 \(inputs.days) 天内出现一次", value: $inputs.days, in: 1...30)
                    Toggle("登录后继续在后台等待", isOn: $inputs.login)
                    Text("Mac 休眠时无法播放。窗口尚未结束时，唤醒后可以补播。")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("开始等待") { run(immediately: false) }
                            .accessibilityIdentifier("begin")
                        Button(generating ? "正在准备…" : "立即生成试听") { run(immediately: true) }
                            .accessibilityIdentifier("live-preview")
                            .buttonStyle(.borderedProminent)
                    }
                    .disabled(!verified || !stabilityVerified || verifying || generating)
                    if !verified || !stabilityVerified { Text("连接 Claude 和 Stable Audio 后即可开始。").font(.callout).foregroundStyle(.secondary) }
                    if !message.isEmpty { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
                    if let audio {
                        Button("在访达中显示音频") { NSWorkspace.shared.activateFileViewerSelecting([audio]) }
                    }
                }
            }
            .padding(28)
        }
        .frame(width: 585, height: 690)
    }

    private func connect() {
        let candidate = key.trimmingCharacters(in: .whitespacesAndNewlines)
        key = ""
        verifying = true
        message = ""
        Task {
            defer { verifying = false }
            do {
                try await Claude(key: candidate, log: log).verify()
                try Secrets.saveClaude(candidate)
                verified = true
                message = "连接验证通过。实际推理费用由你的 Anthropic 账户承担。"
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func connectStability() {
        let candidate = stabilityKey.trimmingCharacters(in: .whitespacesAndNewlines)
        stabilityKey = ""
        verifying = true
        message = ""
        Task {
            defer { verifying = false }
            do {
                let balance = try await StabilityMedia().balance(key: candidate)
                try Secrets.save(Data(candidate.utf8), "stability-v1")
                UserDefaults.standard.removeObject(forKey: Secrets.cueSpoolStabilityPreference)
                usingCueSpool = false
                stabilityVerified = true
                message = "Stable Audio 已连接。当前余额 \(balance.formatted()) credits。"
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func run(immediately: Bool) {
        generating = true
        message = ""
        Task {
            defer { generating = false }
            do {
                if immediately {
                    message = "正在根据本机线索用 Stable Audio 创作纯音乐…"
                    audio = try await preview(inputs)
                    message = "纯音乐已生成。"
                } else {
                    try start(inputs)
                }
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

@MainActor final class Desktop: NSObject, NSApplicationDelegate {
    private var engine: Engine?
    private var window: NSWindow?
    private var privacyWindow: NSWindow?
    private var statusItem: NSStatusItem?

    private func installPrivacyMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "间响"
        item.button?.setAccessibilityLabel("间响菜单")
        let menu = NSMenu()
        let privacy = NSMenuItem(title: "来源与记忆…", action: #selector(openPrivacy), keyEquivalent: ",")
        privacy.target = self
        menu.addItem(privacy)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出间响", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        item.menu = menu
        statusItem = item
    }

    @objc private func openPrivacy() {
        guard let engine else { return }
        if privacyWindow == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 580),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.title = "间响 · 来源与记忆"
            panel.isReleasedWhenClosed = false
            panel.center()
            privacyWindow = panel
        }
        if privacyWindow?.isVisible == false {
            privacyWindow?.contentView = NSHostingView(rootView: PrivacySettings(engine: engine))
        }
        privacyWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.count == 3 && (args[1] == "--verify" || args[1] == "--probe") {
            Task {
                do {
                    let location = URL(fileURLWithPath: args[2], isDirectory: true)
                    if args[1] == "--verify" { try await Verification.run(at: location) }
                    else { Verification.probe(at: location) }
                    exit(EXIT_SUCCESS)
                } catch {
                    FileHandle.standardError.write(Data(("Verification failed: " + error.localizedDescription + "\n").utf8))
                    exit(EXIT_FAILURE)
                }
            }
            return
        }
#if PRIVACY_FIXTURE
        if args.count == 3, args[1] == "--privacy-fixture" {
            do {
                let root = URL(fileURLWithPath: args[2], isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let vault = try Vault(url: root.appendingPathComponent("fixture.sqlite"), key: SymmetricKey(size: .bits256))
                try vault.set(SourcePolicy.key, SourcePolicy(enabled: [.mac, .ai]))
                try vault.append([
                    MemoryItem(id: "ui-fixture-note", source: "mac", time: .now,
                               tags: ["study", "focus"], kind: "document-context"),
                    MemoryItem(id: "ui-fixture-chat", source: "ai", time: .now,
                               tags: ["relief"], kind: "author-message")
                ])
                let engine = Engine(vault: vault, root: root, log: Trace(file: root.appendingPathComponent("fixture.jsonl")))
                self.engine = engine
                try engine.enableCollection(Inputs())
                NSApp.setActivationPolicy(.regular)
                installPrivacyMenu()
                openPrivacy()
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
#endif
        if args.count == 3, args[1] == "--probe-wechat-live" {
            Task {
                let duration = min(180, max(3, Int(args[2]) ?? 6))
                let collector = WeChatLiveSource()
                let started = Date()
                var previous: Verdict?
                var total = 0
                while Date().timeIntervalSince(started) < Double(duration) {
                    let feed = await collector.poll(authorizedAt: started)
                    if feed.verdict != previous || !feed.items.isEmpty {
                        let line = "status=\(feed.verdict.rawValue) new=\(feed.items.count)\n"
                        FileHandle.standardOutput.write(Data(line.utf8))
                    }
                    previous = feed.verdict
                    total += feed.items.count
                    await collector.acknowledge(feed.items)
                    try? await Task.sleep(for: .seconds(2))
                }
                FileHandle.standardOutput.write(Data("total=\(total)\n".utf8))
                exit(EXIT_SUCCESS)
            }
            return
        }
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true).appendingPathComponent("BetweenNotes", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let log = Trace(file: root.appendingPathComponent("runtime.jsonl"))
            log.record("application_started")
            let showPrivacy = UserDefaults.standard.bool(forKey: "repairSourceAccess")
            if showPrivacy { UserDefaults.standard.removeObject(forKey: "repairSourceAccess") }
            let database = root.appendingPathComponent("memory.sqlite")
            let key = try Secrets.encryptionKey(existingDatabase: FileManager.default.fileExists(atPath: database.path))
            let vault = try Vault(url: database, key: key)
            let engine = Engine(vault: vault, root: root, log: log)
            self.engine = engine
            installPrivacyMenu()
            if showPrivacy { openPrivacy() }
            if args.count >= 2, args[1] == "--ingest-local" {
                Task {
                    do {
                        let count = min(24, max(1, args.count > 2 ? Int(args[2]) ?? 1 : 1))
                        let settings = Inputs(automatic: true)
                        for _ in 0..<count { _ = try await engine.ingest(settings) }
                        try vault.set("collection-settings", settings)
                        let summary = try engine.memoryCounts()
                        print(String(decoding: try JSONEncoder().encode(summary), as: UTF8.self))
                        exit(EXIT_SUCCESS)
                    } catch {
                        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                        exit(EXIT_FAILURE)
                    }
                }
                return
            }
            if args == [args[0], "--preview-cuespool-once"] {
                Task {
                    do {
                        guard let claude = Secrets.claude() else { throw Failure("请先连接 Claude。") }
                        guard let stability = Secrets.cueSpoolStability(allowPrompt: true) else {
                            throw Failure("钥匙串未允许这次试听读取 CueSpool 的 Stability 凭据。")
                        }
                        let useOnce = CloudComposer(claude: Claude(key: claude, log: log), stabilityKey: stability, candidates: 1)
                        let output = try await engine.preview(Inputs(automatic: true), with: useOnce)
                        print("Cloud preview: " + output.path)
                        let deadline = Date().addingTimeInterval(65)
                        while engine.isPlaying && Date() < deadline { try await Task.sleep(for: .milliseconds(300)) }
                        exit(EXIT_SUCCESS)
                    } catch {
                        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                        exit(EXIT_FAILURE)
                    }
                }
                return
            }
            func composer(allowPrompt: Bool = true) throws -> CloudComposer {
                guard let claude = Secrets.claude() else { throw Failure("请重新验证 Claude 密钥。") }
                guard let stability = Secrets.stability(allowPrompt: allowPrompt) else {
                    if Secrets.usesCueSpoolStability {
                        throw Failure("macOS 未允许《间响》读取 CueSpool 的 Stability 钥匙串条目。")
                    }
                    throw CloudError.missingKey
                }
                return CloudComposer(claude: Claude(key: claude, log: log), stabilityKey: stability, candidates: 1)
            }
            if let cloud = try? composer(allowPrompt: false), try engine.restore(composer: cloud) { return }
            try engine.resumeCollection()
            let view = Setup(log: log, start: { [weak self] settings in
                guard !(try engine.sourcePolicy()).enabled.isEmpty else { throw Failure("请先在「来源与记忆」开启至少一个来源。") }
                let cloud = try composer()
                if settings.login {
                    do {
                        try SMAppService.mainApp.register()
                        guard SMAppService.mainApp.status == .enabled else { throw Failure("请在系统设置的「登录项与扩展」允许间响，再开始等待。") }
                    } catch {
                        log.record("login_item_needs_approval")
                        throw Failure("登录后运行尚未获准。请在系统设置里允许，或取消勾选后继续。")
                    }
                }
                let job = ScheduledWork(now: .now, duration: Double(settings.days) * 86_400, lead: 330)
                try engine.configure(settings, work: job, composer: cloud)
                self?.window?.close()
                self?.window = nil
            }, preview: { settings in
                try await engine.preview(settings, with: composer())
            }, manageSources: { [weak self] in
                self?.openPrivacy()
            })
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 585, height: 690),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "间响"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            self.window = window
            log.record("setup_shown")
        } catch {
            let alert = NSAlert()
            alert.messageText = "间响无法启动"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
        }
    }
}

@main struct Main {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = Desktop()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
