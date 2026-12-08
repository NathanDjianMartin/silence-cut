import Foundation
import Network

// SilenceCut bridge: the FCP extension is sandboxed and cannot run the `claude` command itself (no access to ~/.claude
// nor to the login keychain). This tiny agent, started by launchd in the user session, listens on 127.0.0.1 only and
// runs `claude -p` for it, so the AI uses the Claude subscription instead of an API key.
//
//   GET  /health -> {"ok":true,"claude":"/path/to/claude"}
//   POST /claude {"system": "...", "prompt": "...", "model": "opus", "effort": "medium"} -> {"text": "..."} or {"error": "..."}
//   POST /projet {"prompt", "libraryPath", "eventPath", "event", "project", "finalCut"} -> {"id": "..."}
//        mode « Tout le projet » : lance Resources/montage_projet.py sur tous les rushs de l'événement
//   GET  /projet       -> état du dernier travail (status.json écrit par le script) + "running"
//   POST /projet/stop  -> arrête le travail en cours
//   GET  /evenements   -> événements des bibliothèques ouvertes dans Final Cut (classique ou Creator Studio)

let port: NWEndpoint.Port = 47821
let queue = DispatchQueue(label: "bridge", attributes: .concurrent)

func log(_ s: String) {
    FileHandle.standardError.write(Data("\(Date()) \(s)\n".utf8))
}

/// launchd gives a bare PATH: look where the installer and Homebrew put `claude`, then ask a login shell.
func findClaude() -> String? {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    for p in ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
    where FileManager.default.isExecutableFile(atPath: p) { return p }
    let sh = Process()
    sh.executableURL = URL(fileURLWithPath: "/bin/zsh")
    sh.arguments = ["-lc", "command -v claude"]
    let out = Pipe()
    sh.standardOutput = out
    try? sh.run()
    sh.waitUntilExit()
    let path = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return path.isEmpty ? nil : path
}

/// Runs one non-interactive Claude turn: no tools, no MCP, no settings, no saved session, from an empty folder.
func runClaude(system: String, prompt: String, model: String, effort: String) -> (text: String?, error: String?) {
    guard let claude = findClaude() else { return (nil, "Commande claude introuvable sur ce Mac.") }
    let work = FileManager.default.temporaryDirectory.appendingPathComponent("silencecut-bridge")
    try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

    let p = Process()
    p.executableURL = URL(fileURLWithPath: claude)
    p.currentDirectoryURL = work
    p.arguments = ["-p", "--model", model, "--effort", effort, "--system-prompt", system, "--tools", "", "--strict-mcp-config",
                   "--setting-sources", "", "--disable-slash-commands", "--no-session-persistence",
                   "--output-format", "json"]
    var env = ProcessInfo.processInfo.environment
    env["ANTHROPIC_API_KEY"] = nil   // force the subscription login, never a stray API key
    env["PATH"] = "\(URL(fileURLWithPath: claude).deletingLastPathComponent().path):/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
    p.environment = env
    let input = Pipe(), output = Pipe(), errors = Pipe()
    p.standardInput = input
    p.standardOutput = output
    p.standardError = errors

    do { try p.run() } catch { return (nil, "Lancement de claude impossible : \(error.localizedDescription)") }
    // Read both pipes while the process runs so a large answer cannot block it.
    var outData = Data(), errData = Data()
    let group = DispatchGroup()
    group.enter(); queue.async { outData = output.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    group.enter(); queue.async { errData = errors.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    input.fileHandleForWriting.write(Data(prompt.utf8))
    try? input.fileHandleForWriting.close()

    let timer = DispatchWorkItem { if p.isRunning { log("timeout, killing claude"); p.terminate() } }
    queue.asyncAfter(deadline: .now() + 290, execute: timer)
    p.waitUntilExit()
    timer.cancel()
    group.wait()

    let json = try? JSONSerialization.jsonObject(with: outData) as? [String: Any]
    if let json, json["is_error"] as? Bool != true, let text = json["result"] as? String { return (text, nil) }
    let message = (json?["result"] as? String)
        ?? String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    log("claude failed (status \(p.terminationStatus)): \(message.prefix(500))")
    return (nil, message.isEmpty ? "claude a échoué (code \(p.terminationStatus))." : String(message.prefix(400)))
}

// MARK: - Mode « Tout le projet »

let projetLock = NSLock()
var projetProcess: Process?

var supportDir: URL {
    let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SilenceCut")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

/// Le script est rangé dans SilenceCut.app/Contents/Resources, à côté de Contents/Helpers où tourne ce relais.
var projetScript: URL {
    URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/montage_projet.py")
}

func startProjet(_ job: [String: Any]) -> (id: String?, error: String?) {
    guard let prompt = job["prompt"] as? String, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return (nil, "Demande vide.") }
    guard FileManager.default.fileExists(atPath: projetScript.path) else { return (nil, "montage_projet.py absent : relancez build.sh.") }
    stopProjet()
    let id = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    var j = job
    j["id"] = id
    let jobURL = supportDir.appendingPathComponent("job.json")
    let status: [String: Any] = ["id": id, "prompt": prompt, "stage": "Démarrage", "done": false, "ok": false]
    guard let data = try? JSONSerialization.data(withJSONObject: j),
          (try? data.write(to: jobURL)) != nil,
          (try? JSONSerialization.data(withJSONObject: status).write(to: supportDir.appendingPathComponent("status.json"))) != nil
    else { return (nil, "Écriture du travail impossible.") }

    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    p.arguments = [projetScript.path, "run", jobURL.path]
    var env = ProcessInfo.processInfo.environment
    env["ANTHROPIC_API_KEY"] = nil
    p.environment = env
    let logURL = supportDir.appendingPathComponent("projet.log")
    FileManager.default.createFile(atPath: logURL.path, contents: nil)
    let logFile = try? FileHandle(forWritingTo: logURL)
    p.standardOutput = logFile ?? FileHandle.nullDevice
    p.standardError = logFile ?? FileHandle.nullDevice
    do { try p.run() } catch { return (nil, "Lancement impossible : \(error.localizedDescription)") }
    projetLock.lock(); projetProcess = p; projetLock.unlock()
    log("projet \(id) lancé : \(j["event"] ?? "?")")
    return (id, nil)
}

func stopProjet() {
    projetLock.lock(); let p = projetProcess; projetProcess = nil; projetLock.unlock()
    if let p, p.isRunning { p.terminate() }    // le script tue aussi le claude en cours et écrit « Arrêté »
}

func projetStatus() -> [String: Any] {
    var s = (try? JSONSerialization.jsonObject(with: Data(contentsOf: supportDir.appendingPathComponent("status.json"))))
        as? [String: Any] ?? [:]
    projetLock.lock(); s["running"] = projetProcess?.isRunning == true; projetLock.unlock()
    return s
}

/// Bibliothèques que Final Cut tient ouvertes (lsof sur ses process), puis leurs événements : un dossier avec
/// CurrentVersion.fcpevent. Le panneau (sandbox) ne peut pas le savoir seul quand aucune séquence n'est active.
func openEvents() -> [[String: Any]] {
    func run(_ tool: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
    var libraries: [String: String] = [:]          // chemin -> identifiant du Final Cut qui l'a ouverte
    for (bundle, exe) in [("com.apple.FinalCutApp", "Final Cut Pro Creator Studio.app"), ("com.apple.FinalCut", "Final Cut Pro.app")] {
        for pid in run("/usr/bin/pgrep", ["-f", "\(exe)/Contents/MacOS/Final Cut Pro$"]).split(separator: "\n") {
            for line in run("/usr/sbin/lsof", ["-Fn", "-p", String(pid)]).split(separator: "\n") where line.hasPrefix("n") {
                if let r = line.range(of: ".fcpbundle") {
                    libraries[String(line[line.index(after: line.startIndex)..<r.upperBound])] = bundle
                }
            }
        }
    }
    let fm = FileManager.default
    var events: [[String: Any]] = []
    for (lib, bundle) in libraries.sorted(by: { $0.key < $1.key }) {
        for name in ((try? fm.contentsOfDirectory(atPath: lib)) ?? []).sorted() where !name.hasPrefix(".") && !name.hasPrefix("__") {
            let dir = (lib as NSString).appendingPathComponent(name)
            guard fm.fileExists(atPath: (dir as NSString).appendingPathComponent("CurrentVersion.fcpevent")) else { continue }
            let media = (try? fm.contentsOfDirectory(atPath: (dir as NSString).appendingPathComponent("Original Media")))?
                .filter { !$0.hasPrefix(".") }.count ?? 0
            events.append(["libraryPath": lib, "library": ((lib as NSString).lastPathComponent as NSString).deletingPathExtension,
                           "event": name, "eventPath": dir, "media": media, "finalCut": bundle])
        }
    }
    return events
}

// MARK: - Minimal HTTP over loopback

func respond(_ c: NWConnection, _ status: Int, _ body: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
    let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: application/json\r\n"
        + "Content-Length: \(data.count)\r\nConnection: close\r\n\r\n"
    c.send(content: Data(head.utf8) + data, completion: .contentProcessed { _ in c.cancel() })
}

func handle(_ c: NWConnection, _ buffer: Data = Data()) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { chunk, _, done, error in
        var buf = buffer
        if let chunk { buf.append(chunk) }
        guard let sep = buf.range(of: Data("\r\n\r\n".utf8)) else {
            if done || error != nil { c.cancel() } else { handle(c, buf) }
            return
        }
        let head = String(decoding: buf[..<sep.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let request = lines.first?.split(separator: " ").map(String.init) ?? []
        let length = lines.dropFirst().compactMap { line -> Int? in
            let kv = line.split(separator: ":", maxSplits: 1)
            return kv.count == 2 && kv[0].lowercased() == "content-length" ? Int(kv[1].trimmingCharacters(in: .whitespaces)) : nil
        }.first ?? 0
        let body = buf[sep.upperBound...]
        if body.count < length {
            if done || error != nil { c.cancel() } else { handle(c, buf) }
            return
        }
        guard request.count >= 2 else { respond(c, 400, ["error": "requête invalide"]); return }
        switch (request[0], request[1]) {
        case ("GET", "/health"):
            respond(c, 200, ["ok": true, "claude": findClaude() ?? ""])
        case ("POST", "/claude"):
            guard let json = try? JSONSerialization.jsonObject(with: Data(body.prefix(length))) as? [String: Any],
                  let prompt = json["prompt"] as? String else { respond(c, 400, ["error": "JSON invalide"]); return }
            let system = json["system"] as? String ?? ""
            let model = json["model"] as? String ?? "opus"
            let effort = json["effort"] as? String ?? "medium"
            queue.async {
                let started = Date()
                let r = runClaude(system: system, prompt: prompt, model: model, effort: effort)
                log("claude \(model)/\(effort) \(prompt.count) chars -> \(r.error == nil ? "ok" : "error") in \(Int(Date().timeIntervalSince(started))) s")
                if let text = r.text { respond(c, 200, ["text": text]) } else { respond(c, 502, ["error": r.error ?? "?"]) }
            }
        case ("POST", "/projet"):
            guard let json = try? JSONSerialization.jsonObject(with: Data(body.prefix(length))) as? [String: Any]
            else { respond(c, 400, ["error": "JSON invalide"]); return }
            let r = startProjet(json)
            if let id = r.id { respond(c, 200, ["id": id]) } else { respond(c, 400, ["error": r.error ?? "?"]) }
        case ("GET", "/projet"):
            respond(c, 200, projetStatus())
        case ("GET", "/evenements"):
            queue.async { respond(c, 200, ["events": openEvents()]) }
        case ("POST", "/projet/stop"):
            stopProjet()
            respond(c, 200, ["ok": true])
        default:
            respond(c, 404, ["error": "inconnu"])
        }
    }
}

let params = NWParameters.tcp
params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
params.allowLocalEndpointReuse = true
let listener = try NWListener(using: params)
listener.newConnectionHandler = { c in
    c.start(queue: queue)
    handle(c)
}
listener.stateUpdateHandler = { state in
    log("listener \(state)")
    if case .failed = state { exit(1) }
}
listener.start(queue: queue)
log("SilenceCut bridge on 127.0.0.1:\(port), claude = \(findClaude() ?? "introuvable")")
dispatchMain()
