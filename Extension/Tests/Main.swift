import Foundation

// Pipeline check without Final Cut: silences, transcription, then Claude through the bridge.
// swiftc -O -parse-as-library -target arm64-apple-macos26.0 -framework Speech -o /tmp/sctest Sources/AutoEdit.swift Sources/SilenceCore.swift Tests/Main.swift
// /tmp/sctest <rush> [sonnet|opus]
@main struct CoreTest {
    static func main() async throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let model = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "sonnet"
        let profile = try await analyze(url: url)
        let silences = makePlan(profile, SilenceSettings())
        print(String(format: "durée %.1f s · silences seuls : %.1f s gardées", profile.duration, silences.keptSeconds))
        let caf = FileManager.default.temporaryDirectory.appendingPathComponent("x.caf")
        try await extractAudio(from: url, to: caf)
        let phrases = try await transcribe(audio: caf, duration: profile.duration)
        print("bridge:", await bridgeReady())
        let t0 = Date()
        let r = try await buildAutoEdit(phrases: phrases, profile: profile, target: nil, model: model, maxPause: 0.5)
        print(String(format: "claude %.0f s", Date().timeIntervalSince(t0)))
        let kept = Set(r.ids)
        for p in r.phrases { print(kept.contains(p.id) ? "  +" : "  -", p.id, String(format: "%.1f", p.start), p.text) }
        let final = scriptedPlan(ids: r.ids, phrases: r.phrases, profile: profile, settings: SilenceSettings())
        print(String(format: "final %.1f s (%d clips) · note : %@", final.keptSeconds, final.segments.count, r.note))
    }
}
