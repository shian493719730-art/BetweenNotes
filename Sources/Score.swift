import Foundation

struct Note: Codable, Equatable, Sendable {
    let step: Int
    let tone: Int
    let length: Int
}
struct Bar: Codable, Equatable, Sendable {
    let bass: Int
    let chord: [Int]
    let melody: [Note]
}
struct Score: Codable, Equatable, Sendable {
    let tempo: Int
    let tonic: Int
    let timbre: String
    let pivot: Int
    let bars: [Bar]

    func validate() throws {
        let inKey: Set<Int> = [0, 2, 4, 5, 7, 9, 11]
        guard (66...108).contains(tempo), (54...67).contains(tonic),
              ["felt", "pluck", "glass"].contains(timbre),
              bars.count == 12, (3...8).contains(pivot) else { throw Failure("乐谱外形无效") }
        for bar in bars {
            guard (-12...11).contains(bar.bass), (2...4).contains(bar.chord.count),
                  Set(bar.chord).count == bar.chord.count, bar.chord.allSatisfy({ (0...23).contains($0) }),
                  bar.melody.count <= 7 else { throw Failure("乐谱音域或密度无效") }
            var until = 0
            for n in bar.melody {
                guard (0...7).contains(n.step), (1...8).contains(n.length), (-5...24).contains(n.tone),
                      n.step >= until, n.step + n.length <= 8 else { throw Failure("主旋律超出小节或音域") }
                until = n.step + n.length
            }
        }
        let chromatic = bars[pivot].chord + [bars[pivot].bass] + bars[pivot].melody.map(\.tone)
        guard bars[0].melody.first?.step == 0 else { throw Failure("Opening melody must start at step 0.") }
        guard bars.last?.melody.isEmpty == false else { throw Failure("Final bar needs a closing melody.") }
        guard chromatic.contains(where: { !inKey.contains(($0 % 12 + 12) % 12) }),
              bars[pivot].chord != bars[pivot - 1].chord else {
            throw Failure("At bars[pivot], use a chromatic chord different from bars[pivot - 1].")
        }
        guard Set(bars.map { $0.melody.map(\.tone) }).count >= 5 else {
            throw Failure("Use at least five different sequences of melody pitches.")
        }
    }

    static func local(seed: UInt64, tags: Set<String>) -> Self {
        var rng = Coin(state: seed)
        let tonic = [55, 57, 60, 62, 63, 65][rng.choose(6)]
        let tempo = (tags.contains("momentum") ? 84 : 72) + rng.choose(13)
        let pivot = 4 + rng.choose(4)
        let timbre = ["felt", "pluck", "glass"][rng.choose(3)]
        let chords = [[0, 4, 7, 11], [0, 4, 9, 12], [2, 5, 9, 12],
                      [0, 5, 9, 16], [2, 7, 11, 14], [0, 4, 7, 9]]
        let roots = [0, -3, 2, 5, -5, 0]
        let patterns = [[4, 7, 9], [7, 11, 9], [9, 7, 4], [7, 5, 2], [4, 2, 0]]
        let motif = patterns[rng.choose(3)]
        var bars: [Bar] = []
        for i in 0..<12 {
            let j = [0,1,2,3,0,2,4,1,3,2,4,5][i]
            if i == pivot {
                bars.append(Bar(bass: -4, chord: [3, 8, 10, 15], melody: [
                    Note(step: 1, tone: 8, length: 2), Note(step: 4, tone: 15, length: 2),
                    Note(step: 6, tone: 10, length: 2)]))
                continue
            }
            let pair: [Int]
            if i == 11 { pair = [4, 2, 0] }
            else if [0,4,8].contains(i) { pair = motif.map { i == 8 && rng.choose(3) != 0 ? $0 + 12 : $0 } }
            else { pair = patterns[(i + rng.choose(3)) % patterns.count] }
            let gap = i == 0 ? 0 : rng.choose(2)
            let melody = [Note(step: gap, tone: pair[0], length: 2),
                          Note(step: 3, tone: pair[1], length: 2),
                          Note(step: 6, tone: pair[2], length: 2)]
            bars.append(Bar(bass: roots[j], chord: chords[j], melody: melody))
        }
        return Score(tempo: tempo, tonic: tonic, timbre: timbre, pivot: pivot, bars: bars)
    }
}

struct Coin: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var value = state
        value = (value ^ (value >> 30)) &* 0xbf58476d1ce4e5b9
        value = (value ^ (value >> 27)) &* 0x94d049bb133111eb
        return value ^ (value >> 31)
    }
    mutating func choose(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
    mutating func unit() -> Double { Double(next() >> 11) / 9007199254740992 }
}

struct AudioReport: Codable, Sendable {
    let milliseconds: Int
    let peakMilli: Int
    let rmsMilli: Int
    let openingRMSMilli: Int
    let tailRMSMilli: Int
}
enum Synthesis {
    static let rate = 44_100

    static func render(_ score: Score, seed: UInt64, to url: URL) throws -> AudioReport {
        try score.validate()
        let beat = 60.0 / Double(score.tempo)
        let frames = Int((beat * 48 + 2.2) * Double(rate))
        var left = [Float](repeating: 0, count: frames)
        var right = left
        var random = Coin(state: seed)
        func tone(_ midi: Int, at t: Double, held: Double, color: Int, power: Float, pan: Float) {
            let first = max(0, Int(t * Double(rate)))
            let length = min(frames - first, Int((held + 0.62) * Double(rate)))
            guard length > 0 else { return }
            let f = 440 * pow(2, Double(midi - 69) / 12)
            let angle = 2 * Double.pi * f / Double(rate)
            let a = Float(2 * cos(angle)), b = Float(2 * cos(angle * 2.001)), c = Float(2 * cos(angle * 3.005))
            var p = Float(-sin(angle)), q: Float = 0
            var r = Float(-sin(angle * 2.001)), s: Float = 0
            var u = Float(-sin(angle * 3.005)), v: Float = 0
            let attack = [0.016,0.009,0.036,0.006][color]
            let fall = Float(exp(-1 / ([1.9, 0.75, 2.7, 1.25][color] * Double(rate))))
            var env: Float = 1
            let harmonics: [(Float,Float)] = [(0.26,0.10),(0.38,0.18),(0.19,0.23),(0.18,0.045)]
            let lPan = sqrt((1-pan)/2), rPan = sqrt((1+pan)/2)
            for i in 0..<length {
                let time = Double(i) / Double(rate)
                let initial = Float(min(1,time/attack))
                let release = Float(max(0,1-max(0,time-held)/0.62))
                let value = (q + s*harmonics[color].0 + v*harmonics[color].1) * env * initial * release * release * power
                left[first+i] += value*lPan
                right[first+i] += value*rPan
                (p,q)=(q,a*q-p); (r,s)=(s,b*s-r); (u,v)=(v,c*v-u)
                env *= fall
            }
        }
        let lead = ["felt":0,"pluck":1,"glass":2][score.timbre] ?? 0
        for (i, bar) in score.bars.enumerated() {
            let start = Double(i) * 4 * beat
            let gain: Float = i == score.pivot ? 0.83 : (i >= 8 ? 1.08 : 0.95)
            tone(score.tonic + bar.bass - 24, at: start, held: beat*2.65, color: 3, power: 0.24*gain, pan: 0)
            if i != 11 && i != score.pivot {
                tone(score.tonic + bar.bass - 12, at: start+2.52*beat, held: beat*0.82, color: 3, power: 0.105*gain, pan: 0)
            }
            for (j,n) in bar.chord.enumerated() {
                tone(score.tonic+n-12, at:start+Double(j)*beat*0.21, held:beat*2.63,
                     color: i == score.pivot ? 2 : 0, power:0.13*gain, pan:Float(j%2 == 0 ? -0.35 : 0.31))
                if [2,3,8,9].contains(i) {
                    tone(score.tonic+n, at:start+(2.0+Double(j)*0.27)*beat, held:beat*0.34,
                         color:1,power:0.045*gain,pan:Float(j%2 == 0 ? 0.32 : -0.42))
                }
            }
            for n in bar.melody {
                let offset = n.step == 0 ? 0 : (random.unit()-0.5)*0.018
                tone(score.tonic+n.tone, at:start+Double(n.step)*beat/2+offset,
                     held:Double(n.length)*beat*0.45, color:i == score.pivot ? (lead+1)%3 : lead,
                     power:0.36*gain, pan:0.12)
            }
        }

        var pcm = [Int16](); pcm.reserveCapacity(frames*2)
        var peak: Float = 0, energy: Double = 0, opening: Double = 0, tail: Double = 0
        let tailLength = rate/2
        for i in 0..<frames {
            let fade = Float(min(1, Double(frames-i)/Double(rate/3)))
            let dl = i > 2117 ? right[i-2117]*0.112 : 0
            let dr = i > 2801 ? left[i-2801]*0.092 : 0
            let l = (left[i]+dl)*fade, r = (right[i]+dr)*fade
            let a = l/(1 + abs(l)) * 0.92, b = r/(1 + abs(r)) * 0.92
            peak = max(peak,max(abs(a),abs(b)))
            let square = Double(a*a+b*b); energy += square
            if i < rate/2 { opening += square }
            if i >= frames-tailLength { tail += square }
            pcm.append(Int16((a*32767).rounded())); pcm.append(Int16((b*32767).rounded()))
        }
        let report = AudioReport(milliseconds: frames*1000/rate, peakMilli: Int(peak*1000),
          rmsMilli:Int(sqrt(energy/Double(frames*2))*1000),
          openingRMSMilli:Int(sqrt(opening/Double(rate))*1000),
          tailRMSMilli:Int(sqrt(tail/Double(tailLength*2))*1000))
        guard report.peakMilli < 950, report.openingRMSMilli > 10, report.rmsMilli > 18 else { throw Failure("合成自检未通过") }
        let bytes = pcm.count * MemoryLayout<Int16>.size
        var data = Data()
        func str(_ value: String) { data.append(contentsOf: value.utf8) }
        func u16(_ v: UInt16) { var n=v.littleEndian; withUnsafeBytes(of:&n) { data.append(contentsOf:$0) } }
        func u32(_ v: UInt32) { var n=v.littleEndian; withUnsafeBytes(of:&n) { data.append(contentsOf:$0) } }
        str("RIFF"); u32(UInt32(bytes+36)); str("WAVE"); str("fmt "); u32(16); u16(1); u16(2)
        u32(UInt32(rate)); u32(UInt32(rate*4)); u16(4); u16(16); str("data"); u32(UInt32(bytes))
        pcm.withUnsafeBytes { data.append(contentsOf:$0) }
        try data.write(to:url,options:.atomic)
        _ = chmod(url.path, 0o600)
        return report
    }
}
