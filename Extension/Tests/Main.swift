import Foundation

// Pipeline check without Final Cut: silences, transcription, then Claude through the bridge.
// swiftc -O -parse-as-library -target arm64-apple-macos26.0 -framework Speech -o /tmp/sctest Sources/AutoEdit.swift Sources/SilenceCore.swift Tests/Main.swift
// /tmp/sctest <rush> [sonnet|opus] [script.txt]
@main struct CoreTest {
    static func main() async throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let model = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "sonnet"
        let script = CommandLine.arguments.count > 3 ? try String(contentsOfFile: CommandLine.arguments[3], encoding: .utf8) : nil
        let profile = try await analyze(url: url)
        let silences = makePlan(profile, SilenceSettings())
        print(String(format: "durée %.1f s · silences seuls : %.1f s gardées", profile.duration, silences.keptSeconds))
        let caf = FileManager.default.temporaryDirectory.appendingPathComponent("x.caf")
        try await extractAudio(from: url, to: caf)
        let phrases = try measureVoices(try await transcribe(audio: caf, duration: profile.duration), audio: caf)
        print("bridge:", await bridgeReady())
        let t0 = Date()
        let r = try await buildAutoEdit(phrases: phrases, profile: profile, target: nil, script: script, model: model, maxPause: 0.5)
        print(String(format: "claude %.0f s", Date().timeIntervalSince(t0)))
        let kept = Set(r.ids)
        for p in r.phrases {
            let mark = r.camera.contains(p.id) ? "  C" : kept.contains(p.id) ? "  +" : r.offScript.contains(p.id) ? "  H" : "  -"
            let words = p.cameraWords.sorted().map { p.words[$0].text }.joined(separator: " ")
            print(mark, p.id, String(format: "%.1f", p.start), "[\(voiceHint(p))]", p.text, words.isEmpty ? "" : "  <caméraman : \(words)>")
        }
        let final = scriptedPlan(ids: r.ids(cuttingCamera: true), phrases: r.phrases(cuttingCamera: true), profile: profile,
                                 settings: SilenceSettings())
        print(String(format: "final %.1f s (%d clips) · note : %@", final.keptSeconds, final.segments.count, r.note))
    }
}
