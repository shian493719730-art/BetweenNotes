import AppKit
import CryptoKit
import EventKit
import Photos
import SQLite3

struct TestComposer: Composer {
    func reflect(_ data: [Signal]) async throws -> Reflection {
        Reflection(theme: "A synthetic everyday transition", direct: "There is movement.", nuanced: "The movement could feel unhurried.",
                   contrary: "A planned event alone proves very little.", evidence: data.prefix(4).map(\.ref), certainty: "medium")
    }

    func track(_ request: MusicRequest, to destination: URL) async throws -> Double {
        let score = Score.local(seed: UInt64(request.seed), tags: ["movement"])
        let report = try Synthesis.render(score, seed: UInt64(request.seed), to: destination)
        return Double(report.milliseconds) / 1000
    }
}

private actor ReviewComposer: Composer {
    private(set) var reflectionCalls = 0
    private(set) var requests: [MusicRequest] = []
    let certainty: String
    let delay: Duration

    init(certainty: String = "medium", delay: Duration = .zero) {
        self.certainty = certainty
        self.delay = delay
    }

    func reflect(_ data: [Signal]) async throws -> Reflection {
        reflectionCalls += 1
        try await Task.sleep(for: delay)
        return Reflection(theme: "Synthetic case", direct: "Mixed outlook", nuanced: "An event may matter",
                          contrary: "There may be an ordinary explanation", evidence: data.map(\.ref), certainty: certainty)
    }

    func track(_ request: MusicRequest, to destination: URL) async throws -> Double {
        requests.append(request)
        throw Failure("Controlled stop before audio")
    }
}

private final class StabilityFixture: URLProtocol {
    static var wave = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let submit = url.path == "/v2beta/audio/stable-audio/text-to-audio" && request.httpMethod == "POST"
        let fetch = url.path == "/v2beta/audio/results/" + String(repeating: "a", count: 64)
        let data = submit ? Data(("{\"id\":\"" + String(repeating: "a", count: 64) + "\"}").utf8) : Self.wave
        let response = HTTPURLResponse(url: url, statusCode: submit ? 202 : fetch ? 200 : 404,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor enum Verification {
    static func run(at root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let trace = Trace(file: root.appendingPathComponent("verification.jsonl"))
        trace.record("verification_started", ["composition": "test_double", "inputs": "synthetic"])
        try wechatLiveCases(trace: trace)
        try agentWeChatCases(trace: trace)
        let fixture = root.appendingPathComponent("fixture", isDirectory: true)
        let settings = try fixtures(at: fixture)
        var automatic = settings
        automatic.automatic = true
        let active = SourcePolicy(enabled: [.wechat], wechatAuthorizedAt: .now.addingTimeInterval(-60))
        let automated = await Sources().collect(automatic, policy: active, now: .now)
        try check(automated.feeds.first { $0.name == "wechat" }?.items.isEmpty == true,
                  "Automatic mode must not read the historical export fixture")
        trace.record("wechat_automatic_mode_does_not_import_exports")
        let secure = SymmetricKey(size: .bits256)
        let directory = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let db = directory.appendingPathComponent("test.sqlite")
        let vault = try Vault(url: db, key: secure)
        defer { vault.close() }
        let allowed = SourcePolicy(enabled: [.mac, .ai, .wechat, .music])
        try vault.set(SourcePolicy.key, allowed)
        try await privacyCases(at: directory, trace: trace, settings: settings)
        try await pendingPlaybackCases(at: directory, trace: trace)
        try await reviewCases(at: directory, trace: trace, settings: Inputs())
        try check(Sources.codexMessage(["type": "response_item", "payload": ["type": "message", "role": "user",
            "content": [["type": "input_text", "text": "散步后很放松"]]]]) == "散步后很放松", "Codex user row")
        try check(Sources.codexMessage(["type": "event_msg", "payload": ["type": "user_message",
            "message": "example sk-ant-placeholder"]]) == nil, "Credential rows are excluded")
        let promptFields = Dictionary(uniqueKeysWithValues: CloudMusicPrompt(
            request: MusicRequest(prompt: "instrumental", seconds: 120)
        ).fields(candidate: 0))
        try check(promptFields["model"] == "stable-audio-3" && promptFields["output_format"] == "wav"
                  && promptFields["prompt"]?.contains("first beat") == true
                  && promptFields["prompt"]?.contains("around 26–38 seconds") == true
                  && promptFields["prompt"]?.contains("around 43–60 seconds") == true, "CueSpool arrangement parity")
        let testAudio = directory.appendingPathComponent("transport-fixture.wav")
        let testScore = Score.local(seed: 777, tags: [])
        let testReport = try Synthesis.render(testScore, seed: 777, to: testAudio)
        StabilityFixture.wave = try Data(contentsOf: testAudio)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StabilityFixture.self]
        let trialMedia = StabilityMedia(session: URLSession(configuration: config), pollInterval: .milliseconds(15))
        let testResult = directory.appendingPathComponent("mastered-fixture.wav")
        let request = MusicRequest(prompt: "transport fixture", seconds: Int((Double(testReport.milliseconds) / 1000).rounded()))
        let trialDuration = try await trialMedia.track(request, to: testResult, key: "fixture")
        try check(trialDuration > 20 && FileManager.default.fileExists(atPath: testResult.path), "Stable Audio WAV master")
        trace.record("stable_audio_transport_verified", ["mode": "fixture"])
        let transcript = directory.appendingPathComponent("transcript-fixture.jsonl")
        try (Data("first\n".utf8) + Data(repeating: 65, count: 2_100_000) + Data("\nlast\n".utf8)).write(to: transcript)
        var rawRows: [String] = []
        let part = Sources.scanTranscript(transcript, from: .init(), budget: 2_100_001) {
            rawRows.append(String(decoding: $0, as: UTF8.self))
        }
        let tail = Sources.scanTranscript(transcript, from: part.cursor, budget: 1024) {
            rawRows.append(String(decoding: $0, as: UTF8.self))
        }
        try check(part.cursor.skippingOversizedRow && !tail.cursor.skippingOversizedRow && rawRows == ["first", "last"],
                  "Bounded transcript resume past oversized line")
        trace.record("history_cursor_verified")
        let feeds = await Sources().collect(settings, policy: allowed, now: .now).feeds
        for source in ["mac", "ai", "wechat", "music"] {
            try check(feeds.first(where: { $0.name == source })?.items.count == 1, "Fixture ingestion \(source)")
        }
        try vault.append(feeds.flatMap(\.items))
        try vault.append(feeds.flatMap(\.items))
        let read = try vault.recent(after: .distantPast)
        try check(read.count == 4, "Vault idempotency")
        let historic = MemoryItem(id: "old-music", source: "music", time: Date().addingTimeInterval(-100 * 86_400),
                                  tags: ["music"], kind: "listening-history",
                                  listening: ListeningIdentity(title: "PRIVATE_FIXTURE_SONG", artists: ["PRIVATE_FIXTURE_ARTIST"]))
        let compressed = projectMemory(read + [historic], now: .now)
        let wire = try JSONEncoder().encode(compressed.cues)
        try check(compressed.cues.contains { $0.source == "music" && $0.dayBand == "longer-history" }
                  && wire.range(of: Data("PRIVATE_FIXTURE".utf8)) == nil, "Long-term cues survive without identifiers")
        let rawFile = try Data(contentsOf: db)
        try check(rawFile.range(of: Data("PRIVATE_FIXTURE_TOKEN".utf8)) == nil, "Unexpected plaintext")
        trace.record("vault_verified", ["items": String(read.count), "duplicate_pass": "true"])

        let actual = Engine(vault: vault, root: directory, log: trace, prepareAhead: 60, volume: 0)
        let job = ScheduledWork(now: .now, duration: 8, lead: 5)
        try check(job.opens < job.reveal && job.reveal <= job.expires, "Random reveal out of range")
        try actual.configure(settings, work: job, composer: TestComposer())
        let start = Date()
        while !actual.finishedPlayback && Date().timeIntervalSince(start) < 65 {
            try await Task.sleep(for: .milliseconds(300))
        }
        try check(actual.finishedPlayback, "AVAudioPlayer completion")
        guard let audio = actual.audioURL else { throw Failure("Missing playback WAV") }
        try Data(contentsOf: audio).write(to: root.appendingPathComponent("间响-合成素材试听.wav"), options: .atomic)
        actual.stop()

        let opened = Engine(vault: vault, root: directory, log: trace)
        try check(try opened.restore(composer: nil), "Restore completed job")
        try await Task.sleep(for: .milliseconds(1100))
        try check(opened.work?.phase == .played && !opened.isPlaying, "Duplicate playback on restore")
        trace.record("restore_verified", ["case": "played"])
        opened.stop()

        let offline = Engine(vault: vault, root: directory, log: trace, prepareAhead: 30, volume: 0.0)
        let fallback = ScheduledWork(now: .now, duration: 5, lead: 3)
        try offline.configure(settings, work: fallback, composer: nil)
        let deadline = Date().addingTimeInterval(11)
        while offline.work?.phase == .armed && Date() < deadline { try await Task.sleep(for: .milliseconds(200)) }
        try check(offline.work?.phase == .unavailable && !offline.isPlaying, "No local replay without a cloud track")
        offline.stop()
        trace.record("no_local_audio_verified", ["case": "no_credentials"])

        let expired = Engine(vault: vault, root: directory, log: trace, volume: 0)
        try expired.configure(settings, work: ScheduledWork(now: .now.addingTimeInterval(-30), duration: 2), composer: nil)
        try check(expired.work?.phase == .expired && !expired.isPlaying, "Expired window")
        expired.stop()
        try vault.set("configuration", Engine.Configuration(inputs: settings,
            work: ScheduledWork(now: .now, duration: 120, lead: 60)))
        let restored = Engine(vault: vault, root: directory, log: trace, volume: 0)
        try check(try restored.restore(composer: nil) && restored.work?.phase == .armed && !restored.isPlaying, "Armed recovery")
        restored.stop()
        trace.record("restore_verified", ["case": "armed"])
        trace.record("verification_finished", ["result": "passed"])
    }

    private static func agentWeChatCases(trace: Trace) throws {
        let boundary = Date(timeIntervalSince1970: 1_800_000_000)
        let later = boundary.addingTimeInterval(5)
        let iso = ISO8601DateFormatter()
        func event(thread: String = "wxid_fixture", id: String = "fixture", origin: String = "live",
                   direction: String = "incoming", at date: Date) -> AgentWeChat.Event {
            AgentWeChat.Event(kind: "message.committed", createdAt: iso.string(from: date),
                             data: .init(origin: origin, direction: direction, threadId: thread, messageId: id,
                                         state: nil, authentication: nil))
        }
        var ids = Set<String>()
        for thread in ["wxid_fixture", "123@chatroom"] {
            for number in 1...2 {
                let id = "test-\(thread.hashValue)-\(number)"
                let candidate = event(thread: thread, id: id, at: later).incoming(after: boundary)
                try check(candidate?.id == id, "Live entries must be examined individually")
                let message = AgentWeChat.Message(id: id, threadId: thread, direction: "incoming",
                                                  createdAt: iso.string(from: later), type: 1,
                                                  body: "一起散步，我有点累")
                let memory = message.observation(account: "fixture", thread: thread, id: id, after: boundary, now: later)
                try check(memory?.source == "wechat-agent" && memory?.tags.contains("movement") == true
                          && memory?.tags.contains("strain") == false, "Keep local context labels only")
                guard let memory else { throw Failure("Missing live observation") }
                ids.insert(memory.id)
            }
        }
        try check(ids.count == 4, "Distinct live messages must have distinct memory IDs")
        try check(event(origin: "catchup", at: later).incoming(after: boundary) == nil, "Skip catch-up events")
        try check(event(direction: "outgoing", at: later).incoming(after: boundary) == nil, "Skip outgoing events")
        try check(event(thread: "filehelper", at: later).incoming(after: boundary) == nil, "Skip File Transfer")
        try check(event(at: boundary).incoming(after: boundary) == nil, "Skip the authorization boundary")
        try check(event(thread: "../private", at: later).incoming(after: boundary) == nil, "Reject malformed paths")
        let stale = AgentWeChat.Message(id: "fixture", threadId: "wxid_fixture", direction: "incoming",
                                        createdAt: iso.string(from: boundary), type: 1, body: "一起散步")
        try check(stale.observation(account: "fixture", thread: "wxid_fixture", id: "fixture",
                                    after: boundary, now: later) == nil, "Check original message timestamps")
        trace.record("wechat_agent_live_messages_gate_verified")
    }

    private static func wechatLiveCases(trace: Trace) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try Date.ISO8601FormatStyle().parse("2026-12-03T22:40:30Z")
        let after = now.addingTimeInterval(-60)
        func preview(_ time: String, body: String = "TEST_AUTHOR：复习和散步") -> MemoryItem? {
            WeChatPreview.observation(sessionID: "TEST_CONVERSATION", title: "TEST_CONTACT\n" + body + "\n" + time,
                                      after: after, now: now, calendar: calendar)
        }
        let seen = preview("22:40")
        try check(seen?.kind == WeChatPreview.kind && seen?.tags.contains("study") == true
                  && seen?.reference == nil && seen?.id == preview("下午10:40")?.id
                  && seen?.id == preview("10:40 PM")?.id, "Only the new verified-time preview becomes anonymous context")
        try check(preview("22:39") == nil && preview("22:41") == nil && preview("昨天") == nil
                  && preview("刚刚") == nil && preview("22:40", body: "[图片]") == nil
                  && preview("22:40", body: "验证码 123456") == nil, "Reject pre-connection, future, ambiguous and sensitive previews")
        guard let seen else { throw Failure("No synthetic new observation") }
        let encoded = try JSONEncoder().encode(seen)
        try check(encoded.range(of: Data("TEST_".utf8)) == nil, "No contact or chat text in saved data")
        var watermark = WeChatLiveWatermark()
        try check(watermark.boundary(pid: 27, authorizedAt: after, now: now) == nil, "Initial poll does not read previews")
        try check(watermark.boundary(pid: 27, authorizedAt: after, now: now.addingTimeInterval(5)) == now,
                  "A connected poll uses its live baseline")
        try check(watermark.boundary(pid: 27, authorizedAt: after, now: now.addingTimeInterval(30)) == nil
                  && watermark.boundary(pid: 28, authorizedAt: after, now: now.addingTimeInterval(34)) == nil,
                  "Reconnection and process replacement never backfill")
        let disabled = SourcePolicy()
        try check(!disabled.permits(seen), "Closed WeChat channel rejects new observations")
        trace.record("wechat_new_previews_gate_verified")
    }

    private static func privacyCases(at root: URL, trace: Trace, settings: Inputs) async throws {
        let location = root.appendingPathComponent("privacy-cases.sqlite")
        let vault = try Vault(url: location, key: SymmetricKey(size: .bits256))
        defer { vault.close() }
        let sources = Sources()
        let defaults = await sources.collect(Inputs(automatic: true), policy: SourcePolicy(), now: .now)
        try check(defaults.feeds.count == MemorySource.allCases.count
                  && defaults.feeds.allSatisfy { $0.verdict == .off && $0.items.isEmpty },
                  "Automatic collection without authorization must not read any source")

        let engine = Engine(vault: vault, root: root, log: trace, volume: 0)
        defer { engine.stop() }
        try engine.enableCollection(settings)
        try engine.changeSource(.mac, .allow)
        try engine.changeSource(.ai, .allow)
        var feeds = try await engine.ingest(settings)
        try check(feeds.first(where: { $0.name == "ai" })?.items.count == 1
                  && feeds.first(where: { $0.name == "mac" })?.items.count == 1
                  && feeds.first(where: { $0.name == "wechat" })?.verdict == .off
                  && feeds.first(where: { $0.name == "music" })?.verdict == .off,
                  "Only individually enabled collectors read fixtures")
        guard let item = try engine.memories(for: .ai).first,
              let note = try engine.memories(for: .mac).first else { throw Failure("Fixture memory view is empty") }

        let held = ReviewComposer(delay: .seconds(15))
        let window = ScheduledWork(now: .now, duration: 120, lead: 117)
        try engine.configure(settings, work: window, composer: held)
        let preparing = Date().addingTimeInterval(5)
        while await held.reflectionCalls == 0 && Date() < preparing {
            try await Task.sleep(for: .milliseconds(40))
        }
        let holdingCalls = await held.reflectionCalls
        try check(holdingCalls == 1, "The candidate records dependencies before calling the composer")
        try check(try engine.changeSource(.ai, .pause), "Disabling a source immediately cancels in-flight work")
        try check(engine.work?.phase == .unavailable && (try engine.memories(for: .ai).count) == 1,
                  "Pausing keeps the stored observations and cancels only their use")
        feeds = try await engine.ingest(settings)
        let heldTracks = await held.requests.count
        try check(feeds.first(where: { $0.name == "ai" })?.verdict == .off && heldTracks == 0,
                  "Paused source is not read and cannot generate audio")
        try check(!(try Engine(vault: vault, root: root, log: trace).sourcePolicy()).enabled.contains(.ai),
                  "The switch survives a new engine")

        try engine.changeSource(.ai, .allow)
        let pending = ScheduledWork(now: .now, duration: 120, lead: 117)
        let folder = root.appendingPathComponent("works/\(pending.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let wav = folder.appendingPathComponent("stable-audio.wav")
        try Data("synthetic pending audio".utf8).write(to: wav)
        try vault.set(WorkDependencies.prefix + pending.id.uuidString, WorkDependencies([item]))
        let signal = Signal(ref: 1, source: "ai", dayBand: "last-3-days", traits: item.tags,
                            context: item.kind, amount: "single", acrossDays: false)
        let reply = Reflection(theme: "fixture", direct: "fixture", nuanced: "fixture", contrary: "fixture",
                               evidence: [1], certainty: "medium")
        try vault.set("reading.\(pending.id.uuidString)", MemorySnapshot(at: .now, cues: [signal],
                      recentEvidence: [item.id], reading: reply))
        let legacyKey = "audio-evidence-v1." + UUID().uuidString
        try vault.set(legacyKey, PlaybackEvidence(checkedAt: .now, validUntil: .distantFuture, ids: [item.id],
                                                  affectiveTraits: [], topicTraits: []))
        try engine.configure(settings, work: pending, composer: nil)
        try check(try !engine.changeSource(.mac, .pause) && engine.work?.phase == .armed,
                  "A pause on an unrelated channel preserves the pending track")
        try check(try engine.changeSource(.ai, .forgetRecord(item.id)), "Deleting a dependency cancels prepared work")
        let canceled: Engine.Configuration? = try vault.get("configuration")
        let deletedSummary: MemorySnapshot? = try vault.get("reading.\(pending.id.uuidString)")
        let orphanedReceipt: PlaybackEvidence? = try vault.get(legacyKey)
        try check(canceled?.work.phase == .unavailable && deletedSummary == nil && orphanedReceipt == nil
                  && !FileManager.default.fileExists(atPath: wav.path), "Cancellation, draft cleanup and summary removal")
        try vault.append([item])
        _ = try await engine.ingest(settings)
        try check(try engine.memories(for: .ai).isEmpty, "A removed record cannot be reimported")

        try engine.changeSource(.mac, .allow)
        let deletedAt = Date()
        try engine.changeSource(.mac, .forgetAll, now: deletedAt)
        _ = try await engine.ingest(settings, now: deletedAt.addingTimeInterval(3))
        try check(try engine.memories(for: .mac).isEmpty, "Clearing a source fences off its history")
        if let folder = settings.files {
            let fresh = folder.appendingPathComponent("fresh-after-delete.txt")
            try Data("新留下的一条散步笔记。".utf8).write(to: fresh)
            try FileManager.default.setAttributes([.modificationDate: deletedAt.addingTimeInterval(2)], ofItemAtPath: fresh.path)
            _ = try await engine.ingest(settings, now: deletedAt.addingTimeInterval(3))
            let current = try engine.memories(for: .mac)
            try check(current.count == 1 && current.first?.id != note.id, "New observations still arrive after clearing")
            try FileManager.default.removeItem(at: fresh)
        }
        trace.record("privacy_switches_and_deletion_verified", ["sources": String(MemorySource.allCases.count)])
        engine.stop()

        var nativeGranted = true
        let native = Engine(vault: vault, root: root, log: trace, volume: 0, systemAllows: { source in
            source != .photos || nativeGranted
        }, visiblePhotos: { $0 })
        defer { native.stop() }
        try native.enableCollection(settings)
        try native.changeSource(.photos, .allow)
        let photo = MemoryItem(id: "revoked-photo", source: "photos", time: .now,
                               tags: ["nature"], kind: "scene", reference: "synthetic-asset")
        let nativeWork = ScheduledWork(now: .now, duration: 30, lead: 30)
        try vault.set(WorkDependencies.prefix + nativeWork.id.uuidString, WorkDependencies([photo]))
        try vault.set("configuration", Engine.Configuration(inputs: settings, work: nativeWork))
        try check(try native.restore(composer: nil), "Restore previously authorized draft")
        nativeGranted = false
        let deadline = Date().addingTimeInterval(4)
        while native.work?.phase == .armed && Date() < deadline { try await Task.sleep(for: .milliseconds(35)) }
        try check(native.work?.phase == .unavailable, "System permission loss cancels prior work before its scheduled reveal")
        trace.record("system_permission_loss_verified", ["mode": "fixture"])
    }

    private static func pendingPlaybackCases(at root: URL, trace: Trace) async throws {
        let settings = Inputs()
        let location = root.appendingPathComponent("pending-playback.sqlite")
        let vault = try Vault(url: location, key: SymmetricKey(size: .bits256))
        defer { vault.close() }

        try vault.set(SourcePolicy.key, SourcePolicy(enabled: [.ai, .wechat]))
        let original = MemoryItem(id: "pending-evidence", source: "ai", time: .now,
                                  tags: ["strain"], kind: "author-message")
        try vault.append([original])

        let test = Engine(vault: vault, root: root, log: trace, volume: 0)
        defer { test.stop() }
        let job = ScheduledWork(now: .now, duration: 8, lead: 8)
        try test.configure(settings, work: job, composer: TestComposer())
        let staged = root.appendingPathComponent("works/\(job.id.uuidString)/stable-audio.wav")
        let deadline = job.reveal.addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: staged.path) && Date() < job.reveal {
            try await Task.sleep(for: .milliseconds(35))
        }
        try check(FileManager.default.fileExists(atPath: staged.path), "Prepared a WAV ahead of the reveal")
        try vault.append([MemoryItem(id: "new-direction", source: "ai", time: .now,
                                    tags: ["relief"], kind: "author-message")])

        while test.work?.phase == .armed && Date() < deadline {
            try await Task.sleep(for: .milliseconds(35))
        }
        try check(test.work?.phase == .unavailable && !test.isPlaying,
                  "A new divergent self-report must stop a stale pending track before playback")
        try check(test.audioURL.map { !FileManager.default.fileExists(atPath: $0.path) } == true,
                  "A stale pending track must not be finalized")
        trace.record("newer_divergent_evidence_stopped_playback")
        test.stop()

        try evidenceRestoredCase(at: root, settings: settings, audio: staged, vault: vault, location: location,
                                 support: original, scenario: "revoked")
        try await evidenceRestoredScenario(at: root, trace: trace, vault: vault, scenario: "revoked",
                                           expected: .unavailable)

        try vault.append([original])
        try evidenceRestoredCase(at: root, settings: settings, audio: staged, vault: vault, location: location,
                                 support: original, scenario: "expired")
        try await evidenceRestoredScenario(at: root, trace: trace, vault: vault, scenario: "expired",
                                           expected: .unavailable)

        try evidenceRestoredCase(at: root, settings: settings, audio: staged, vault: vault, location: location,
                                 support: original, scenario: "legacy")
        try await evidenceRestoredScenario(at: root, trace: trace, vault: vault, scenario: "legacy",
                                           expected: .unavailable)

        try evidenceRestoredCase(at: root, settings: settings, audio: staged, vault: vault, location: location,
                                 support: original, scenario: "stable")
        try vault.append([
            MemoryItem(id: "unattributed-change", source: "ai", time: .now,
                       tags: ["relief"], kind: "assistant-context"),
            MemoryItem(id: "matching-continuity", source: "wechat", time: .now,
                       tags: ["strain", "anticipation"], kind: "author-message"),
            MemoryItem(id: "unrelated-change", source: "ai", time: .now,
                       tags: ["vehicle", "relief"], kind: "author-message"),
            MemoryItem(id: "future-change", source: "ai", time: .now.addingTimeInterval(3_600),
                       tags: ["relief"], kind: "author-message")
        ])
        try await evidenceRestoredScenario(at: root, trace: trace, vault: vault, scenario: "stable",
                                           expected: .played)
    }

    private static func evidenceRestoredCase(at root: URL, settings: Inputs,
                                              audio: URL, vault: Vault, location: URL, support: MemoryItem,
                                              scenario: String) throws {
        let now = Date()
        let job = ScheduledWork(now: now, duration: 6, lead: 6)
        let folder = root.appendingPathComponent("works/\(job.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: audio, to: folder.appendingPathComponent("stable-audio.wav"))
        if scenario == "legacy" {
            try vault.set("audio-approved.\(job.id.uuidString)", true)
        } else {
            let validUntil = scenario == "expired" ? now.addingTimeInterval(1) : job.expires
            try vault.set(WorkDependencies.prefix + job.id.uuidString, WorkDependencies([support]))
            try vault.set(PlaybackEvidence.key(for: job), PlaybackEvidence(checkedAt: now, validUntil: validUntil,
                                                                          ids: [support.id], affectiveTraits: ["strain"],
                                                                          topicTraits: ["study"]))
        }
        try vault.set("configuration", Engine.Configuration(inputs: settings, work: job))
        if scenario == "revoked" {
            var connection: OpaquePointer?
            defer { sqlite3_close(connection) }
            try check(sqlite3_open(location.path, &connection) == SQLITE_OK, "Open synthetic fixture database")
            try check(sqlite3_exec(connection, "DELETE FROM events_v1 WHERE k = 'pending-evidence'", nil, nil, nil) == SQLITE_OK,
                      "Remove only synthetic support")
        }
    }

    private static func evidenceRestoredScenario(at root: URL, trace: Trace,
                                                  vault: Vault, scenario: String, expected: ScheduledWork.Phase) async throws {
        let restored = Engine(vault: vault, root: root, log: trace, volume: 0)
        defer { restored.stop() }
        try check(try restored.restore(composer: nil), "Restore pending WAV without contacting composer")
        guard let job = restored.work else { throw Failure("Restore work is absent") }
        let deadline = job.expires.addingTimeInterval(1)
        while restored.work?.phase == .armed && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try check(restored.work?.phase == expected, "Restored pending track had unexpected outcome: \(scenario)")
        let wroteFinal = restored.audioURL.map { FileManager.default.fileExists(atPath: $0.path) } == true
        try check(wroteFinal == (expected == .played), "Only a supported candidate becomes a finalized audio file")
        trace.record("playback_receipt_restore_verified", ["scenario": scenario])
    }

    private static func reviewCases(at root: URL, trace: Trace, settings: Inputs) async throws {
        let location = root.appendingPathComponent("review-cases.sqlite")
        let vault = try Vault(url: location, key: SymmetricKey(size: .bits256))
        defer { vault.close() }
        try vault.set(SourcePolicy.key, SourcePolicy(enabled: [.ai, .wechat, .photos, .calendar]))
        let now = Date()
        try vault.append([
            MemoryItem(id: "past", source: "ai", time: now.addingTimeInterval(-180 * 86_400),
                       tags: ["strain"], kind: "author-message"),
            MemoryItem(id: "calendar", source: "calendar", time: now, tags: ["connection"], kind: "schedule-context"),
            MemoryItem(id: "assistant", source: "ai", time: now, tags: ["strain"], kind: "assistant-context"),
            MemoryItem(id: "future", source: "ai", time: now.addingTimeInterval(86_400),
                       tags: ["strain"], kind: "author-message")
        ])
        let engine = Engine(vault: vault, root: root, log: trace, prepareAhead: 60, volume: 0,
                            systemAllows: { _ in true }, visiblePhotos: { $0 })
        let quiet = ReviewComposer()
        func arm(_ composer: ReviewComposer) throws {
            try engine.configure(settings, work: ScheduledWork(now: Date().addingTimeInterval(-0.1),
                                                                duration: 8, lead: 0), composer: composer)
        }
        func settled() async throws {
            let deadline = Date().addingTimeInterval(10)
            while engine.work?.phase == .armed && Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            try check(engine.work?.phase == .unavailable && !engine.isPlaying, "Background decision settled silently")
        }
        try arm(quiet)
        try await settled()
        let emptyCalls = await quiet.reflectionCalls
        let emptyTracks = await quiet.requests.count
        try check(emptyCalls == 0 && emptyTracks == 0, "Weak, old or future cues should never reach cloud providers")
        trace.record("silent_when_no_recent_evidence")

        try vault.append([
            MemoryItem(id: "document", source: "wechat", time: now.addingTimeInterval(-86_400),
                       tags: ["vehicle"], kind: "document-context"),
            MemoryItem(id: "photo", source: "photos", time: now, tags: ["vehicle"], kind: "scene", reference: "fixture-photo")
        ])
        let noAuthorship = ReviewComposer()
        try arm(noAuthorship)
        try await settled()
        let unrelatedTracks = await noAuthorship.requests.count
        try check(unrelatedTracks == 0, "An unattributed document and a similar photo cannot establish a theme")
        trace.record("theme_requires_attributed_text")

        try vault.append([MemoryItem(id: "explicit", source: "ai", time: now,
                                    tags: ["anticipation", "strain"], kind: "author-message")])
        let low = ReviewComposer(certainty: "low")
        try arm(low)
        try await settled()
        let lowCalls = await low.reflectionCalls
        let lowTracks = await low.requests.count
        try check(lowCalls == 1 && lowTracks == 0, "Low confidence should not request scheduled music")
        trace.record("low_confidence_not_sent_to_stability")

        let pending = ReviewComposer(delay: .seconds(10))
        let replacement = ReviewComposer()
        try arm(pending)
        let deadline = Date().addingTimeInterval(4)
        while await pending.reflectionCalls == 0 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(35))
        }
        let pendingCalls = await pending.reflectionCalls
        try check(pendingCalls == 1, "Initial window reached preparation")
        let previous = engine.work?.id
        try arm(replacement)
        try await settled()
        let request = await replacement.requests.first
        let pendingTracks = await pending.requests.count
        try check(engine.work?.id != previous && pendingTracks == 0 && request != nil,
                  "Replacement window gets its own preparation and old task cannot generate")
        guard let request else { throw Failure("Missing replacement music request") }
        let prompt = Dictionary(uniqueKeysWithValues: CloudMusicPrompt(request: request).fields(candidate: 0))["prompt"] ?? ""
        try check(prompt.contains("counterline") && !prompt.contains("for video") && !prompt.contains("room for narration"),
                  "Mixed emotion is rendered as two musical lines in a standalone listening brief")
        trace.record("replacement_window_and_mixed_prompt_verified")

        try vault.append([
            MemoryItem(id: "vehicle-1", source: "ai", time: now.addingTimeInterval(-12 * 86_400),
                       tags: ["vehicle"], kind: "author-message"),
            MemoryItem(id: "vehicle-2", source: "ai", time: now.addingTimeInterval(-8 * 86_400),
                       tags: ["vehicle"], kind: "author-message")
        ])
        let theme = ReviewComposer(certainty: "low")
        try arm(theme)
        try await settled()
        let themeRequest = await theme.requests.first
        try check(themeRequest?.prompt.contains("steady motion of a journey") == true
                  && themeRequest?.prompt.contains("counterline") == false,
                  "A supported theme can stand without a speculative emotional reading")
        trace.record("theme_requires_two_days_and_image_verified")
        engine.stop()
    }

    static func probe(at root: URL) {
        let trace = Trace(file: root.appendingPathComponent("native-probe.jsonl"))
        let cal = EKEventStore.authorizationStatus(for: .event)
        let photos = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let calState = cal == .fullAccess ? "readable" : cal == .notDetermined ? "not_requested" : "not_readable"
        let photoState = photos == .authorized ? "readable" : photos == .limited ? "limited" : photos == .notDetermined ? "not_requested" : "not_readable"
        trace.record("macos_permissions", ["calendar": calState, "photos": photoState])
        trace.record("credential_state", ["claude_key_present": String(Secrets.claude() != nil),
                                          "stability_key_present": String(Secrets.stability() != nil),
                                          "stability_source": Secrets.usesCueSpoolStability ? "cuespool_keychain" : "between_notes_keychain"])
    }

    private static func check(_ pass: Bool, _ description: String) throws {
        guard pass else { throw Failure(description) }
    }

    private static func fixtures(at directory: URL) throws -> Inputs {
        let mac = directory.appendingPathComponent("mac")
        let ai = directory.appendingPathComponent("ai")
        let wechat = directory.appendingPathComponent("wechat")
        for folder in [mac, ai, wechat] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try Data("散步以后做版本测试。 PRIVATE_FIXTURE_TOKEN".utf8).write(to: mac.appendingPathComponent("fixture.md"))
        try Data("周末一起走路，随后回家休息。".utf8).write(to: wechat.appendingPathComponent("fixture.txt"))
        let when = Date().addingTimeInterval(-30)
        let node: [String: Any] = ["message": ["id": "fake-1", "author": ["role": "user"],
            "create_time": when.timeIntervalSince1970, "content": ["parts": ["有点累，散步后松了一口气。"]]]]
        try JSONSerialization.data(withJSONObject: [["mapping": ["fake-node": node]]])
            .write(to: ai.appendingPathComponent("conversations.json"))
        let music = directory.appendingPathComponent("playback.sqlite3")
        var db: OpaquePointer?
        guard sqlite3_open(music.path, &db) == SQLITE_OK, let db else { throw Failure("Fixture database") }
        defer { sqlite3_close(db) }
        try check(sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS historyTracks(id TEXT, playtime INTEGER, jsonStr TEXT); DELETE FROM historyTracks; INSERT INTO historyTracks VALUES('fake-track',\(Int64(when.timeIntervalSince1970 * 1000)),'{\"duration\":210000}');", nil, nil, nil) == SQLITE_OK,
                  "Fixture event insert")
        return Inputs(files: mac, ai: ai, wechat: wechat, music: music)
    }
}
