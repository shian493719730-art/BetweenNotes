// Ported from CueSpool 60ba4d9. Copyright (c) 2026 CueSpool contributors. MIT, see LICENSE-CueSpool.
import AVFoundation
import Foundation

enum CloudError: LocalizedError, Equatable {
    case missingKey, network, filtered, timedOut, incompatibleAudio, incompatibleBalance
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .missingKey: return "请在《间响》连接 Stability。"
        case .network: return "无法连接云端，请检查网络后重试。"
        case .filtered: return "内容未通过服务检查，请修改描述后重试。"
        case .timedOut: return "等待云端超时，可稍后重试。"
        case .incompatibleAudio: return "云端音轨损坏、近乎无声，或与请求时长不符。"
        case .incompatibleBalance: return "未能读取 Stability 余额，请稍后再查。"
        case .http(401): return "Stability 密钥无效或已撤销。"
        case .http(402): return "Stability 额度不足。"
        case .http(403): return "服务未接受这条描述，请修改后重试。"
        case .http(429): return "云端请求太多，请稍后重试。"
        case .http(let code): return "云端服务返回错误（\(code)）。"
        }
    }
}


final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
    func check() throws { if isCancelled { throw CancellationError() } }
}

struct MusicRequest: Sendable {
    var prompt: String
    var style: Style = .warm
    var bpm: Int = 88
    var seconds: Int = 15
    var seed: Int = 42
    var loop = false
    var forVideo = true

    var modelPrompt: String {
        let ending = loop ? "Arrange a loop with a gentle matching start and end." : "End with a gentle natural resolution."
        let profile = style.profile
        let cues = MusicCues(self)
        let lead = (cues.requestedInstrument ?? profile.lead).english
        let drums = cues.drums ? "" : " No percussion."
        let purpose = forVideo ? "vlog background music" : "music for attentive standalone listening"
        let space = forVideo ? "; give speech room" : ""
        return "\(prompt) Instrumental \(purpose), \(profile.english), \(cues.feel.rawValue) mood. Lead with \(lead), with \(profile.harmony.english) in support. Target \(bpm) BPM and \(seconds) seconds\(space). \(ending) No vocals or humming.\(drums)"
    }
}


struct StabilityMedia: Sendable {
    static let creditsPage = URL(string: "https://platform.stability.ai/dashboard/billing")!

    let session: URLSession
    let pollInterval: Duration

    init(session: URLSession? = nil, pollInterval: Duration = .seconds(5)) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 180
        self.session = session ?? URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        self.pollInterval = pollInterval
    }

    func audio(_ fields: [(String, String)], key: String) async throws -> Data {
        let path = "v2beta/audio/stable-audio/text-to-audio"
        let (job, status) = try await send(path, fields: fields, key: key, accept: "audio/*", maxBytes: 8192)
        guard status == 202, let id = try? JSONDecoder().decode(Job.self, from: job).id,
              id.utf8.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw CloudError.incompatibleAudio
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(240))
        while clock.now < deadline {
            try await Task.sleep(for: pollInterval)
            let (result, status) = try await send("v2beta/audio/results/\(id)", key: key, accept: "audio/*",
                                                  maxBytes: 22 * 1024 * 1024)
            if status == 200 { return result }
            guard status == 202 else { throw CloudError.incompatibleAudio }
        }
        throw CloudError.timedOut
    }

    func balance(key: String) async throws -> Double {
        let (data, status) = try await send("v1/user/balance", key: key, accept: "application/json", maxBytes: 8192)
        guard status == 200, let balance = try? JSONDecoder().decode(Balance.self, from: data),
              balance.credits.isFinite, balance.credits >= 0 else { throw CloudError.incompatibleBalance }
        return balance.credits
    }

    private struct Job: Decodable { let id: String }
    private struct Balance: Decodable { let credits: Double }

    private func send(_ path: String, fields: [(String, String)]? = nil, key: String, accept: String,
                      maxBytes: Int) async throws -> (Data, Int) {
        try Task.checkCancellation()
        let url = URL(string: "https://api.stability.ai/\(path)")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let fields {
            let boundary = UUID().uuidString
            request.httpMethod = "POST"
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            let form = fields.map { name, value in
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
            }.joined() + "--\(boundary)--\r\n"
            request.httpBody = Data(form.utf8)
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            if (error as? URLError)?.code == .timedOut { throw CloudError.timedOut }
            throw CloudError.network
        }
        guard let http = response as? HTTPURLResponse else { throw CloudError.network }
        guard (200...299).contains(http.statusCode) else { throw CloudError.http(http.statusCode) }
        if http.value(forHTTPHeaderField: "finish-reason") == "CONTENT_FILTERED" { throw CloudError.filtered }
        guard data.count <= maxBytes else {
            switch accept {
            case "application/json": throw CloudError.incompatibleBalance
            default: throw CloudError.incompatibleAudio
            }
        }
        return (data, http.statusCode)
    }
}


struct MusicCues {
    let feel: MusicalColor
    let requestedInstrument: MusicVoice?
    let drums: Bool

    init(_ request: MusicRequest) {
        let words = request.prompt.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        func contains(_ variants: [String]) -> Bool { variants.contains { words.contains($0) } }
        let moods: [(MusicalColor, [String])] = [
            (.eerie, ["悬疑", "诡异", "mystery", "eerie"]),
            (.tense, ["紧张", "紧迫", "惊险", "tense", "suspense"]),
            (.sad, ["悲伤", "失落", "忧伤", "melancholy", "sad"]),
            (.energetic, ["热血", "激昂", "冲刺", "energetic", "triumphant"]),
            (.calm, ["治愈", "心安", "平静", "舒缓", "calm", "peaceful"]),
            (.playful, ["俏皮", "搞笑", "轻快", "playful", "upbeat"]),
            (.festive, ["喜庆", "festive"]),
            (.warm, ["温馨", "温暖", "怀念", "warm", "nostalgic"]),
        ]
        feel = moods.first { contains($0.1) }?.0 ?? request.style.profile.feel
        let palette: [(MusicVoice, [String])] = [
            (.electricPiano, ["电钢琴", "electric piano"]),
            (.piano, ["钢琴独奏", "钢琴为主", "主奏钢琴", "solo piano", "prominent piano"]),
            (.pluckedZither, ["古筝", "guzheng", "zither"]),
            (.flute, ["竹笛", "长笛", "bamboo flute", "solo flute"]),
            (.electricGuitar, ["电吉他", "electric guitar"]),
            (.nylon, ["木吉他", "指弹", "acoustic guitar", "fingerpicked guitar"]),
            (.strings, ["弦乐为主", "主奏弦乐", "lead strings"]),
            (.piano, ["钢琴", "piano"]),
        ]
        requestedInstrument = palette.first { contains($0.1) }?.0
        drums = !contains(["不要鼓", "无鼓伴奏", "不加鼓", "无鼓 ", "无鼓，", "无鼓、", "无鼓；", "无鼓。", "不带鼓", "no drums", "drumless", "no percussion"])
            && !words.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).hasSuffix("无鼓")
    }
}


struct CloudMusicPrompt {
    let request: MusicRequest

    func seed(candidate: Int) -> Int { max(1, request.seed) + candidate }

    func fields(candidate: Int) -> [(String, String)] {
        let style = request.style.profile
        let cues = MusicCues(request)
        let lead = (cues.requestedInstrument ?? style.lead).english
        let pulse = cues.drums ? style.groove.descriptionForCloud : "no percussion"
        let production = candidate == 0
            ? "Warm, clean stereo with natural articulation and controlled transients."
            : "Clean stereo alternate with different voicings and articulations. Keep the opening as musically full as the main theme."
        let purpose = request.forVideo ? "for video" : "for attentive standalone listening"
        let space = request.forVideo ? " Keep room for narration." : ""
        let prompt = """
        TrackType: Music. Instrumental \(style.english) \(purpose), approximately \(request.bpm) BPM and \(request.seconds) seconds.
        User brief: \(request.prompt)
        Production notes where consistent with the brief: \(lead), supported by \(style.harmony.english); \(pulse). \(cues.feel.rawValue) mood.
        Arrangement: \(arrangement)
        \(production) Use harmony, register or rhythm for contrast without a volume jump.\(space) No voice, humming, crowd noise, or abrupt cuts. Original composition only.
        """
        return [("model", "stable-audio-3"), ("prompt", prompt), ("duration", String(request.seconds)),
                ("seed", String(seed(candidate: candidate))), ("steps", "8"),
                ("cfg_scale", candidate == 0 ? "3" : "2"), ("output_format", "wav")]
    }

    private var arrangement: String {
        let seconds = request.seconds
        let opening = "Start the motif in the first beat with immediate harmonic or low-register support from the requested instruments. Use lower notes or voicings for solo material. Skip empty pads, long fades and slow layer-by-layer introductions."
        if request.loop {
            return "\(opening) Establish the repeating groove or harmonic movement immediately. Any small variation happens in the first half. Return to the same harmonic and rhythmic point for a seamless loop with no fade."
        }
        if seconds <= 8 {
            return "\(opening) Use one complete phrase, with its strongest gesture near the middle and a clean resolution before the cut."
        }
        let peakStart = seconds * 36 / 100
        let peakEnd = seconds / 2
        if seconds <= 20 {
            return "\(opening) State the full theme by 2 seconds. Give it one clear lift around \(peakStart)–\(peakEnd) seconds and use the remaining time to develop and resolve the phrase. Skip a separate bridge."
        }
        let intro = min(3, max(1, seconds / 24))
        let theme = min(6, max(2, seconds / 16))
        let bridgeStart = seconds * 22 / 100
        let bridgeEnd = seconds * 32 / 100
        let resolve = seconds * 88 / 100
        return """
        \(opening) If an intro is needed, keep it under \(intro) seconds. State the full theme by \(theme) seconds. Keep meaningful arrangement underneath it throughout the opening. If a bridge fits the style, make it a brief contrast around \(bridgeStart)–\(bridgeEnd) seconds. Deliver the first peak or a clear harmonic or textural lift around \(peakStart)–\(peakEnd) seconds. Carry that energy into a developed return with an optional second lift. Begin the natural resolution around \(resolve) seconds.
        """
    }
}

extension MusicGroove {
    fileprivate var descriptionForCloud: String {
        switch self {
        case .fingerpick: return "natural fingerpicked pulse"
        case .shuffle: return "relaxed swung pulse, brushed drums"
        case .rock: return "steady backbeat with live drums"
        case .electronic: return "controlled electronic pulse and kick"
        case .broken: return "a soft, slightly syncopated pocket"
        case .lyrical: return "sparse lyrical phrases and light rhythmic accompaniment"
        case .drone: return "slow rhythmic movement with ample silence"
        case .pulse: return "a restrained repeating ostinato"
        case .orchestral: return "measured orchestral accents with gradual development"
        case .festival: return "lively traditional percussion with clear accents"
        case .waltz: return "a gently lilting waltz pulse"
        case .opening: return "a clear opening accent and short intro phrase"
        case .ending: return "an understated pulse that settles toward the end"
        case .transition: return "one concise rise and landing accent"
        }
    }
}


private struct CloudAudioMetrics {
    let duration: Double
    let gain: Float
    let score: Double

    init(_ url: URL, seconds: Int, token: Cancellation) throws {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let duration = Double(file.length) / format.sampleRate
        guard (1...2).contains(format.channelCount), (16_000...96_000).contains(format.sampleRate),
              abs(duration - Double(seconds)) <= max(0.35, Double(seconds) * 0.03),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw CloudError.incompatibleAudio
        }

        var sum = 0.0
        var peak: Float = 0
        var clipped = 0
        var samples = 0
        var active = 0
        var blocks = 0
        while file.framePosition < file.length {
            try token.check()
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { throw CloudError.incompatibleAudio }
            var blockEnergy = 0.0
            var count = 0
            for c in 0..<Int(format.channelCount) {
                for frame in 0..<Int(buffer.frameLength) {
                    let sample = channels[c][frame]
                    guard sample.isFinite else { throw CloudError.incompatibleAudio }
                    peak = max(peak, abs(sample))
                    if abs(sample) > 0.99 { clipped += 1 }
                    blockEnergy += Double(sample * sample)
                    count += 1
                }
            }
            sum += blockEnergy
            samples += count
            blocks += 1
            if blockEnergy / Double(count) > 0.000032 { active += 1 }
        }
        let rms = sqrt(sum / Double(max(1, samples)))
        let continuity = Double(active) / Double(max(1, blocks))
        let clipRatio = Double(clipped) / Double(max(1, samples))
        guard rms > 0.0008, peak > 0.005, continuity > 0.15, clipRatio < 0.05 else {
            throw CloudError.incompatibleAudio
        }
        self.duration = duration
        gain = min(0.89 / peak, Float(0.10 / rms), 4)
        score = continuity - 12 * clipRatio - abs(duration - Double(seconds)) / Double(seconds)
    }

    func master(_ input: URL, to output: URL, loop: Bool, token: Cancellation) throws {
        let reader = try AVAudioFile(forReading: input)
        let format = reader.processingFormat
        let writer = try AVAudioFile(forWriting: output, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false
        ])
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else { throw CloudError.incompatibleAudio }
        let rampFrames = max(1, Int64(format.sampleRate * 0.018))
        while reader.framePosition < reader.length {
            try token.check()
            let start = reader.framePosition
            try reader.read(into: buffer)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { throw CloudError.incompatibleAudio }
            for frame in 0..<Int(buffer.frameLength) {
                let position = start + Int64(frame)
                let edge = min(position, reader.length - 1 - position)
                let ramp = loop ? 1 : min(1, Float(edge) / Float(rampFrames))
                for channel in 0..<Int(format.channelCount) { channels[channel][frame] *= gain * ramp }
            }
            try writer.write(from: buffer)
        }
    }
}


enum MusicCategory: String, CaseIterable, Identifiable, Sendable {
    case emotion = "情绪", genre = "题材", scene = "场景"
    var id: Self { self }
    var styles: [Style] { Style.allCases.filter { $0.profile.category == self } }
}

enum MusicVoice: String, Sendable {
    case nylon, piano, electricPiano, pluckedZither, flute, strings, brass, pad
    case synth, electricGuitar, bass, upright, bells, marimba, air, sweep
    case kick, snare, hat, brush, wood, gong

    var english: String {
        switch self {
        case .nylon: "fingerpicked acoustic guitar"
        case .piano: "piano"
        case .electricPiano: "electric piano"
        case .pluckedZither: "plucked zither"
        case .flute: "bamboo flute"
        case .strings: "bowed strings"
        case .brass: "synthesized brass"
        case .pad: "ambient pads"
        case .synth: "analog-style synth"
        case .electricGuitar: "overdriven guitar"
        case .bass: "electric bass"
        case .upright: "upright bass"
        case .bells: "music-box bells"
        case .marimba: "marimba"
        case .air: "filtered texture"
        case .sweep: "noise sweep"
        case .kick: "kick"
        case .snare: "snare"
        case .hat: "hi-hat"
        case .brush: "brushed snare"
        case .wood: "woodblock"
        case .gong: "gong"
        }
    }
}

enum MusicalColor: String, Sendable {
    case warm, calm, eerie, tense, sad, energetic, playful, focused, festive, spacious

    var energy: Double {
        switch self {
        case .calm, .spacious, .sad: 0.83
        case .focused, .warm: 0.89
        case .eerie, .playful: 0.94
        case .tense, .energetic, .festive: 1.08
        }
    }
}

enum HarmonyColor: Sendable {
    case major, minor, suspended, jazz, pentatonic, dark, cinematic

    var progressions: [[Int]] {
        switch self {
        case .major: [[0, 4, 5, 3], [0, 5, 3, 4], [0, 3, 1, 4]]
        case .minor: [[0, 5, 2, 6], [0, 3, 5, 4], [0, 6, 5, 6]]
        case .suspended: [[0, 3, 1, 0], [0, 4, 3, 1], [0, 1, 3, 4]]
        case .jazz: [[1, 4, 0, 5], [0, 3, 1, 4], [1, 4, 0, 4]]
        case .pentatonic: [[0, 3, 4, 0], [0, 1, 4, 3], [0, 4, 1, 0]]
        case .dark: [[0, 1, 0, 3], [0, 3, 1, 4], [0, 4, 1, 0]]
        case .cinematic: [[0, 5, 2, 4], [0, 3, 5, 6], [0, 2, 5, 4]]
        }
    }

    var scale: [Int] {
        switch self {
        case .major, .jazz: [0, 2, 4, 5, 7, 9, 11]
        case .minor, .cinematic: [0, 2, 3, 5, 7, 8, 10]
        case .suspended: [0, 2, 3, 5, 7, 9, 10]
        case .pentatonic: [0, 2, 4, 7, 9]
        case .dark: [0, 1, 3, 5, 6, 8, 10]
        }
    }
}

enum MusicGroove: Sendable {
    case fingerpick, shuffle, rock, electronic, broken, lyrical
    case drone, pulse, orchestral, festival, waltz, opening, ending, transition
}

struct StyleProfile: Sendable {
    let category: MusicCategory
    let english: String
    let tempo: Int
    let tempoRange: ClosedRange<Int>
    let length: Int
    let instruments: String
    let feel: MusicalColor
    let listening: String
    let lead: MusicVoice
    let harmony: MusicVoice
    let bass: MusicVoice?
    let color: HarmonyColor
    let groove: MusicGroove

    var isInstrumental: Bool { true }
    var details: String { "\(english) · \(tempoRange.lowerBound)–\(tempoRange.upperBound) BPM · \(length) 秒默认 · 纯器乐\n\(instruments) · \(listening)" }
}

enum Style: String, CaseIterable, Identifiable, Codable, Sendable {
    case warm = "温暖原声"
    case healing = "柔光治愈"
    case mystery = "低语悬疑"
    case tense = "脉冲紧张"
    case sadness = "雨幕悲伤"
    case drive = "热血推进"
    case comedy = "俏皮喜剧"
    case guofeng = "山水国风"
    case neon = "霓虹电子"
    case rock = "车库摇滚"
    case jazz = "深夜爵士"
    case folk = "指弹民谣"
    case epic = "史诗管弦"
    case lofi = "松弛 Lo-fi"
    case ambient = "清冷氛围"
    case children = "童趣八音盒"
    case festival = "节庆锣鼓"
    case intro = "片头标记"
    case outro = "片尾收束"
    case narration = "旁白底乐"
    case transition = "转场扫音"
    case ad = "广告轻推"
    case bright = "轻快律动"

    var id: String { rawValue }
    var bpm: Int { profile.tempo }
    var defaultSeconds: Int { profile.length }
    var listeningNote: String { profile.listening }

    var profile: StyleProfile {
        switch self {
        case .warm: make(.emotion, "Warm Acoustic", 88, 72...100, 15, "木吉他、柔和钢琴、电贝司", .warm, "温馨、留白，给旁白留空间", .nylon, .piano, .bass, .major, .fingerpick)
        case .healing: make(.emotion, "Soft-Light Healing", 66, 54...78, 28, "钢琴、长音弦乐", .calm, "柔和慢拍，像慢慢舒展的呼吸", .piano, .strings, nil, .suspended, .lyrical)
        case .mystery: make(.emotion, "Whispering Mystery", 70, 55...85, 24, "低频合成层、孤立钟声、木块", .eerie, "安静的低频和少量不协和音", .bells, .pad, .upright, .dark, .drone)
        case .tense: make(.emotion, "Tension Pulse", 118, 96...140, 18, "短弦、合成贝司、低鼓", .tense, "短音重复、低频催促", .strings, .synth, .bass, .dark, .pulse)
        case .sadness: make(.emotion, "Rainy Melancholy", 60, 45...72, 30, "独奏钢琴、弱弦乐", .sad, "缓慢的小调，尾音逐渐消散", .piano, .strings, nil, .minor, .lyrical)
        case .drive: make(.emotion, "Adrenaline Drive", 140, 120...165, 20, "合成铜管、电吉他、鼓组", .energetic, "强拍推进，适合运动与高潮", .brass, .electricGuitar, .bass, .minor, .rock)
        case .comedy: make(.emotion, "Playful Comedy", 104, 82...130, 14, "马林巴、弹拨贝司、木块", .playful, "短促跳音和轻巧停顿", .marimba, .bells, .upright, .major, .broken)
        case .guofeng: make(.genre, "Mountain-and-Water Chinese Instrumental", 78, 60...100, 30, "合成筝、竹笛、低弦", .spacious, "五声音阶与疏落弹拨", .pluckedZither, .flute, .upright, .pentatonic, .fingerpick)
        case .neon: make(.genre, "Neon Electronic", 124, 112...145, 24, "合成器、电子贝司、四拍电子鼓", .energetic, "规整低鼓与明亮琶音", .synth, .pad, .bass, .minor, .electronic)
        case .rock: make(.genre, "Garage Rock", 136, 105...165, 24, "过载吉他、电贝司、架子鼓", .energetic, "电吉他强力和弦和反拍军鼓", .electricGuitar, .electricGuitar, .bass, .minor, .rock)
        case .jazz: make(.genre, "Late-Night Swing Jazz", 96, 72...136, 30, "电钢琴、立式贝司、刷鼓", .warm, "摇摆切分与七和弦", .electricPiano, .piano, .upright, .jazz, .shuffle)
        case .folk: make(.genre, "Fingerstyle Folk", 92, 70...116, 26, "木吉他、低音提琴", .warm, "清楚的指弹与自然的弦尾", .nylon, .nylon, .upright, .major, .fingerpick)
        case .epic: make(.genre, "Epic Orchestral", 102, 75...130, 32, "合成铜管、弦乐、低鼓", .energetic, "弦乐铺陈，铜管与低鼓进入高潮", .brass, .strings, .bass, .cinematic, .orchestral)
        case .lofi: make(.genre, "Laid-Back Lo-fi", 76, 58...90, 24, "电钢琴、柔和贝司、松弛鼓组", .calm, "速度偏慢，鼓点稍稍错开", .electricPiano, .pad, .upright, .jazz, .broken)
        case .ambient: make(.genre, "Cool Ambient", 68, 48...84, 30, "空气合成层、长音、稀疏钢琴", .spacious, "淡入和声与很少的旋律", .piano, .pad, .air, .suspended, .drone)
        case .children: make(.genre, "Playful Music Box", 90, 68...112, 18, "八音盒、马林巴", .playful, "明亮小旋律与三拍律动", .bells, .marimba, nil, .major, .waltz)
        case .festival: make(.genre, "Festive Gong and Drum", 115, 94...148, 18, "合成锣鼓、竹笛、弹拨筝", .festive, "锣鼓碰点，节日感明显", .flute, .pluckedZither, nil, .pentatonic, .festival)
        case .intro: make(.scene, "Opening Signature", 108, 80...145, 8, "钟声、短铜管、低鼓", .energetic, "开头提示、短促展开与收点", .bells, .brass, .bass, .cinematic, .opening)
        case .outro: make(.scene, "Closing Resolution", 75, 55...100, 12, "钢琴、柔软弦乐", .calm, "旋律渐疏，最后落在主和弦", .piano, .strings, nil, .major, .ending)
        case .narration: make(.scene, "Narration Underscore", 72, 55...95, 26, "静音感电钢琴、空气合成层", .focused, "低动态，给人声留空间", .electricPiano, .pad, nil, .suspended, .drone)
        case .transition: make(.scene, "Transition Sweep", 116, 92...150, 6, "合成扫音、钟声、短鼓", .focused, "短渐强后落点，适合转场", .bells, .sweep, nil, .suspended, .transition)
        case .ad: make(.scene, "Light Product Advert", 105, 88...125, 20, "马林巴、木吉他、轻鼓", .playful, "轻快而清楚，保留旁白空间", .marimba, .nylon, .bass, .major, .broken)
        case .bright: make(.scene, "Upbeat Short-Form Groove", 108, 90...132, 15, "明亮合成器、电贝司、轻快鼓组", .playful, "切分明确、适合短视频快剪", .synth, .electricPiano, .bass, .major, .electronic)
        }
    }

    private func make(_ category: MusicCategory, _ english: String, _ tempo: Int, _ range: ClosedRange<Int>,
                      _ length: Int, _ instruments: String, _ feel: MusicalColor, _ listening: String,
                      _ lead: MusicVoice, _ harmony: MusicVoice, _ bass: MusicVoice?, _ color: HarmonyColor,
                      _ groove: MusicGroove) -> StyleProfile {
        StyleProfile(category: category, english: english, tempo: tempo, tempoRange: range, length: length,
                     instruments: instruments, feel: feel, listening: listening,
                     lead: lead, harmony: harmony, bass: bass, color: color, groove: groove)
    }
}

extension StabilityMedia {
    func track(_ request: MusicRequest, to destination: URL, key: String, count: Int = 1) async throws -> Double {
        let directory = destination.deletingLastPathComponent()
        let staging = directory.appendingPathComponent("candidate-" + UUID().uuidString + ".wav")
        let mastered = directory.appendingPathComponent("master-" + UUID().uuidString + ".wav")
        let token = Cancellation()
        defer {
            try? FileManager.default.removeItem(at: staging)
            try? FileManager.default.removeItem(at: mastered)
        }

        let prompt = CloudMusicPrompt(request: request)
        var best: (data: Data, metrics: CloudAudioMetrics)?
        var lastError: Error = CloudError.incompatibleAudio
        for index in 0..<count {
            do {
                let data = try await audio(prompt.fields(candidate: index), key: key)
                guard data.count > 44, data.prefix(4) == Data("RIFF".utf8),
                      data.dropFirst(8).prefix(4) == Data("WAVE".utf8) else { throw CloudError.incompatibleAudio }
                try data.write(to: staging, options: .atomic)
                _ = chmod(staging.path, 0o600)
                let metrics: CloudAudioMetrics
                do { metrics = try CloudAudioMetrics(staging, seconds: request.seconds, token: token) }
                catch {
                    try Task.checkCancellation()
                    throw CloudError.incompatibleAudio
                }
                if best == nil || metrics.score > best!.metrics.score { best = (data, metrics) }
            } catch {
                try Task.checkCancellation()
                lastError = error
                if case .incompatibleAudio? = error as? CloudError { continue }
                break
            }
        }
        guard let best else { throw lastError }
        try Task.checkCancellation()
        try best.data.write(to: staging, options: .atomic)
        _ = chmod(staging.path, 0o600)
        try best.metrics.master(staging, to: mastered, loop: request.loop, token: token)
        try Task.checkCancellation()
        _ = chmod(mastered.path, 0o600)
        try FileManager.default.moveItem(at: mastered, to: destination)
        return best.metrics.duration
    }
}
