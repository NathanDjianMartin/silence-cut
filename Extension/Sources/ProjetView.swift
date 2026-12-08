import SwiftUI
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

    static func current() -> FinalCutPlace? {
        guard let host = ProExtensionHostSingleton() as? FCPXHost,
              let sequence = host.timeline?.activeSequence else { return nil }
        var project: String?, event: String?, library: URL?
        var node: FCPXObject? = sequence
        while let n = node {
            switch n.objectType {
            case .project: project = (n as? FCPXProject)?.name
            case .event: event = (n as? FCPXEvent)?.name
            case .library: library = (n as? FCPXLibrary)?.url
            default: break
            }
            node = n.container
        }
        guard let event, let library else { return nil }
        return FinalCutPlace(libraryPath: library.path, event: event, project: project ?? sequence.name,
                             bundleId: host.bundleIdentifier)
    }
}

struct ProjetStatus: Decodable, Equatable {
    struct Item: Decodable, Equatable, Hashable { var name: String; var duration: Double }
    var id: String?
    var stage: String?
    var detail: String?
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
    @Published var place: FinalCutPlace?
    @Published var status: ProjetStatus?
    @Published var error = ""
    private var timer: Timer?

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    var running: Bool { status?.running == true && status?.done != true }

    func refresh() {
        if let p = FinalCutPlace.current() { place = p }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: bridgeURL.appendingPathComponent("projet")),
                  let s = try? JSONDecoder().decode(ProjetStatus.self, from: data) else { return }
            if s != status { status = s }
        }
    }

    func start() {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let place else { return }
        error = ""
        var job: [String: Any] = ["prompt": text, "libraryPath": place.libraryPath, "eventPath": place.eventPath,
                                  "event": place.event]
        if let p = place.project { job["project"] = p }
        if let b = place.bundleId { job["finalCut"] = b }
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
            if let p = model.place {
                LabeledContent("Événement") {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(p.event).lineLimit(1).truncationMode(.middle)
                        Text(p.libraryName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            } else {
                Text("Ouvrez un projet de l'événement dans la timeline.").foregroundStyle(.secondary)
            }
        }
        Section("Demande à Claude") {
            TextEditor(text: $model.prompt)
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 110, maxHeight: 240)
                .disabled(model.running)
            HStack {
                Spacer()
                if model.running {
                    Button("Arrêter") { model.stop() }
                } else {
                    Button("Lancer") { model.start() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(model.place == nil || model.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
