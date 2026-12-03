import AppKit
import AVFoundation

protocol Composer: Sendable {
    func reflect(_ data: [Signal]) async throws -> Reflection
    func track(_ request: MusicRequest, to destination: URL) async throws -> Double
}

struct CloudComposer: Composer {
    let claude: Claude
    let stabilityKey: String
    let candidates: Int
    private let media = StabilityMedia()

    func reflect(_ data: [Signal]) async throws -> Reflection {
        try await claude.reflect(data)
    }

    func track(_ request: MusicRequest, to destination: URL) async throws -> Double {
        try await media.track(request, to: destination, key: stabilityKey, count: candidates)
    }
}

struct ScheduledWork: Codable {
    enum Phase: String, Codable { case armed, claimed, played, expired, unavailable }
    let id: UUID
    let seed: UInt64
    let opens: Date
    let reveal: Date
    let expires: Date
    var phase: Phase

    init(now: Date, duration: TimeInterval, lead: TimeInterval = 8) {
        id = UUID()
        seed = UInt64.random(in: UInt64.min...UInt64.max)
        opens = now
        let latest = max(0, duration - min(2, duration * 0.2))
        reveal = now.addingTimeInterval(Double.random(in: min(lead, latest)...latest))
        expires = now.addingTimeInterval(duration)
        phase = .armed
    }
}

struct MemorySnapshot: Codable {
    let at: Date
    let cues: [Signal]
    let recentEvidence: [String]
    let reading: Reflection
}

struct PlaybackEvidence: Codable {
    let checkedAt: Date
    let validUntil: Date
    let ids: Set<String>
    let affectiveTraits: Set<String>
    let topicTraits: Set<String>

    static let topicTags: Set<String> = ["building", "study", "connection", "movement", "vehicle", "nature"]

    static func key(for job: ScheduledWork) -> String {
        "audio-evidence-v1.\(job.id.uuidString)"
    }
}

struct WorkDependencies: Codable {
    static let prefix = "work-dependencies-v1."
    let idsBySource: [String: Set<String>]
    let photoReferences: Set<String>

    init(_ items: [MemoryItem]) {
        idsBySource = Dictionary(grouping: items, by: \.source).mapValues { Set($0.map(\.id)) }
        photoReferences = Set(items.filter { $0.source == "photos" }.compactMap(\.reference))
    }

    var channels: Set<MemorySource> { Set(idsBySource.keys.compactMap(MemorySource.init(rawValue:))) }

    func uses(_ source: MemorySource, ids: Set<String>? = nil) -> Bool {
        guard let recorded = idsBySource[source.rawValue] else { return false }
        return ids.map { !recorded.isDisjoint(with: $0) } ?? true
    }
}

enum SourceChange {
    case allow, pause, forgetRecord(String), forgetAll
}

@MainActor final class Engine: NSObject, AVAudioPlayerDelegate {
    private let vault: Vault
    private let root: URL
    private let log: Trace
    let sources = Sources()
    private let wechatSource = WeChatLiveSource()
    private var nextWeChatPoll = Date.distantPast
    private var wechatPoll: Task<Void, Never>?
    private(set) var wechatStatus: Verdict = .off
    private var agentWeChatTask: Task<Void, Never>?
    private var nextAgentWeChatAttempt = Date.distantPast
    private(set) var agentWeChatStatus: Verdict = .off
    private let prepareAhead: TimeInterval
    private var inputs: Inputs?
    private(set) var work: ScheduledWork?
    private var nextFetch = Date.distantPast
    private var ingestion: Task<[Feed], Error>?
    private var timer: Timer?
    private var wake: NSObjectProtocol?
    private var preparation: Task<Void, Never>?
    private var previewPreparation: Task<URL, Error>?
    private var dependencyChannels: Set<MemorySource> = []
    private enum PreparationResult { case ready, quiet, unavailable }
    private enum PreparationError: Error { case insufficientEvidence }
    private var preparationResult: PreparationResult?
    private var player: AVAudioPlayer?
    private var finished = false
    private var composer: (any Composer)?
    private let volume: Float
    private let systemAllows: (MemorySource) -> Bool
    private let visiblePhotos: (Set<String>) -> Set<String>

    init(vault: Vault, root: URL, log: Trace, prepareAhead: TimeInterval = 330, volume: Float = 0.55,
         systemAllows: @escaping (MemorySource) -> Bool = Sources.systemAllows,
         visiblePhotos: @escaping (Set<String>) -> Set<String> = Sources.visiblePhotoReferences) {
        self.vault = vault
        self.root = root
        self.log = log
        self.prepareAhead = prepareAhead
        self.volume = volume
        self.systemAllows = systemAllows
        self.visiblePhotos = visiblePhotos
    }

    func configure(_ settings: Inputs, work: ScheduledWork, composer: (any Composer)?) throws {
        try self.vault.set("configuration", Configuration(inputs: settings, work: work))
        try self.vault.set("collection-settings", settings)
        resetPreparation()
        dependencyChannels = []
        self.inputs = settings
        self.work = work
        self.composer = composer
        log.record("armed", ["windowSeconds": String(Int(work.expires.timeIntervalSince(work.opens))),
                             "offsetSeconds": String(Int(work.reveal.timeIntervalSince(work.opens)))])
        start()
    }

    struct Configuration: Codable {
        let inputs: Inputs
        let work: ScheduledWork
    }

    func restore(composer: (any Composer)?) throws -> Bool {
        guard let cfg: Configuration = try vault.get("configuration") else { return false }
        resetPreparation()
        dependencyChannels = try dependencies(for: cfg.work.id)?.channels ?? []
        self.inputs = cfg.inputs
        self.work = cfg.work
        self.composer = composer
        log.record("restored", ["state": cfg.work.phase.rawValue])
        if cfg.work.phase == .claimed { log.record("uncertain_playback_not_repeated") }
        start()
        return true
    }

    func enableCollection(_ settings: Inputs) throws {
        try vault.set("collection-settings", settings)
        inputs = settings
        start()
    }

    func resumeCollection() throws {
        if let settings: Inputs = try vault.get("collection-settings") {
            inputs = settings
            start()
        }
    }

    func memoryCounts() throws -> [String: Int] {
        let items = try vault.recent(after: .distantPast)
        return Dictionary(grouping: items, by: \.source).mapValues(\.count)
    }

    func sourcePolicy() throws -> SourcePolicy {
        try vault.get(SourcePolicy.key) ?? SourcePolicy()
    }

    func agentWeChatAccount() throws -> String {
        try vault.get(AgentWeChat.accountKey) ?? ""
    }

    func configureAgentWeChat(account: String, token: String) throws {
        guard AgentWeChat.validAccount(account), AgentWeChat.validToken(token) else {
            throw Failure("请填写 Agent WeChat 的账号 ID 或别名，以及只读令牌。")
        }
        try changeSource(.wechatAgent, .pause)
        try Secrets.save(Data(token.utf8), AgentWeChat.tokenKey)
        try vault.set(AgentWeChat.accountKey, account)
    }

    private func effectivePolicy(settings: Inputs? = nil) throws -> SourcePolicy {
        let automatic = (settings ?? inputs)?.automatic == true
        var policy = try sourcePolicy()
        policy.enabled = policy.enabled.filter { source in
            if source == .wechat {
                return !automatic || (policy.wechatAuthorizedAt != nil && systemAllows(.wechat))
            }
            if source == .wechatAgent { return automatic && policy.wechatAgentAuthorizedAt != nil }
            return systemAllows(source)
        }
        return policy
    }

    func memories(for source: MemorySource) throws -> [MemoryItem] {
        try vault.recent(after: .distantPast).filter { $0.source == source.rawValue }
    }

    private func dependencies(for id: UUID) throws -> WorkDependencies? {
        try vault.get(WorkDependencies.prefix + id.uuidString)
    }

    @discardableResult
    func changeSource(_ source: MemorySource, _ change: SourceChange, now: Date = .now) throws -> Bool {
        var policy = try sourcePolicy()
        let removed: Set<String>?
        let matchingIDs: Set<String>?
        switch change {
        case .allow:
            guard systemAllows(source) else { throw Failure("请先在系统设置授权" + source.title) }
            if source == .wechatAgent {
                guard AgentWeChat.validAccount(try agentWeChatAccount()), Secrets.read(AgentWeChat.tokenKey) != nil else {
                    throw Failure("请先保存 Agent WeChat 连接。")
                }
            }
            let fresh = policy.enabled.insert(source).inserted
            guard fresh || (source == .wechat && policy.wechatAuthorizedAt == nil) else { return false }
            if source == .wechat { policy.wechatAuthorizedAt = now }
            if source == .wechatAgent { policy.wechatAgentAuthorizedAt = now }
            removed = nil
            matchingIDs = nil
        case .pause:
            guard policy.enabled.remove(source) != nil else { return false }
            if source == .wechat { policy.wechatAuthorizedAt = nil }
            if source == .wechatAgent { policy.wechatAgentAuthorizedAt = nil }
            removed = nil
            matchingIDs = nil
        case .forgetRecord(let id):
            guard try memories(for: source).contains(where: { $0.id == id }) else { return false }
            removed = [id]
            matchingIDs = [id]
        case .forgetAll:
            policy.ignoreThrough[source.rawValue] = max(now, policy.ignoreThrough[source.rawValue] ?? .distantPast)
            removed = Set(try memories(for: source).map(\.id))
            matchingIDs = nil
        }
        let enabling: Bool
        if case .allow = change { enabling = true } else { enabling = false }

        let canceled = try vault.transaction { () -> ScheduledWork? in
            var canceled: ScheduledWork?
            if !enabling, let config: Configuration = try vault.get("configuration"), config.work.phase == .armed {
                let proof = try dependencies(for: config.work.id)
                let affected = proof?.uses(source, ids: matchingIDs)
                    ?? FileManager.default.fileExists(atPath: cloudFile(config.work).path)
                if affected {
                    var job = config.work
                    job.phase = .unavailable
                    try vault.set("configuration", Configuration(inputs: config.inputs, work: job))
                    canceled = job
                }
            }
            if let removed {
                try vault.forget(removed)
                try removeDerivedMemories(for: source, matching: matchingIDs, removed: removed)
            }
            try vault.set(SourcePolicy.key, policy)
            return canceled
        }

        if !enabling {
            ingestion?.cancel()
            previewPreparation?.cancel()
        }
        if source == .wechat {
            wechatPoll?.cancel()
            nextWeChatPoll = .distantPast
            if policy.wechatAuthorizedAt == nil { wechatStatus = .off }
        }
        if source == .wechatAgent {
            agentWeChatTask?.cancel()
            nextAgentWeChatAttempt = .distantPast
            agentWeChatStatus = policy.wechatAgentAuthorizedAt == nil ? .off : .empty
        }
        if let canceled {
            if work?.id == canceled.id {
                work = canceled
                resetPreparation()
                dependencyChannels = []
            }
            discardPendingAudio(canceled)
            log.record("pending_audio_withheld", ["reason": removed == nil ? "source_disabled" : "memory_deleted"])
        }
        if enabling, inputs == nil { try enableCollection(Inputs(automatic: true)) }
        nextFetch = .distantPast
        log.record("source_setting_changed", ["source": source.rawValue,
                   "action": enabling ? "enabled" : removed == nil ? "paused" : "forgotten"])
        return canceled != nil
    }

    private func removeDerivedMemories(for source: MemorySource, matching ids: Set<String>?,
                                       removed: Set<String>) throws {
        var indexed = Set<String>()
        for key in try vault.valueKeys(prefix: WorkDependencies.prefix) {
            let id = String(key.dropFirst(WorkDependencies.prefix.count))
            indexed.insert(id)
            guard let proof: WorkDependencies = try vault.get(key), proof.uses(source, ids: ids) else { continue }
            try vault.removeValue("reading." + id)
            try vault.removeValue("audio-evidence-v1." + id)
            try vault.removeValue(key)
        }
        for key in try vault.valueKeys(prefix: "reading.") where !indexed.contains(String(key.dropFirst("reading.".count))) {
            guard let snapshot: MemorySnapshot = try vault.get(key),
                  snapshot.cues.contains(where: { $0.source == source.rawValue }) else { continue }
            try vault.removeValue(key)
            try vault.removeValue("audio-evidence-v1." + String(key.dropFirst("reading.".count)))
        }
        for key in try vault.valueKeys(prefix: "audio-evidence-v1.") {
            guard let receipt: PlaybackEvidence = try vault.get(key), !receipt.ids.isDisjoint(with: removed) else { continue }
            try vault.removeValue(key)
        }
    }

    private func discardPendingAudio(_ job: ScheduledWork) {
        let url = cloudFile(job)
        if FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) }
            catch { log.record("pending_audio_cleanup_failed") }
        }
    }

    var isPlaying: Bool { player?.isPlaying == true }
    var currentAudioTime: TimeInterval { player?.currentTime ?? 0 }
    var finishedPlayback: Bool { finished }
    var audioURL: URL? {
        guard let work else { return nil }
        return folder(work).appendingPathComponent("间响.wav")
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let wake {
            NSWorkspace.shared.notificationCenter.removeObserver(wake)
            self.wake = nil
        }
        resetPreparation()
        ingestion?.cancel()
        wechatPoll?.cancel()
        agentWeChatTask?.cancel()
        previewPreparation?.cancel()
        player?.stop()
    }

    private func resetPreparation() {
        preparation?.cancel()
        preparation = nil
        preparationResult = nil
    }

    private func start() {
        guard inputs != nil, timer == nil else { return }
        tick()
        let clock = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(clock, forMode: .common)
        timer = clock
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                 object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick(now: Date = .now) {
        guard let settings = inputs else { return }
        if settings.automatic == true { startAgentWeChat(now: now) }
        let fetchDue = now >= nextFetch
        let wechatPending = pollWeChat(settings: settings, now: now)
        let collectionPending = fetchDue || ingestion != nil || wechatPending
        if fetchDue, ingestion == nil {
            nextFetch = now.addingTimeInterval(600)
            Task {
                do { _ = try await ingest(settings, now: now) }
                catch { log.record("remember_error") }
            }
        }
        guard let job = work, job.phase == .armed else { return }
        do {
            if !dependencyChannels.allSatisfy({ $0 == .wechat && settings.automatic != true || systemAllows($0) }) {
                try transition(.unavailable)
                resetPreparation()
                discardPendingAudio(job)
                log.record("pending_audio_withheld", ["reason": "system_source_revoked"])
                return
            }
            if now > job.expires {
                try transition(.expired)
                resetPreparation()
                log.record("expired")
                return
            }
            if now >= job.reveal.addingTimeInterval(-prepareAhead), preparation == nil, preparationResult == nil,
               !collectionPending {
                preparation = Task {
                    let result: PreparationResult
                    do {
                        _ = try await prepare(job, now: .now)
                        result = .ready
                    } catch is CancellationError {
                        return
                    } catch PreparationError.insufficientEvidence {
                        result = .quiet
                    } catch {
                        result = .unavailable
                    }
                    guard !Task.isCancelled, work?.id == job.id, work?.phase == .armed else { return }
                    preparationResult = result
                    preparation = nil
                }
            }
            if now >= job.reveal, let preparationResult {
                switch preparationResult {
                case .ready:
                    guard !collectionPending else { return }
                    if let reason = try invalidationReason(for: job, now: now) {
                        try transition(.unavailable)
                        if ["source_access_unavailable", "photo_access_changed"].contains(reason) { discardPendingAudio(job) }
                        log.record("pending_audio_withheld", ["reason": reason])
                    } else {
                        try play(job)
                    }
                case .quiet:
                    try transition(.unavailable)
                    log.record("window_ended_quietly")
                case .unavailable:
                    try transition(.unavailable)
                    log.record("no_cloud_audio_to_play")
                }
            }
        } catch {
            log.record("engine_error", ["stage": "schedule_or_playback"])
        }
    }

    private func pollWeChat(settings: Inputs, now: Date) -> Bool {
        guard settings.automatic == true else { return false }
        if wechatPoll != nil { return true }
        guard now >= nextWeChatPoll else { return false }
        nextWeChatPoll = now.addingTimeInterval(6)
        guard let policy = try? sourcePolicy(), policy.enabled.contains(.wechat), let authorizedAt = policy.wechatAuthorizedAt
        else { return false }
        wechatPoll = Task {
            defer { wechatPoll = nil }
            let batch = await wechatSource.poll(authorizedAt: authorizedAt)
            do {
                try Task.checkCancellation()
                let current = try sourcePolicy()
                guard current.wechatAuthorizedAt == authorizedAt, current.enabled.contains(.wechat) else { return }
                if systemAllows(.wechat) {
                    try vault.append(batch.items.filter(current.permits))
                    await wechatSource.acknowledge(batch.items)
                }
                guard !Task.isCancelled else { return }
                if batch.verdict != wechatStatus || !batch.items.isEmpty {
                    log.record("wechat_live", ["status": batch.verdict.rawValue, "observed": String(batch.items.count)])
                }
                wechatStatus = batch.verdict
            } catch is CancellationError {
                return
            } catch {
                log.record("wechat_live_local_error")
            }
        }
        return true
    }

    private func startAgentWeChat(now: Date) {
        guard agentWeChatTask == nil, now >= nextAgentWeChatAttempt else { return }
        nextAgentWeChatAttempt = now.addingTimeInterval(6)
        guard let policy = try? sourcePolicy(), policy.enabled.contains(.wechatAgent),
              let authorizedAt = policy.wechatAgentAuthorizedAt, let account = try? agentWeChatAccount()
        else { return }
        guard let data = Secrets.read(AgentWeChat.tokenKey), let token = String(data: data, encoding: .utf8) else {
            revokeAgentWeChat()
            return
        }
        agentWeChatTask = Task {
            defer { agentWeChatTask = nil }
            do {
                try await AgentWeChat.listen(account: account, token: token, authorizedAt: authorizedAt, ready: {
                    if !Task.isCancelled { self.agentWeChatStatus = .limited }
                }, receive: { item in
                    let current = try self.sourcePolicy()
                    guard !Task.isCancelled, current.wechatAgentAuthorizedAt == authorizedAt, current.permits(item) else { return }
                    try self.vault.append([item])
                })
                if !Task.isCancelled { agentWeChatStatus = .unavailable }
            } catch AgentWeChat.ConnectionError.unauthorized {
                if !Task.isCancelled { revokeAgentWeChat() }
            } catch {
                if !Task.isCancelled { agentWeChatStatus = .unavailable }
            }
        }
    }

    private func revokeAgentWeChat() {
        do { try changeSource(.wechatAgent, .pause) }
        catch { log.record("wechat_agent_revoke_error") }
        agentWeChatStatus = .denied
    }

    private func invalidationReason(for job: ScheduledWork, now: Date) throws -> String? {
        guard let evidence: PlaybackEvidence = try vault.get(PlaybackEvidence.key(for: job)) else {
            return "missing_evidence_receipt"
        }
        guard let proof = try dependencies(for: job.id) else { return "missing_source_permissions_receipt" }
        let allowed = try effectivePolicy()
        guard proof.channels.isSubset(of: allowed.enabled) else { return "source_access_unavailable" }
        guard visiblePhotos(proof.photoReferences) == proof.photoReferences else { return "photo_access_changed" }
        guard evidence.checkedAt <= now, now < evidence.validUntil else { return "evidence_expired" }
        guard try vault.containsAllEvidence(evidence.ids) else { return "supporting_observation_missing" }

        if !evidence.affectiveTraits.isEmpty {
            let newer = try vault.recent(after: evidence.checkedAt)
            for observation in newer where observation.time > evidence.checkedAt && observation.time <= now
                && allowed.permits(observation) && ["ai", "wechat"].contains(observation.source)
                && observation.kind == "author-message" {
                let topics = PlaybackEvidence.topicTags.intersection(observation.tags)
                if !evidence.topicTraits.isEmpty, !topics.isEmpty, topics.isDisjoint(with: evidence.topicTraits) {
                    continue
                }
                let traits = Motifs.affective.intersection(observation.tags)
                if !traits.isEmpty, traits.isDisjoint(with: evidence.affectiveTraits) {
                    return "newer_affective_evidence"
                }
            }
        }
        return nil
    }

    func ingest(_ settings: Inputs, now: Date = .now, label: String = "source") async throws -> [Feed] {
        if let ingestion { return try await ingestion.value }
        let policy = try sourcePolicy()
        let checkpoint: IngestCheckpoint = (try vault.get("ingest-180-v1")) ?? .init()
        let task = Task {
            let batch = await sources.collect(settings, policy: policy, now: now, checkpoint: checkpoint)
            try Task.checkCancellation()
            let current = try effectivePolicy(settings: settings)
            let observations = batch.feeds.flatMap(\.items).filter(current.permits)
            try vault.append(observations, checkpoint: batch.checkpoint)
            for feed in batch.feeds {
                log.record(label, ["name": feed.name, "status": feed.verdict.rawValue, "observed": String(feed.items.count)])
            }
            nextFetch = .now.addingTimeInterval(batch.hasBacklog ? 45 : 600)
            log.record("ingestion_saved", ["backlog": String(batch.hasBacklog),
                                          "new_batch_observations": String(observations.count)])
            return batch.feeds
        }
        ingestion = task
        defer { ingestion = nil }
        return try await task.value
    }

    private func transition(_ phase: ScheduledWork.Phase) throws {
        guard var updated = work, let inputs else { throw Failure("调度状态不可用") }
        updated.phase = phase
        try vault.set("configuration", Configuration(inputs: inputs, work: updated))
        work = updated
    }

    private func folder(_ job: ScheduledWork) -> URL {
        root.appendingPathComponent("works", isDirectory: true).appendingPathComponent(job.id.uuidString, isDirectory: true)
    }

    private func storedMemory(now: Date) throws -> [MemoryItem] {
        let policy = try effectivePolicy()
        let items = try vault.recent(after: now.addingTimeInterval(-365 * 86_400)).filter { item in
            guard policy.permits(item) else { return false }
            if item.source == MemorySource.wechatAgent.rawValue {
                return item.time > (policy.wechatAgentAuthorizedAt ?? .distantFuture)
            }
            guard inputs?.automatic == true, item.source == "wechat" else { return true }
            return item.kind == WeChatPreview.kind && item.time > (policy.wechatAuthorizedAt ?? .distantFuture)
        }
        let photoRefs = Set(items.filter { $0.source == "photos" }.compactMap(\.reference))
        let allowedPhotos = visiblePhotos(photoRefs)
        return items.filter { $0.source != "photos" || $0.reference.map(allowedPhotos.contains) == true }
    }

    private func cloudFile(_ job: ScheduledWork) -> URL {
        folder(job).appendingPathComponent("stable-audio.wav")
    }

    private func prepare(_ job: ScheduledWork, now: Date, live: (any Composer)? = nil,
                         evidence: [MemoryItem]? = nil, seconds: Int = 120) async throws -> URL {
        try Task.checkCancellation()
        let ready = cloudFile(job)
        let background = live == nil
        if FileManager.default.fileExists(atPath: ready.path) { return ready }
        guard let composer = live ?? composer else { throw CloudError.missingKey }
        let memories = try (evidence ?? storedMemory(now: now)).filter { $0.time <= now }
        let projection = projectMemory(memories, now: now)
        let cueList = projection.cues
        let currentAuthors = cueList.filter {
            $0.dayBand == "last-3-days" && ["ai", "wechat"].contains($0.source)
                && $0.context == "author-message" && !Motifs.affective.isDisjoint(with: $0.traits)
        }
        let theme = recurringTheme(in: memories, now: now)
        if background, theme == nil, currentAuthors.isEmpty {
            log.record("music_skipped", ["reason": "no_current_supported_material"])
            throw PreparationError.insufficientEvidence
        }
        let dependencies = WorkDependencies(projection.usedItems + (theme?.support ?? []))
        try vault.set(WorkDependencies.prefix + job.id.uuidString, dependencies)
        if background { dependencyChannels = dependencies.channels }
        let reading: Reflection?
        do {
            let result = try await composer.reflect(cueList)
            try Task.checkCancellation()
            try vault.set("reading.\(job.id.uuidString)", MemorySnapshot(at: now, cues: cueList,
                          recentEvidence: projection.evidence, reading: result))
            reading = result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            log.record("reflection_unavailable")
            reading = nil
        }
        let citedAuthors = currentAuthors.filter { reading?.evidence.contains($0.ref) == true }
        let grounded = reading.map { ["medium", "high"].contains($0.certainty) } == true && !citedAuthors.isEmpty
        if background, theme == nil, !grounded {
            log.record("music_skipped", ["reason": "reflection_lacks_current_support"])
            throw PreparationError.insufficientEvidence
        }
        let mixed = grounded && citedAuthors.contains {
            $0.traits.contains("anticipation") && $0.traits.contains("strain")
        }
        let usable = grounded ? citedAuthors : background ? [] : cueList
        var traits = usable.flatMap { cue in
            cue.traits.filter {
                !["unclear", "scheduled", "music"].contains($0) && (grounded || !Motifs.affective.contains($0))
            }
        }
        if let theme { traits.append(theme.tag) }
        let counts = Dictionary(grouping: traits, by: { $0 }).mapValues(\.count)
        let ranked = counts.keys.sorted { a, b in
            counts[a, default: 0] == counts[b, default: 0] ? a < b : counts[a, default: 0] > counts[b, default: 0]
        }
        let subjects: [String: String] = [
            "relief": "a sense of release after steady attention", "strain": "gentle tension gradually loosening",
            "connection": "a feeling of companionship", "building": "patient craft and a sense of small progress",
            "focus": "quiet concentration", "study": "slowly finding clarity", "nature": "open space and natural stillness",
            "movement": "a measured sense of movement", "vehicle": "the steady motion of a journey",
            "transition": "moving gently into a new phase", "anticipation": "subtle anticipation",
            "rest": "a quiet pause", "night": "a subdued night atmosphere", "quiet": "quiet reflection"
        ]
        let subject = subjects[theme?.tag ?? ranked.first ?? ""] ?? "quiet concentration with a small lift of warmth"
        let style: Style = traits.contains("movement") && !traits.contains("strain") ? .lofi
            : traits.contains("relief") || traits.contains("warmth") ? .warm : .healing
        let development = mixed
            ? "Keep the opening motif recognizable. Introduce a restrained counterline for hesitation underneath the forward motion, and let both lines meet at the early lift."
            : "Let the contrasting section develop the same motif and lead to an audible early lift."
        let brief = """
        A complete, emotionally restrained instrumental for attentive listening, with \(subject).
        A distinct singable motif, natural acoustic phrasing, a supported lower register, and clear harmonic development.
        \(development) Keep the quiet moments purposeful and end with a complete cadence.
        """
        let seed = Int(job.seed % 4_294_967_292) + 1
        let request = MusicRequest(prompt: brief, style: style, bpm: style.bpm, seconds: seconds, seed: seed, forVideo: false)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: folder(job), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        log.record("stable_audio_requested", ["engine": "stable-audio-3", "seconds": String(seconds), "bpm": String(request.bpm),
                                             "cues": String(cueList.count), "confidence": reading?.certainty ?? "unavailable"])
        let duration: Double
        do {
            duration = try await composer.track(request, to: ready)
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled { discardPendingAudio(job) }
            throw error
        }
        if background {
            let personal = grounded ? citedAuthors.compactMap { projection.latestByReference[$0.ref] } : []
            let cited = grounded ? (reading?.evidence ?? []).compactMap { projection.latestByReference[$0] } : []
            let support = cited + (theme?.support ?? [])
            var validUntil = min(job.expires, theme?.validUntil ?? job.expires)
            if let oldest = personal.map(\.time).min() {
                validUntil = min(validUntil, now.addingTimeInterval(2 * 3_600), oldest.addingTimeInterval(3 * 86_400))
            }
            let personalTraits = personal.flatMap(\.tags)
            let evidence = PlaybackEvidence(checkedAt: now, validUntil: validUntil, ids: Set(support.map(\.id)),
                                            affectiveTraits: Motifs.affective.intersection(personalTraits),
                                            topicTraits: PlaybackEvidence.topicTags.intersection(personalTraits))
            try vault.set(PlaybackEvidence.key(for: job), evidence)
        }
        log.record("stable_audio_ready", ["durationSeconds": String(format: "%.2f", duration)])
        return ready
    }

    private func recurringTheme(in memories: [MemoryItem], now: Date)
        -> (tag: String, support: [MemoryItem], validUntil: Date)? {
        let recent = memories.filter { $0.time >= now.addingTimeInterval(-90 * 86_400) }
            .sorted { ($0.time, $0.id) > ($1.time, $1.id) }
        let authors = recent.filter { ["ai", "wechat"].contains($0.source) && $0.kind == "author-message" }
        let images = recent.filter { $0.source == "photos" && ["scene", "video-thumbnail"].contains($0.kind) }
        let cutoff = now.addingTimeInterval(-14 * 86_400)
        for tag in ["vehicle", "nature", "movement"] {
            var days = Set<Date>()
            var twoDays: [MemoryItem] = []
            for author in authors where author.tags.contains(tag) {
                if days.insert(Calendar.current.startOfDay(for: author.time)).inserted { twoDays.append(author) }
                if twoDays.count == 2 { break }
            }
            guard twoDays.count == 2, let image = images.first(where: { $0.tags.contains(tag) }) else { continue }
            let support = twoDays + [image]
            let dates = support.map(\.time).sorted()
            guard dates[2] >= cutoff else { continue }
            return (tag, support, min(dates[0].addingTimeInterval(90 * 86_400),
                                      dates[2].addingTimeInterval(14 * 86_400)))
        }
        return nil
    }

    func preview(_ settings: Inputs, with composer: any Composer, seconds: Int = 60) async throws -> URL {
        _ = try await ingest(settings, label: "preview_source")
        try enableCollection(settings)
        let now = Date()
        let items = try storedMemory(now: now)
        guard !items.isEmpty else { throw Failure("目前没有读到可用于创作的本机线索。请在系统设置检查授权后再试。") }
        let job = ScheduledWork(now: now, duration: 0)
        log.record("preview_started", ["work": job.id.uuidString, "sources": String(Set(items.map(\.source)).count),
                                       "evidence": String(items.count)])
        guard previewPreparation == nil else { throw Failure("已有一首作品正在试听") }
        let task = Task { try await prepare(job, now: now, live: composer, evidence: items, seconds: seconds) }
        previewPreparation = task
        defer { previewPreparation = nil }
        let result: URL
        do {
            result = try await task.value
            guard !task.isCancelled else { throw CancellationError() }
        } catch {
            log.record("preview_failed", ["work": job.id.uuidString])
            throw error
        }
        let playback = try AVAudioPlayer(contentsOf: result)
        playback.volume = volume
        playback.delegate = self
        finished = false
        player = playback
        let beganPlayback = playback.play()
        log.record("preview_finished", ["work": job.id.uuidString, "playbackStarted": String(beganPlayback),
                                        "durationSeconds": String(format: "%.2f", playback.duration)])
        return result
    }

    private func play(_ job: ScheduledWork) throws {
        let output = folder(job).appendingPathComponent("间响.wav")
        try Data(contentsOf: cloudFile(job)).write(to: output, options: .atomic)
        _ = chmod(output.path, 0o600)
        let playback = try AVAudioPlayer(contentsOf: output)
        playback.delegate = self
        playback.volume = volume
        guard playback.prepareToPlay() else { throw Failure("无法准备音频") }
        try transition(.claimed)
        player = playback
        guard playback.play() else {
            log.record("audio_start_failed")
            return
        }
        log.record("audio_started", ["route": "stable_audio", "durationSeconds": String(format: "%.2f", playback.duration)])
        try transition(.played)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.finished = flag
            self.log.record("audio_finished", ["success": String(flag)])
        }
    }
}
