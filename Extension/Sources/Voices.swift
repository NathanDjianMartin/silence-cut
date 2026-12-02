import Accelerate
import AVFoundation

// Who speaks: Apple's transcription has no speaker labels, so each phrase gets a voice measure (level at the camera mic,
// pitch, brightness), the phrases are split into two voice groups, and Claude decides with these hints and the meaning
// (questions, "vas-y", "c'est bon"…) which phrases the camera operator said.

struct VoiceStats {
    var level: Double     // median dBFS of the spoken frames
    var pitch: Double?    // median fundamental frequency, Hz
    var zcr: Double       // zero-crossing rate, rough timbre/brightness cue
}

private let rate = 16000.0

private func loadSamples(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
    else { return [] }
    try file.read(into: buf)
    guard let ch = buf.floatChannelData?[0] else { return [] }
    return Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength)))
}

/// Autocorrelation pitch of one 40 ms frame, nil when the frame is not clearly voiced.
private func framePitch(_ x: [Float]) -> Double? {
    let n = x.count, minLag = Int(rate / 400), maxLag = Int(rate / 60)
    var padded = x + [Float](repeating: 0, count: maxLag)
    var r = [Float](repeating: 0, count: maxLag)
    padded.withUnsafeMutableBufferPointer { s in
        x.withUnsafeBufferPointer { f in
            vDSP_conv(s.baseAddress!, 1, f.baseAddress!, 1, &r, 1, vDSP_Length(maxLag), vDSP_Length(n))
        }
    }
    guard r[0] > 0 else { return nil }
    var best = minLag
    for k in minLag ..< maxLag where r[k] > r[best] { best = k }
    return r[best] / r[0] > 0.45 ? rate / Double(best) : nil
}

private func median(_ a: [Double]) -> Double? {
    guard !a.isEmpty else { return nil }
    let s = a.sorted()
    return s[s.count / 2]
}

/// Measures every phrase on its words only (pauses would drag the level down).
func measureVoices(_ phrases: [Phrase], audio: URL) throws -> [Phrase] {
    let samples = try loadSamples(audio)
    let frame = 640, hop = 320   // 40 ms / 20 ms
    var out = phrases
    for (pi, p) in phrases.enumerated() {
        var frames: [(db: Double, start: Int)] = []
        for w in (p.words.isEmpty ? [Word(text: "", start: p.start, end: p.end)] : p.words) {
            var i = Int(w.start * rate)
            while i + frame <= min(Int(w.end * rate), samples.count) {
                var ms: Float = 0
                samples.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + i, 1, &ms, vDSP_Length(frame)) }
                frames.append((10 * log10(max(Double(ms), 1e-12)), i))
                i += hop
            }
        }
        guard let level = median(frames.map(\.db)) else { continue }
        let voiced = frames.filter { $0.db > level - 6 }
        var pitches: [Double] = [], crossings = 0, counted = 0
        for f in voiced {
            let x = Array(samples[f.start ..< f.start + frame])
            if let f0 = framePitch(x) { pitches.append(f0) }
            for j in 1 ..< frame where (x[j - 1] < 0) != (x[j] < 0) { crossings += 1 }
            counted += frame
        }
        out[pi].voice = VoiceStats(level: level, pitch: median(pitches),
                                   zcr: counted > 0 ? Double(crossings) / Double(counted) : 0)
    }
    groupVoices(&out)
    return out
}

/// Two-means on the standardized measures. Group 0 = the voice that talks the most (normally the person filmed).
private func groupVoices(_ phrases: inout [Phrase]) {
    let idx = phrases.indices.filter { phrases[$0].voice != nil && phrases[$0].duration >= 0.6 }
    guard idx.count >= 4 else { return }
    let pitchFallback = median(idx.compactMap { phrases[$0].voice?.pitch }) ?? 150
    var points = idx.map { i -> [Double] in
        let v = phrases[i].voice!
        return [v.level, v.pitch ?? pitchFallback, v.zcr * 1000]
    }
    for d in 0 ..< 3 {   // standardize; level weighs double, it is the strongest cue for a voice behind the camera
        let col = points.map { $0[d] }
        let mean = col.reduce(0, +) / Double(col.count)
        let sd = max(sqrt(col.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(col.count)), 1e-6)
        for k in points.indices { points[k][d] = (points[k][d] - mean) / sd * (d == 0 ? 2 : 1) }
    }
    func dist(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { ($0 - $1) * ($0 - $1) }.reduce(0, +) }
    var centers = [points.min { $0[0] < $1[0] }!, points.max { $0[0] < $1[0] }!]
    var label = [Int](repeating: 0, count: points.count)
    for _ in 0 ..< 20 {
        label = points.map { dist($0, centers[0]) <= dist($0, centers[1]) ? 0 : 1 }
        for c in 0 ..< 2 {
            let members = points.indices.filter { label[$0] == c }.map { points[$0] }
            if !members.isEmpty { centers[c] = (0 ..< 3).map { d in members.map { $0[d] }.reduce(0, +) / Double(members.count) } }
        }
    }
    let talk = (0 ..< 2).map { c in idx.indices.filter { label[$0] == c }.map { phrases[idx[$0]].duration }.reduce(0, +) }
    let main = talk[0] >= talk[1] ? 0 : 1
    for (k, i) in idx.enumerated() { phrases[i].voiceGroup = label[k] == main ? 0 : 1 }
    trace("voices: \(idx.count) phrases measured, group B = \(phrases.filter { $0.voiceGroup == 1 }.count)")
}

/// Hint shown to Claude for one phrase.
func voiceHint(_ p: Phrase) -> String {
    guard let v = p.voice else { return "voix ?" }
    let group = p.voiceGroup.map { $0 == 0 ? "voix A" : "voix B" } ?? "voix ?"
    return "\(group), \(Int(v.level.rounded())) dB" + (v.pitch.map { ", \(Int($0.rounded())) Hz" } ?? "")
}
