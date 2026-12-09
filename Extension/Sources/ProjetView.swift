import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ProExtensionHost

// Mode « Tout le projet » : un prompt libre sur tous les rushs de l'événement du projet ouvert dans la timeline.
// Le panneau (sandbox) envoie la demande au relais (POST /projet), qui lance Projet/montage_projet.py hors sandbox :
// transcription, Claude écrit le plan, hésitations coupées, un projet Final Cut par montage, importé en FCPXML.

enum PanelScope: String, CaseIterable, Identifiable {
    case clip = "Un clip"
    case projet = "Tout le projet"
    var id: String { rawValue }
}

/// Bibliothèque, événement et projet de la timeline active, lus dans Final Cut.
struct FinalCutPlace: Equatable {
    var libraryPath: String
    var event: String
    var project: String?
    var bundleId: String?
    var eventPath: String { (libraryPath as NSString).appendingPathComponent(event) }
    var libraryName: String { ((libraryPath as NSString).lastPathComponent as NSString).deletingPathExtension }

    private static var lastTrace = ""
    /// Journal (tmp/silencecut.log du conteneur) seulement quand le résultat change : le minuteur appelle souvent.
    private static func note(_ s: String) {
        if s != lastTrace { lastTrace = s; trace("place: " + s) }
    }

    static func current() -> FinalCutPlace? {
        guard let raw = ProExtensionHostSingleton() else { note("pas d'hôte"); return nil }
        guard let host = raw as? FCPXHost else { note("hôte \(type(of: raw)) sans FCPXHost"); return nil }
        guard let timeline = host.timeline else { note("\(host.bundleIdentifier) : pas de timeline"); return nil }
        guard let sequence = timeline.activeSequence else { note("\(host.bundleIdentifier) : pas de séquence active"); return nil }
        var project: String?, event: String?, library: URL?
        var chain: [String] = []
        var node: FCPXObject? = sequence
        while let n = node {
            chain.append("\(n.objectType.rawValue):\(type(of: n))")
            switch n.objectType {
            case .project: project = (n as? FCPXProject)?.name
            case .event: event = (n as? FCPXEvent)?.name
            case .library: library = (n as? FCPXLibrary)?.url
            default: break
            }
            node = n.container
        }
        note("\(host.bundleIdentifier) séquence « \(sequence.name) » chaîne \(chain) événement \(event ?? "nil") bibliothèque \(library?.path ?? "nil")")
        guard let event, let library else { return nil }
        return FinalCutPlace(libraryPath: library.path, event: event, project: project ?? sequence.name,
                             bundleId: host.bundleIdentifier)
    }
}

/// Un événement d'une bibliothèque ouverte, listé par le relais (GET /evenements).
struct OpenEvent: Decodable, Equatable, Hashable, Identifiable {
    var libraryPath: String
    var library: String
    var event: String
    var eventPath: String
    var media: Int
    var finalCut: String
    var id: String { eventPath }
}

/// Format des séquences créées. "auto" : 9:16 ou 16:9 d'après le premier rush, 4K si le rush l'est.
enum SequenceSize: String, CaseIterable, Identifiable {
    case auto, v4k = "2160x3840", vhd = "1080x1920", h4k = "3840x2160", hhd = "1920x1080", square = "1080x1080", portrait = "1080x1350"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "Auto (d'après les rushs)"
        case .v4k: return "9:16 · 2160 × 3840"
        case .vhd: return "9:16 · 1080 × 1920"
        case .h4k: return "16:9 · 3840 × 2160"
        case .hhd: return "16:9 · 1920 × 1080"
        case .square: return "1:1 · 1080 × 1080"
        case .portrait: return "4:5 · 1080 × 1350"
        }
    }
}

enum SequenceRate: String, CaseIterable, Identifiable {
    case auto, r23976 = "23.976", r24 = "24", r25 = "25", r2997 = "29.97", r30 = "30", r50 = "50", r5994 = "59.94", r60 = "60"
    var id: String { rawValue }
    var title: String { self == .auto ? "Auto (d'après les rushs)" : rawValue.replacingOccurrences(of: ".", with: ",") + " i/s" }
}

struct ProjetStatus: Decodable, Equatable {
    struct Item: Decodable, Equatable, Hashable { var name: String; var duration: Double }
    var id: String?
    var stage: String?
    var detail: String?
    /// 0 à 1 pendant la transcription et pendant que Claude monte, absent aux autres étapes.
    var progress: Double?
    var done: Bool?
    var ok: Bool?
    var running: Bool?
    var summary: String?
    var problems: [String]?
    var projects: [Item]?
}

@MainActor
final class ProjetModel: ObservableObject {
    @Published var prompt = UserDefaults.standard.string(forKey: "projetPrompt") ?? "" {
        didSet { UserDefaults.standard.set(prompt, forKey: "projetPrompt") }
    }
    /// Fichiers joints au prompt (chemins). Le relais les passe au script, qui les copie pour que Claude les lise.
    @Published var files = UserDefaults.standard.stringArray(forKey: "projetFiles") ?? [] {
        didSet { UserDefaults.standard.set(files, forKey: "projetFiles") }
    }
    @Published var place: FinalCutPlace?          // timeline active, quand Final Cut en donne une
    @Published var events: [OpenEvent] = []
    /// Événement choisi (chemin du dossier). Suit la timeline active quand elle change.
    @Published var selected = UserDefaults.standard.string(forKey: "projetEvent") ?? "" {
        didSet { UserDefaults.standard.set(selected, forKey: "projetEvent") }
    }
    @Published var status: ProjetStatus?
    @Published var error = ""
    @Published var size = SequenceSize(rawValue: UserDefaults.standard.string(forKey: "projetSize") ?? "") ?? .auto {
        didSet { UserDefaults.standard.set(size.rawValue, forKey: "projetSize") }
    }
    @Published var rate = SequenceRate(rawValue: UserDefaults.standard.string(forKey: "projetRate") ?? "") ?? .auto {
        didSet { UserDefaults.standard.set(rate.rawValue, forKey: "projetRate") }
    }
    private var timer: Timer?

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    var running: Bool { status?.running == true && status?.done != true }

    var chosen: OpenEvent? { events.first { $0.eventPath == selected } }

    func refresh() {
        let now = FinalCutPlace.current()
        if let now, now != place {
            place = now
            selected = now.eventPath
        }
        Task {
            if let (data, _) = try? await URLSession.shared.data(from: bridgeURL.appendingPathComponent("evenements")),
               let list = try? JSONDecoder().decode([String: [OpenEvent]].self, from: data)["events"], list != events {
                events = list
            }
            if chosen == nil, let first = events.first(where: { $0.eventPath == place?.eventPath }) ?? events.first {
                selected = first.eventPath
            }
        }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: bridgeURL.appendingPathComponent("projet")),
                  let s = try? JSONDecoder().decode(ProjetStatus.self, from: data) else { return }
            if s != status { status = s }
        }
    }

    func start() {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let ev = chosen else { return }
        error = ""
        var job: [String: Any] = ["prompt": text, "libraryPath": ev.libraryPath, "eventPath": ev.eventPath,
                                  "event": ev.event, "finalCut": place?.bundleId ?? ev.finalCut,
                                  "size": size.rawValue, "rate": rate.rawValue, "files": files]
        if let p = place, p.eventPath == ev.eventPath, let name = p.project { job["project"] = name }
        Task {
            do {
                var req = URLRequest(url: bridgeURL.appendingPathComponent("projet"))
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "content-type")
                req.httpBody = try JSONSerialization.data(withJSONObject: job)
                let (data, response) = try await URLSession.shared.data(for: req)
                if (response as? HTTPURLResponse)?.statusCode != 200 {
                    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    error = json?["error"] as? String ?? "Le relais a refusé la demande."
                }
            } catch {
                self.error = AutoEditError.noBridge.localizedDescription
            }
            refresh()
        }
    }

    func addFiles(_ urls: [URL]) {
        for u in urls where u.isFileURL && !files.contains(u.path) { files.append(u.path) }
    }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Joindre"
        guard panel.runModal() == .OK else { return }
        addFiles(panel.urls)
    }

    func stop() {
        var req = URLRequest(url: bridgeURL.appendingPathComponent("projet/stop"))
        req.httpMethod = "POST"
        Task { _ = try? await URLSession.shared.data(for: req); refresh() }
    }
}

struct ProjetView: View {
    @ObservedObject var model: ProjetModel

    var body: some View {
        Section {
            if model.events.isEmpty {
                Text("Aucune bibliothèque ouverte.").foregroundStyle(.secondary)
            } else {
                Picker("Événement", selection: $model.selected) {
                    ForEach(model.events) { e in
                        Text("\(e.library) › \(e.event) (\(e.media))").tag(e.eventPath)
                    }
                }
            }
            Picker("Format", selection: $model.size) {
                ForEach(SequenceSize.allCases) { Text($0.title).tag($0) }
            }
            Picker("Cadence", selection: $model.rate) {
                ForEach(SequenceRate.allCases) { Text($0.title).tag($0) }
            }
        }
        Section("Demande à Claude") {
            TextEditor(text: $model.prompt)
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 110, maxHeight: 240)
                .disabled(model.running)
                .dropDestination(for: URL.self) { urls, _ in model.addFiles(urls); return !urls.isEmpty }
            ForEach(model.files, id: \.self) { path in
                HStack(spacing: 6) {
                    Image(systemName: "doc").foregroundStyle(.secondary)
                    Text((path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle).help(path)
                    if !FileManager.default.fileExists(atPath: path) {
                        Text("introuvable").font(.caption).foregroundStyle(.orange)
                    }
                    Spacer()
                    Button { model.files.removeAll { $0 == path } } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                        .disabled(model.running)
                }
            }
            HStack {
                Button { model.chooseFiles() } label: { Label("Joindre des fichiers", systemImage: "paperclip") }
                    .disabled(model.running)
                Spacer()
                if model.running {
                    Button("Arrêter") { model.stop() }
                } else {
                    Button("Lancer") { model.start() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(model.chosen == nil || model.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if !model.error.isEmpty { Text(model.error).font(.caption).foregroundStyle(.orange) }
        }
        if let s = model.status, s.id != nil { progress(s) }
    }

    @ViewBuilder private func progress(_ s: ProjetStatus) -> some View {
        Section {
            if s.done == true {
                Label(s.detail ?? "", systemImage: s.ok == true ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(s.ok == true ? Color.green : Color.red)
            } else if s.running == true, let f = s.progress {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(s.stage ?? "…")
                        Spacer()
                        Text("\(Int((min(max(f, 0), 1) * 100).rounded())) %").monospacedDigit().foregroundStyle(.secondary)
                    }
                    ProgressView(value: min(max(f, 0), 1))
                        .animation(.easeOut(duration: 0.4), value: f)
                    if let d = s.detail, !d.isEmpty { Text(d).font(.caption).foregroundStyle(.secondary) }
                }
            } else if s.running == true {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(s.stage ?? "…")
                }
                if let d = s.detail, !d.isEmpty { Text(d).font(.caption).foregroundStyle(.secondary) }
            } else {
                Label("Interrompu.", systemImage: "stop.circle").foregroundStyle(.secondary)
            }
            ForEach(s.projects ?? [], id: \.self) { p in
                LabeledContent(p.name) { Text(clock(p.duration)).monospacedDigit() }
            }
            if let summary = s.summary, !summary.isEmpty {
                Text(summary).font(.callout).textSelection(.enabled)
            }
            ForEach(s.problems ?? [], id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
        }
    }
}
