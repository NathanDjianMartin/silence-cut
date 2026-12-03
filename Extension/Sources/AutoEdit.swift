import AVFoundation
import Speech

// Automatic edit: on-device transcription -> Claude (the `claude` command, through the local bridge) picks/reorders
// phrases -> cut plan.

struct Word { var text: String; var start: Double; var end: Double }

struct Phrase {
    var id: Int
    var start: Double
    var end: Double
    var text: String
    var words: [Word] = []
    var hesitations: Set<Int> = []   // indices in `words` to cut out ("euh", stutters…)
    var cameraWords: Set<Int> = []   // indices in `words` said by the camera operator, when the segment mixes both voices
    var voice: VoiceStats? = nil
    var voiceGroup: Int? = nil       // 0 = the voice that talks the most, 1 = the other one
    var duration: Double { end - start }
}

struct AutoResult {
    var ids: [Int]          // chosen phrase ids, in final order
    var plan: CutPlan
    var phrases: [Phrase]   // all phrases, with the hesitations marked (lexicon + AI)
    var kept: [Phrase]      // in final order
    var total: Double
    var note: String
    var camera: Set<Int> = []   // phrases said by the camera operator (removed when "Couper le caméraman" is on)
    var offScript: Set<Int> = []   // phrases removed because they are not in the script (or are talk about the shoot)

    /// Kept phrase ids, minus the camera operator's phrases when asked.
    func ids(cuttingCamera cut: Bool) -> [Int] { cut ? ids.filter { !camera.contains($0) } : ids }

    /// Phrases with the camera operator's words inside mixed segments turned into cuts when asked.
    func phrases(cuttingCamera cut: Bool) -> [Phrase] {
        cut ? phrases.map { var p = $0; p.hesitations.formUnion(p.cameraWords); return p } : phrases
    }
}

enum AutoEditError: LocalizedError {
    case noBridge, unsupportedLocale, noSpeech, api(String), badAnswer
    var errorDescription: String? {
        switch self {
        case .noBridge: return "Le relais Claude ne répond pas. Relancez Extension/install.sh."
        case .unsupportedLocale: return "Transcription française indisponible sur ce Mac."
        case .noSpeech: return "Aucune parole détectée dans ce média."
        case .api(let m): return "Erreur Claude : \(m)"
        case .badAnswer: return "Réponse de l'IA illisible."
        }
    }
}

// MARK: - Audio extraction

/// Decodes the audio track to a 16 kHz mono CAF the speech analyzer can read (works for any container AVFoundation opens).
func extractAudio(from url: URL, to out: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw SilenceError.noAudio }
    let duration = try await asset.load(.duration).seconds
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ])
    reader.add(output)
    reader.startReading()
    try? FileManager.default.removeItem(at: out)
    let file = try AVAudioFile(forWriting: out, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
    ])
    while let sb = output.copyNextSampleBuffer() {
        guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
        let frames = CMBlockBufferGetDataLength(bb) / 4
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames))
        else { continue }
        buf.frameLength = AVAudioFrameCount(frames)
        CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: frames * 4, destination: buf.floatChannelData![0])
        try file.write(from: buf)
        if duration > 0 { progress?(min(CMSampleBufferGetPresentationTimeStamp(sb).seconds / duration, 1)) }
    }
    if let error = reader.error { throw error }
}

// MARK: - Transcription

func transcribe(audio: URL, duration: Double, progress: (@Sendable (Double) -> Void)? = nil) async throws -> [Phrase] {
    let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "fr-FR"))
    guard let locale else { throw AutoEditError.unsupportedLocale }
    let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                        attributeOptions: [.audioTimeRange])
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
        trace("downloading speech model")
        try await request.downloadAndInstall()
    }
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    let file = try AVAudioFile(forReading: audio)

    let collector = Task { () -> [Word] in
        var words: [Word] = []
        for try await result in transcriber.results {
            for run in result.text.runs {
                let text = String(result.text[run.range].characters)
                if let range = run.audioTimeRange {
                    let w = text.trimmingCharacters(in: .whitespaces)
                    if !w.isEmpty { words.append(Word(text: w, start: range.start.seconds, end: range.end.seconds)) }
                } else if !words.isEmpty {
                    words[words.count - 1].text += text.trimmingCharacters(in: .whitespaces) // punctuation
                }
            }
            if duration > 0, let last = words.last { progress?(min(last.end / duration, 1)) }
        }
        return words
    }
    if let last = try await analyzer.analyzeSequence(from: file) {
        try await analyzer.finalizeAndFinish(through: last)
    } else {
        await analyzer.cancelAndFinishNow()
    }
    let words = try await collector.value
    trace("transcribed \(words.count) words")
    guard !words.isEmpty else { throw AutoEditError.noSpeech }
    return makePhrases(words)
}

/// Pure hesitation sounds ("euh", "heu", "hum", "hmm", "mmh", "uh"…). Never real words such as "eu".
private func isFillerSound(_ s: String) -> Bool {
    s.range(of: "^(h+e+u+h*|e+u+h+|e+h+m+|h?u+m+|h+m+|m+h+m*|u+h+)$", options: .regularExpression) != nil
}

/// Groups words into short segments the AI can keep or drop whole. A segment ends on a pause of 0.3 s, on
/// sentence-final punctuation, or where the speaker restarts: when the last two words repeat two earlier words of the
/// same segment, everything before the repeat is an abandoned attempt and becomes its own segment.
private func makePhrases(_ words: [Word]) -> [Phrase] {
    var phrases: [Phrase] = []
    var cur: [Word] = []
    func flush() {
        guard let first = cur.first, let last = cur.last else { return }
        phrases.append(Phrase(id: phrases.count, start: first.start, end: last.end,
                              text: cur.map(\.text).joined(separator: " "), words: cur,
                              hesitations: Set(cur.indices.filter { isFillerSound(norm(cur[$0])) })))
        cur = []
    }
    func norm(_ w: Word) -> String { w.text.lowercased().filter { $0.isLetter || $0.isNumber } }
    for w in words {
        if let prev = cur.last, w.start - prev.end >= 0.3 { flush() }
        cur.append(w)
        let n = cur.count
        if n >= 4 {
            let a = norm(cur[n - 2]), b = norm(cur[n - 1])
            if a.count + b.count >= 5,
               (0 ..< n - 3).contains(where: { norm(cur[$0]) == a && norm(cur[$0 + 1]) == b }) {
                let restart = Array(cur[(n - 2)...])
                cur.removeLast(2)
                flush()
                cur = restart
            }
        }
        if let c = cur.last?.text.last, ".?!…".contains(c) || cur.count >= 30 { flush() }
    }
    flush()
    return phrases
}

// MARK: - AI

/// Text with a [n] marker before each word so the AI can point at the hesitations to cut.
private func indexed(_ p: Phrase) -> String {
    p.words.isEmpty ? p.text : p.words.enumerated().map { "[\($0)]\($1.text)" }.joined(separator: " ")
}

private func fmt(_ s: Double) -> String { String(format: "%.1f", s) }

/// Asks Claude which phrases to keep. With a target duration it picks/reorders to approach it (and is nudged if the total
/// misses); without one it only removes duplicates and failed takes, keeping everything else in order.
func chooseKeptPhrases(_ phrases: [Phrase], target: Double?, script: String? = nil, model: String,
                       totalFor: ([Int]) -> Double) async throws -> Choice {
    let script = script?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    let listing = phrases.enumerated().map { i, p in
        let pause = i > 0 ? p.start - phrases[i - 1].end : p.start
        let unfinished = p.text.last.map { !".?!…".contains($0) } ?? true
        return "\(p.id) | \(fmt(p.duration)) s | pause avant \(fmt(pause)) s | \(voiceHint(p)) | \(unfinished ? "[sans ponctuation finale] " : "")\(indexed(p))"
    }.joined(separator: "\n")
    let scriptBlock = script.map { "Script prévu (le texte que la personne devait dire) :\n\($0)\n\n" } ?? ""
    var messages: [[String: String]] = [["role": "user", "content": "\(scriptBlock)Transcription :\n\(listing)"]]

    let scriptRule = """
        Hors-script : on te donne le script prévu. Chaque segment de la personne filmée qui correspond à une phrase du \
        script (même avec quelques mots changés, dans un autre ordre, ou mal transcrits) est GARDÉ (une seule prise par \
        passage, voir les doublons). Un segment qui ne correspond à aucune phrase du script est hors-script : remarque sur \
        le tournage (« attends », « je reprends », « j'ai oublié », « c'est bon ? »), juron ou rire après une erreur, \
        ajout improvisé, digression. Retire-le et donne son id sous "hors_script". Ne marque jamais hors-script un segment \
        qui reprend une phrase du script.
        """
    let noScriptRule = """
        Hors-script : tu n'as pas le script. Retire seulement les segments où la personne parle du tournage lui-même et \
        pas du sujet : « attends », « je reprends », « je recommence », « j'ai oublié ma phrase », « c'est bon ? », juron ou \
        rire après une erreur. Donne leurs ids sous "hors_script". Une phrase qui parle du sujet est gardée, même si elle \
        te semble improvisée.
        """

    guard let target else {
        let system = """
        Tu es un monteur vidéo expert. Tu reçois la transcription d'un rush SCRIPTÉ : la personne lit ou récite un texte \
        prévu et se reprend quand elle se rate, parfois plusieurs fois de suite. Le texte est découpé en segments courts \
        numérotés, avec leur durée, la pause qui les précède, et un indice [sans ponctuation finale] quand le segment \
        semble coupé.

        Ton travail : retirer les doublons (les passages dits plusieurs fois, dont on ne garde qu'une prise) et le hors-script.

        Un segment est un doublon seulement si son contenu est redit plus loin dans le rush : mêmes mots ou presque, \
        même phrase du texte. Ça couvre :
        - une phrase dite en entier puis redite ;
        - un début de phrase abandonné (faux départ) que la personne recommence juste après ;
        - une phrase coupée en plein milieu puis reprise depuis le début.
        Deux phrases qui parlent du même sujet avec des mots différents ne sont pas des doublons.

        \(script == nil ? noScriptRule : scriptRule)

        Tout le reste est GARDÉ, même si ça te semble mal dit, hésitant ou inachevé. En cas de doute, garde.

        Quand un passage est dit plusieurs fois, garde la dernière prise complète (si la toute dernière est elle-même \
        coupée, garde la précédente complète) et retire les autres en entier. Une prise peut s'étendre sur plusieurs \
        segments consécutifs, qui vont ensemble. Ne réordonne pas, ne résume pas.

        Deux voix : le rush est filmé par un caméraman qui parle parfois (questions, relances, consignes comme « vas-y », \
        « c'est bon », « on la refait », réactions, rires). Chaque segment porte un indice de voix mesuré sur l'audio : \
        voix A = la voix qui parle le plus, voix B = l'autre, avec le niveau en dB et la hauteur en Hz. Derrière la caméra, \
        la voix du caméraman a souvent un niveau et une hauteur différents de la personne filmée. Ces mesures sont des indices \
        imparfaits : décide surtout avec le sens (qui pose la question, qui répond, qui parle de « tes vidéos », « ton agence »), \
        et s'il n'y a qu'une seule personne qui parle, ne marque personne. Une phrase qui continue ou conclut le propos \
        de la personne filmée (une fin de phrase, « voilà pour le premier point ») reste à elle, même si la mesure dit voix B. \
        En cas de doute, ne marque pas : couper la personne filmée est bien pire que laisser une phrase du caméraman. Donne sous "camera" les ids des segments dits par \
        le caméraman. Si un segment mélange les deux voix, donne sous "camera_mots" [[id, index du mot], ...] les mots du \
        caméraman et ne mets pas ce segment dans "camera".

        Hésitations : dans les segments que tu gardes, repère aussi les mots à couper qui ne portent aucun sens : « euh », \
        « heu », « hum », « bah »/« ben » d'hésitation, « genre » ou « du coup » tics sans valeur, et le premier mot d'une \
        répétition bégayée (« le le », « on a on a »). Chaque mot est précédé de son index entre crochets. Donne-les sous \
        "hesitations" : [[id du segment, index du mot], ...]. Ne coupe pas un mot nécessaire au sens.
        Juge les prises ratées voix par voix : une question du caméraman n'est pas une prise ratée de la personne filmée. \
        Mets dans "keep" la meilleure prise de chaque passage des DEUX voix ; le caméraman est retiré ensuite grâce à "camera".

        Réponds uniquement par un objet JSON, dans cet ordre :
        {"doublons":[{"retire":[ids des prises retirées],"redit_par":[ids de la prise gardée]}],"hors_script":[ids],
         "keep":[tous les ids gardés, dans l'ordre],"hesitations":[[id,index],...],"camera":[ids],"camera_mots":[[id,index],...],
         "note":"une phrase résumant ce que tu as retiré"}
        Tout segment absent de "keep" doit apparaître soit dans "retire" avec la prise qui le redit, soit dans "hors_script".
        """
        let reply = try await callClaude(system: system, messages: messages, model: model)
        guard let parsed = parseKeep(reply, valid: phrases.count) else { throw AutoEditError.badAnswer }
        var choice = parsed
        let checked = checkRemovals(parsed, reply: reply, phrases, script: script)
        choice.ids = dropRestarts(checked.ids, phrases)
        choice.offScript = checked.offScript
        return choice
    }

    let tolerance = max(3.0, target * 0.05)
    let system = """
    Tu es un monteur vidéo expert. On te donne la transcription d'un rush non scripté (le ton est libre, la personne improvise) \
    découpée en phrases numérotées avec leur durée. Construis le montage final d'une durée de \(fmt(target)) secondes (à ±\(fmt(tolerance)) s).
    Règles :
    - Supprime les doublons, prises ratées, faux départs, hésitations et phrases inachevées. Quand une idée est dite plusieurs fois, garde la meilleure prise (souvent la dernière complète).
    - Garde les passages les plus forts, clairs et utiles ; écarte le remplissage et les digressions.
    - Tu peux réordonner les phrases si cela rend le récit meilleur ; sinon garde l'ordre chronologique.
    - Ne coupe jamais une phrase en deux : tu choisis des phrases entières.
    - La somme des durées des phrases gardées doit se rapprocher le plus possible de \(fmt(target)) secondes.
    - Dans les phrases gardées, repère les mots à couper qui ne portent aucun sens (« euh », « heu », « hum », « ben »/« bah » \
      d'hésitation, tics sans valeur, premier mot d'une répétition bégayée). Chaque mot est précédé de son index entre crochets ; \
      donne-les sous "hesitations" : [[id de la phrase, index du mot], ...].
    - Ne garde jamais une phrase du caméraman : le montage ne contient que la personne filmée.
    - Si on te donne le script prévu, ne garde que des phrases du script (une prise de chacune) et retire tout le hors-script.
    Deux voix : le rush est filmé par un caméraman qui parle parfois (questions, relances, consignes comme « vas-y », \
    « c'est bon », « on la refait », réactions, rires). Chaque segment porte un indice de voix mesuré sur l'audio : \
    voix A = la voix qui parle le plus, voix B = l'autre, avec le niveau en dB et la hauteur en Hz. Derrière la caméra, \
    la voix du caméraman a souvent un niveau et une hauteur différents de la personne filmée. Ces mesures sont des indices \
    imparfaits : décide surtout avec le sens (qui pose la question, qui répond, qui parle de « tes vidéos », « ton agence »), \
    et s'il n'y a qu'une seule personne qui parle, ne marque personne. Une phrase qui continue ou conclut le propos \
    de la personne filmée (une fin de phrase, « voilà pour le premier point ») reste à elle, même si la mesure dit voix B. \
    En cas de doute, ne marque pas : couper la personne filmée est bien pire que laisser une phrase du caméraman. Donne sous "camera" les ids des segments dits par \
    le caméraman. Si un segment mélange les deux voix, donne sous "camera_mots" [[id, index du mot], ...] les mots du \
    caméraman et ne mets pas ce segment dans "camera".
    Réponds uniquement par un objet JSON : {"keep":[ids dans l'ordre final],"hesitations":[[id,index],...],"camera":[ids],\
    "camera_mots":[[id,index],...],"note":"une phrase expliquant tes choix"}
    """

    var best: (choice: Choice, error: Double)?
    for attempt in 0 ..< 3 {
        let reply = try await callClaude(system: system, messages: messages, model: model)
        guard let parsed = parseKeep(reply, valid: phrases.count) else { throw AutoEditError.badAnswer }
        let total = totalFor(parsed.ids.filter { !parsed.camera.contains($0) })
        let error = abs(total - target)
        trace("attempt \(attempt): \(parsed.ids.count) phrases, \(fmt(total)) s for target \(fmt(target)) s")
        if best == nil || error < best!.error { best = (parsed, error) }
        if error <= tolerance { break }
        messages.append(["role": "assistant", "content": reply])
        messages.append(["role": "user", "content": """
            Ce montage dure \(fmt(total)) s au lieu de \(fmt(target)) s (\(total > target ? "trop long" : "trop court") de \(fmt(error)) s). \
            Ajuste la sélection pour viser \(fmt(target)) s et renvoie le JSON complet.
            """])
    }
    return best!.choice
}

struct Choice {
    var ids: [Int]
    var note: String
    var hesitations: [(Int, Int)]
    var camera: Set<Int>
    var cameraWords: [(Int, Int)]
    var offScript: Set<Int> = []
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private func parseKeep(_ text: String, valid count: Int) -> Choice? {
    guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
          let json = try? JSONSerialization.jsonObject(with: Data(text[a ... b].utf8)) as? [String: Any],
          let keep = json["keep"] as? [Any] else { return nil }
    var seen = Set<Int>()
    let ids = keep.compactMap { ($0 as? Int) ?? Int("\($0)") }.filter { $0 >= 0 && $0 < count && seen.insert($0).inserted }
    func pairs(_ key: String) -> [(Int, Int)] {
        (json[key] as? [[Any]] ?? []).compactMap { pair in
            guard pair.count == 2, let p = (pair[0] as? Int) ?? Int("\(pair[0])"), let w = (pair[1] as? Int) ?? Int("\(pair[1])")
            else { return nil }
            return (p, w)
        }
    }
    let camera = Set((json["camera"] as? [Any] ?? []).compactMap { ($0 as? Int) ?? Int("\($0)") }.filter { $0 >= 0 && $0 < count })
    return ids.isEmpty ? nil : Choice(ids: ids, note: json["note"] as? String ?? "", hesitations: pairs("hesitations"),
                                      camera: camera, cameraWords: pairs("camera_mots"))
}

/// URL of the bridge agent (Bridge/main.swift) that runs `claude -p` outside the sandbox.
let bridgeURL = URL(string: "http://127.0.0.1:47821")!

/// True when the bridge answers and found the `claude` command.
func bridgeReady() async -> Bool {
    var req = URLRequest(url: bridgeURL.appendingPathComponent("health"))
    req.timeoutInterval = 2
    guard let (data, _) = try? await URLSession.shared.data(for: req),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
    return !(json["claude"] as? String ?? "").isEmpty
}

/// One Claude turn through the bridge. The CLI takes a single prompt, so earlier turns are folded into it.
private func callClaude(system: String, messages: [[String: String]], model: String) async throws -> String {
    let prompt = messages.count == 1 ? messages[0]["content"] ?? "" : messages.map { m in
        (m["role"] == "assistant" ? "Ta réponse précédente :\n" : "") + (m["content"] ?? "")
    }.joined(separator: "\n\n")
    var req = URLRequest(url: bridgeURL.appendingPathComponent("claude"))
    req.httpMethod = "POST"
    req.timeoutInterval = 300
    req.setValue("application/json", forHTTPHeaderField: "content-type")
    req.httpBody = try JSONSerialization.data(withJSONObject: ["system": system, "prompt": prompt, "model": model])
    let data: Data, response: URLResponse
    do { (data, response) = try await URLSession.shared.data(for: req) }
    catch { trace("bridge unreachable: \(error)"); throw AutoEditError.noBridge }
    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    guard (response as? HTTPURLResponse)?.statusCode == 200, let text = json?["text"] as? String else {
        throw AutoEditError.api(json?["error"] as? String ?? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
    }
    return text
}

private func contentWords(_ text: String) -> [String] {
    text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" })
        .map(String.init).filter { $0.count >= 3 }
}

/// Common French words that say nothing about which script line a segment comes from.
private let stopWords: Set<String> = ["les", "des", "une", "est", "que", "qui", "pas", "pour", "dans", "avec", "mais", "sur",
    "par", "plus", "tout", "tous", "son", "ses", "mes", "tes", "vos", "nos", "leur", "aux", "ont", "ça", "cette", "ces",
    "c'est", "j'ai", "on", "vous", "nous", "elle", "ils", "elles", "être", "avoir", "fait", "faire", "très", "bien",
    "alors", "donc", "aussi", "comme", "quand", "voilà", "bon", "ben", "bah", "euh", "heu", "hum", "oui", "non"]

private func keyWords(_ text: String) -> [String] { contentWords(text).filter { !stopWords.contains($0) } }

/// Share of the segment's key words found in the script (1 = every word of the segment is in the script).
private func scriptCoverage(_ p: Phrase, _ script: Set<String>) -> Double {
    let words = keyWords(p.text)
    guard !words.isEmpty else { return 0 }
    return Double(words.filter { script.contains($0) }.count) / Double(words.count)
}

/// Safety net for the Silences tab. A segment stays removed only when:
/// - it is a duplicate: Claude names the later, kept take that says it again, and that take really repeats its words;
/// - or it is off-script: with a script, most of its words are not in the script; without one, it is a short remark.
/// Everything else is put back, in order.
private func checkRemovals(_ c: Choice, reply: String, _ phrases: [Phrase], script: String?) -> (ids: [Int], offScript: Set<Int>) {
    var redoneBy: [Int: [Int]] = [:]
    var claimedOff = Set<Int>()
    if let a = reply.firstIndex(of: "{"), let b = reply.lastIndex(of: "}"),
       let json = try? JSONSerialization.jsonObject(with: Data(reply[a ... b].utf8)) as? [String: Any] {
        for group in json["doublons"] as? [[String: Any]] ?? [] {
            func ints(_ k: String) -> [Int] {
                (group[k] as? [Any] ?? []).compactMap { ($0 as? Int) ?? Int("\($0)") }.filter { $0 >= 0 && $0 < phrases.count }
            }
            for id in ints("retire") { redoneBy[id, default: []] += ints("redit_par") }
        }
        claimedOff = Set((json["hors_script"] as? [Any] ?? []).compactMap { ($0 as? Int) ?? Int("\($0)") })
    }
    let scriptWords = script.map { Set(keyWords($0)) }
    let kept = Set(c.ids)
    var out: [Int] = [], offScript = Set<Int>()
    for p in phrases {
        if kept.contains(p.id) || c.camera.contains(p.id) { out.append(p.id); continue }
        let later = (redoneBy[p.id] ?? []).filter { $0 > p.id && kept.contains($0) }
        let words = contentWords(p.text)
        let retake = Set(later.flatMap { contentWords(phrases[$0].text) })
        let shared = words.filter { retake.contains($0) }.count
        // Short false starts ("La première étape c'est de") need most of their words in the retake; at least 1 shared word.
        if !later.isEmpty, shared >= 1, Double(shared) >= Double(words.count) * 0.5 {
            trace("duplicate \(p.id) redone by \(later)")
            continue
        }
        if claimedOff.contains(p.id) {
            if let scriptWords {
                let coverage = scriptCoverage(p, scriptWords)
                if coverage < 0.6 { trace("off-script \(p.id) (\(Int(coverage * 100))% in script)"); offScript.insert(p.id); continue }
                trace("put back \(p.id): in the script (\(Int(coverage * 100))%)")
            } else if p.words.count <= 12 {
                trace("off-script remark \(p.id)"); offScript.insert(p.id); continue
            } else {
                trace("put back \(p.id): too long for a remark without a script")
            }
        } else {
            trace("put back \(p.id): not a duplicate (\(shared)/\(words.count) words in \(later))")
        }
        out.append(p.id)
    }
    return (out, offScript)
}

/// Safety net: if a kept segment is directly followed by a longer one that starts with the same words,
/// the first one is an abandoned attempt the AI let through.
private func dropRestarts(_ ids: [Int], _ phrases: [Phrase]) -> [Int] {
    func head(_ id: Int) -> [String] {
        phrases[id].text.lowercased().split(separator: " ").prefix(2).map { $0.filter { $0.isLetter || $0.isNumber } }
    }
    var out: [Int] = []
    for (i, id) in ids.enumerated() {
        if i + 1 < ids.count {
            let next = ids[i + 1]
            let h = head(id)
            if h.count == 2, h.joined().count >= 5, h == head(next), phrases[next].duration > phrases[id].duration {
                trace("dropRestarts: dropped \(id) (restarted by \(next))")
                continue
            }
        }
        out.append(id)
    }
    return out
}

// MARK: - Plan

/// Frame-aligned clip ranges for the chosen phrases. Padding never reaches into a neighbouring phrase;
/// consecutive phrases are joined when the natural pause between them is shorter than `maxPause`.
func ranges(for ids: [Int], phrases: [Phrase], duration: Double, maxPause: Double,
            padBefore: Double = 0.1, padAfter: Double = 0.15) -> [(start: Double, end: Double)] {
    var out: [(start: Double, end: Double)] = []
    var lastID: Int?
    for id in ids {
        let p = phrases[id]
        let prevEnd = id > 0 ? phrases[id - 1].end : 0
        let nextStart = id + 1 < phrases.count ? phrases[id + 1].start : duration
        let start = p.start - min(padBefore, max(p.start - prevEnd, 0) / 2)
        let end = p.end + min(padAfter, max(nextStart - p.end, 0) / 2)
        if let last = lastID, id == last + 1, p.start - phrases[last].end < maxPause, !out.isEmpty {
            out[out.count - 1].end = end
        } else {
            out.append((start, end))
        }
        lastID = id
    }
    let cuts = ids.flatMap { hesitationCuts(phrases[$0]) }
    return cuts.isEmpty ? out : out.flatMap { subtract($0, cuts) }.filter { $0.end - $0.start >= 0.05 }
}

/// Time ranges of the words marked as hesitations, with a little of the pause around each.
private func hesitationCuts(_ p: Phrase) -> [(start: Double, end: Double)] {
    p.hesitations.sorted().compactMap { i in
        guard i < p.words.count else { return nil }
        let w = p.words[i]
        let before = i > 0 ? w.start - p.words[i - 1].end : 0.08
        let after = i + 1 < p.words.count ? p.words[i + 1].start - w.end : 0.08
        return (w.start - min(max(before, 0), 0.08), w.end + min(max(after, 0), 0.08))
    }
}

private func subtract(_ r: (start: Double, end: Double), _ cuts: [(start: Double, end: Double)]) -> [(start: Double, end: Double)] {
    cuts.reduce([r]) { pieces, c in
        pieces.flatMap { s -> [(start: Double, end: Double)] in
            guard c.end > s.start, c.start < s.end else { return [s] }
            var parts: [(start: Double, end: Double)] = []
            if c.start > s.start { parts.append((s.start, c.start)) }
            if c.end < s.end { parts.append((c.end, s.end)) }
            return parts
        }
    }
}

func autoPlan(ids: [Int], phrases: [Phrase], profile: AudioProfile, maxPause: Double) -> CutPlan {
    let fps = profile.fps
    var segs: [CutPlan.Segment] = []
    for r in ranges(for: ids, phrases: phrases, duration: profile.duration, maxPause: maxPause) {
        let a = Int64((r.start * fps).rounded()), b = min(Int64((r.end * fps).rounded()), profile.totalFrames)
        if b > a { segs.append(.init(silent: false, start: a, end: b)) }
    }
    let kept = segs.reduce(0) { $0 + ($1.end - $1.start) }
    return CutPlan(segments: segs, cuts: [], removedSeconds: profile.duration - Double(kept) / fps,
                   keptSeconds: Double(kept) / fps)
}

/// Silences-tab plan with IA on: the phrases the AI kept, then the usual silence cutting (threshold, minimum
/// duration, margin) applied inside them. Cheap, so sliders stay live without calling the AI again.
func scriptedPlan(ids: [Int], phrases: [Phrase], profile: AudioProfile, settings: SilenceSettings) -> CutPlan {
    let speech = makePlan(profile, settings).segments.filter { !$0.silent }
    let fps = profile.fps
    var out: [CutPlan.Segment] = []
    for r in ranges(for: ids, phrases: phrases, duration: profile.duration, maxPause: 0,
                    padBefore: settings.padding, padAfter: settings.padding) {
        let a = Int64((r.start * fps).rounded()), b = min(Int64((r.end * fps).rounded()), profile.totalFrames)
        for seg in speech {
            let lo = max(a, seg.start), hi = min(b, seg.end)
            guard hi > lo else { continue }
            if let last = out.last, last.end == lo { out[out.count - 1].end = hi }
            else { out.append(.init(silent: false, start: lo, end: hi)) }
        }
    }
    let kept = out.reduce(0) { $0 + ($1.end - $1.start) }
    return CutPlan(segments: out, cuts: [], removedSeconds: profile.duration - Double(kept) / fps,
                   keptSeconds: Double(kept) / fps)
}

func buildAutoEdit(phrases: [Phrase], profile: AudioProfile, target: Double?, script: String? = nil, model: String,
                   maxPause: Double) async throws -> AutoResult {
    let c = try await chooseKeptPhrases(phrases, target: target, script: script, model: model) { ids in
        autoPlan(ids: ids, phrases: phrases, profile: profile, maxPause: maxPause).keptSeconds
    }
    // Montage auto only ever keeps the person filmed; the Silences tab keeps both voices and lets the toggle decide.
    let ids = target == nil ? c.ids : c.ids.filter { !c.camera.contains($0) }
    var marked = phrases
    for (p, w) in c.hesitations where p < marked.count && ids.contains(p) && w >= 0 && w < marked[p].words.count {
        marked[p].hesitations.insert(w)
    }
    for (p, w) in c.cameraWords where p < marked.count && !c.camera.contains(p) && w >= 0 && w < marked[p].words.count {
        marked[p].cameraWords.insert(w)
    }
    trace("camera: \(c.camera.sorted()) words: \(c.cameraWords.count)")
    var result = AutoResult(ids: ids, plan: CutPlan(segments: [], cuts: [], removedSeconds: 0, keptSeconds: 0), phrases: marked,
                            kept: [], total: 0, note: c.note, camera: c.camera, offScript: c.offScript)
    let cutIDs = result.ids(cuttingCamera: true), cutPhrases = result.phrases(cuttingCamera: true)
    result.plan = autoPlan(ids: cutIDs, phrases: cutPhrases, profile: profile, maxPause: maxPause)
    result.kept = cutIDs.map { cutPhrases[$0] }
    result.total = result.plan.keptSeconds
    return result
}
