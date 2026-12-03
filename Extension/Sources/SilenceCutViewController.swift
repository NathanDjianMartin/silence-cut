import Cocoa
import SwiftUI
import ProExtensionHost
import UniformTypeIdentifiers

enum EditMode: String, CaseIterable, Identifiable {
    case silences = "Silences"
    case auto = "Montage auto"
    var id: String { rawValue }
}

@MainActor
final class PanelModel: ObservableObject {
    @Published var file: URL?
    @Published var profile: AudioProfile?
    @Published var settings = SilenceSettings()
    @Published var status = ""
    @Published var busy = false
    @Published var progress = 0.0
    @Published var targetSeconds = 60.0
    @Published var autoTarget: Double?        // target the current "auto" result was built for
    /// Model alias passed to `claude --model` (the subscription's quota is used, no API key).
    @Published var model = UserDefaults.standard.string(forKey: "claudeModel") ?? "sonnet" {
        didSet { UserDefaults.standard.set(model, forKey: "claudeModel") }
    }
    @Published var bridgeOK: Bool?            // nil = not checked yet
    @Published var phrases: [Phrase]?
    @Published var auto: AutoResult?          // "Montage auto" tab
    /// "Durée cible": Claude picks and reorders phrases to reach a length (Montage auto). Needs the AI.
    @Published var useTarget = false {
        didSet {
            guard scriptedAI, profile != nil, !busy else { return }
            if useTarget, auto == nil { generate(scripted: false) }
            else if !useTarget, scripted == nil { generate(scripted: true) }
        }
    }
    var mode: EditMode { useTarget && scriptedAI ? .auto : .silences }
    /// "IA" option of the Silences tab: on by default, so a dropped clip gets its silences cut, then its bad takes removed.
    @Published var scriptedAI = UserDefaults.standard.object(forKey: "scriptedAI") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(scriptedAI, forKey: "scriptedAI")
            if scriptedAI, profile != nil, !busy {
                if mode == .auto, auto == nil { generate(scripted: false) }
                else if mode == .silences, scripted == nil { generate(scripted: true) }
            }
        }
    }
    @Published var scripted: AutoResult?
    /// Removes what the camera operator says (questions, cues). Applied live, without calling Claude again.
    @Published var cutCamera = UserDefaults.standard.object(forKey: "cutCamera") as? Bool ?? true {
        didSet { UserDefaults.standard.set(cutCamera, forKey: "cutCamera") }
    }
    @Published var showSettings = false
    /// Text the person was meant to say, pasted by the user. Saved per clip. With it, Claude removes what is not in it.
    @Published var script = ""
    @Published var scriptUsed: String?        // script the current AI result was built with
    var scriptChanged: Bool { (scripted ?? auto) != nil && script.trimmingCharacters(in: .whitespacesAndNewlines) != (scriptUsed ?? "") }

    private static let scriptsKey = "scripts"
    private func savedScript(for url: URL) -> String {
        (UserDefaults.standard.dictionary(forKey: Self.scriptsKey) as? [String: String])?[url.path] ?? ""
    }
    private func saveScript() {
        guard let file else { return }
        var all = UserDefaults.standard.dictionary(forKey: Self.scriptsKey) as? [String: String] ?? [:]
        let text = script.trimmingCharacters(in: .whitespacesAndNewlines)
        all[file.path] = text.isEmpty ? nil : text
        UserDefaults.standard.set(all, forKey: Self.scriptsKey)
    }

    /// Recomputed from the cached audio levels, so sliders react instantly.
    var plan: CutPlan? { profile.map { makePlan($0, settings) } }

    /// AI-chosen phrases + the silence settings, recomputed live (the AI is not called again).
    var scriptedPlan: CutPlan? {
        guard let scripted, let profile else { return nil }
        return silenceCutScripted(scripted.ids(cuttingCamera: cutCamera), scripted.phrases(cuttingCamera: cutCamera),
                                  profile, settings)
    }

    /// What gets dragged / imported: the silence cut, or the AI edit.
    var activePlan: CutPlan? {
        switch mode {
        case .auto: return auto?.plan
        case .silences: return scriptedAI ? (scriptedPlan ?? (busy ? nil : plan)) : plan
        }
    }

    /// Seconds removed by each step, for the option rows. nil while the step has no result.
    var removedBySilences: Double? { profile.flatMap { p in plan.map { p.duration - $0.keptSeconds } } }
    var removedByTakes: Double? {
        guard let scripted, let profile, let plan else { return nil }
        let both = silenceCutScripted(scripted.ids(cuttingCamera: false), scripted.phrases(cuttingCamera: false), profile, settings)
        return max(plan.keptSeconds - both.keptSeconds, 0)
    }
    var removedByCamera: Double? {
        guard let scripted, let profile else { return nil }
        let both = silenceCutScripted(scripted.ids(cuttingCamera: false), scripted.phrases(cuttingCamera: false), profile, settings)
        let cut = silenceCutScripted(scripted.ids(cuttingCamera: true), scripted.phrases(cuttingCamera: true), profile, settings)
        return max(both.keptSeconds - cut.keptSeconds, 0)
    }

    /// The AI result the preview shows.
    var shownResult: AutoResult? { mode == .auto ? auto : (scriptedAI ? scripted : nil) }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .audiovisualContent]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { load(url) }
    }

    // MARK: Folder access (sandbox)

    private static let bookmarksKey = "accessBookmarks"
    private var accessed: [URL] = []

    init() {
        restoreAccess()
        checkBridge()
    }

    func checkBridge() {
        Task { bridgeOK = await bridgeReady() }
    }

    /// Re-opens the folders the user already authorised (security-scoped bookmarks survive relaunches).
    private func restoreAccess() {
        for data in UserDefaults.standard.array(forKey: Self.bookmarksKey) as? [Data] ?? [] {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale),
               url.startAccessingSecurityScopedResource() {
                accessed.append(url)
            }
        }
    }

    /// The sandboxed extension can't read arbitrary paths (e.g. an external drive). Ask once for the folder or disk.
    private func grantAccess(near url: URL) -> Bool {
        let parts = url.pathComponents
        let suggested = parts.count > 2 && parts[1] == "Volumes"
            ? URL(fileURLWithPath: "/Volumes/" + parts[2]) : url.deletingLastPathComponent()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = suggested
        panel.prompt = "Autoriser"
        panel.message = "SilenceCut doit être autorisé à lire ce média. Choisissez le disque ou le dossier qui contient vos rushes (une seule fois)."
        guard panel.runModal() == .OK, let dir = panel.url else { return false }
        if let data = try? dir.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
            var all = UserDefaults.standard.array(forKey: Self.bookmarksKey) as? [Data] ?? []
            all.append(data)
            UserDefaults.standard.set(all, forKey: Self.bookmarksKey)
        }
        if dir.startAccessingSecurityScopedResource() { accessed.append(dir) }
        return true
    }

    func load(_ url: URL) {
        if !FileManager.default.isReadableFile(atPath: url.path) {
            trace("not readable, asking access for \(url.path)")
            guard grantAccess(near: url), FileManager.default.isReadableFile(atPath: url.path) else {
                status = "Accès refusé à \(url.lastPathComponent). Réessayez et autorisez le disque ou le dossier."
                return
            }
        }
        file = url
        script = savedScript(for: url)
        profile = nil
        phrases = nil
        auto = nil
        scripted = nil
        busy = true
        progress = 0
        status = "Analyse de l'audio…"
        Task {
            do {
                let p = try await analyze(url: url) { p in Task { @MainActor in self.progress = p } }
                profile = p
                targetSeconds = max(10, min(60, (p.duration / 2 / 5).rounded() * 5))
                status = ""
            } catch {
                trace("error \(error)")
                status = "Erreur : \(error.localizedDescription)"
            }
            busy = false
            // Silences are shown at once; the AI then removes the bad takes on its own.
            if profile != nil, scriptedAI { generate(scripted: mode == .silences) }
        }
    }

    /// Media path from an FCPXML snippet dragged out of Final Cut Pro.
    static func mediaURL(fromFCPXML data: Data) -> URL? {
        final class Finder: NSObject, XMLParserDelegate {
            var found: URL?
            func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                        qualifiedName: String?, attributes a: [String: String] = [:]) {
                guard found == nil, name == "media-rep" || name == "asset", let src = a["src"] else { return }
                if name == "media-rep", let kind = a["kind"], kind != "original-media" { return }
                found = URL(string: src) ?? URL(fileURLWithPath: src)
            }
        }
        let finder = Finder()
        let parser = XMLParser(data: data)
        parser.delegate = finder
        parser.parse()
        return finder.found
    }

    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        let types = provider.registeredTypeIdentifiers
        trace("drop types: \(types)")
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                var url: URL?
                if let d = item as? Data { url = URL(dataRepresentation: d, relativeTo: nil) }
                else if let u = item as? URL { url = u }
                DispatchQueue.main.async {
                    if let url { self.load(url) } else { self.status = "Dépôt illisible." }
                }
            }
            return true
        }
        // Final Cut drags FCPXML: try every type, keep the first that yields media.
        Task { @MainActor in
            for type in types {
                let data: Data? = await withCheckedContinuation { cont in
                    provider.loadDataRepresentation(forTypeIdentifier: type) { d, _ in cont.resume(returning: d) }
                }
                if let data { try? data.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("last-drop.txt")) }
                if let data, let url = Self.mediaURL(fromFCPXML: data) { self.load(url); return }
            }
            self.status = "Dépôt non reconnu. Types reçus : " + types.joined(separator: ", ")
        }
        return true
    }

    /// `scripted`: Silences tab with IA on -> duplicates and off-script removed. Otherwise the "Montage auto" tab.
    func generate(scripted isScripted: Bool) {
        guard let profile, let file else { return }
        busy = true
        progress = 0
        if isScripted { scripted = nil } else { auto = nil }
        let target: Double? = (isScripted || !useTarget) ? nil : targetSeconds
        let maxPause = settings.minDuration
        let model = self.model
        saveScript()
        let script = self.script.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                bridgeOK = await bridgeReady()
                guard bridgeOK == true else { throw AutoEditError.noBridge }
                var phrases = self.phrases
                if phrases == nil {
                    status = "Extraction de l'audio…"
                    let caf = FileManager.default.temporaryDirectory.appendingPathComponent("rush.caf")
                    try await extractAudio(from: file, to: caf) { p in Task { @MainActor in self.progress = p * 0.15 } }
                    status = "Transcription (sur ce Mac)…"
                    phrases = try await transcribe(audio: caf, duration: profile.duration) { p in
                        Task { @MainActor in self.progress = 0.15 + p * 0.7 }
                    }
                    status = "Analyse des voix…"
                    phrases = try measureVoices(phrases!, audio: caf)
                    self.phrases = phrases
                }
                status = isScripted ? (script.isEmpty ? "Claude repère les doublons…" : "Claude compare au script…")
                    : "Claude construit le montage…"
                progress = 0.9
                let result = try await buildAutoEdit(phrases: phrases!, profile: profile, target: target,
                                                     script: script.isEmpty ? nil : script, model: model, maxPause: maxPause)
                if isScripted { scripted = result } else { auto = result; autoTarget = target }
                scriptUsed = script
                progress = 1
                status = ""
            } catch {
                trace("auto error \(error)")
                status = "Erreur : \(error.localizedDescription)"
            }
            busy = false
        }
    }

    func importIntoFinalCut() {
        guard let profile, let plan = activePlan else { return }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(profile.name + " - SilenceCut.fcpxml")
        do {
            try projectXML(profile, plan).write(to: out, atomically: true, encoding: .utf8)
            guard let fcp = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.FinalCut") else { return }
            NSWorkspace.shared.open([out], withApplicationAt: fcp, configuration: NSWorkspace.OpenConfiguration())
            status = "Import lancé dans Final Cut Pro."
        } catch {
            status = "Erreur : \(error.localizedDescription)"
        }
    }
}

private func silenceCutScripted(_ ids: [Int], _ phrases: [Phrase], _ profile: AudioProfile, _ s: SilenceSettings) -> CutPlan {
    scriptedPlan(ids: ids, phrases: phrases, profile: profile, settings: s)
}

func clock(_ seconds: Double) -> String {
    let s = Int(seconds)
    return String(format: "%d:%02d.%d", s / 60, s % 60, Int((seconds - Double(s)) * 10))
}

/// Whole clip as a bar: blue = kept, red = removed (silences and bad takes).
struct CutStrip: View {
    let profile: AudioProfile
    let plan: CutPlan

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.red))
            let total = Double(profile.totalFrames)
            for seg in plan.segments where !seg.silent {
                let x = Double(seg.start) / total * size.width
                let w = max(Double(seg.end - seg.start) / total * size.width, 1)
                ctx.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)), with: .color(.accentColor))
            }
        }
        .frame(height: 28)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}

/// Source of the drag into Final Cut's timeline: puts FCPXML on the pasteboard under Final Cut's own types.
struct DragSource: NSViewRepresentable {
    let title: String
    let xml: () -> String

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) { view.title = title; view.xml = xml }

    final class DragView: NSView, NSDraggingSource {
        var title = ""
        var xml: () -> String = { "" }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

        override func mouseDragged(with event: NSEvent) {
            let text = xml()
            let data = Data(text.utf8)
            let item = NSPasteboardItem()
            for v in ["com.apple.finalcutpro.xml.v1-14", "com.apple.finalcutpro.xml.v1-13", "com.apple.finalcutpro.xml.v1-12",
                      "com.apple.finalcutpro.xml.v1-11", "com.apple.finalcutpro.xml.v1-10", "com.apple.finalcutpro.xml"] {
                item.setData(data, forType: NSPasteboard.PasteboardType(v))
            }
            item.setString(text, forType: .string)
            trace("drag out \(data.count) bytes")

            let label = NSAttributedString(string: "  \(title)  ", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white])
            let size = NSSize(width: label.size().width + 8, height: 24)
            let image = NSImage(size: size, flipped: false) { rect in
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
                label.draw(at: NSPoint(x: 4, y: 4))
                return true
            }
            let dragItem = NSDraggingItem(pasteboardWriter: item)
            let origin = convert(event.locationInWindow, from: nil)
            dragItem.setDraggingFrame(NSRect(x: origin.x - size.width / 2, y: origin.y - size.height / 2,
                                             width: size.width, height: size.height), contents: image)
            beginDraggingSession(with: [dragItem], event: event, source: self)
        }
    }
}

/// Root view: header, then the clip, the cuts to make, the result and the export, in reading order.
struct PanelView: View {
    @ObservedObject var model: PanelModel
    @State private var targeted = false
    @State private var showDetail = false
    @State private var showSilenceSettings = false
    @State private var showScript = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                clipSection
                if let profile = model.profile {
                    cutsSection(profile)
                    resultSection(profile)
                    exportSection(profile)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 320, minHeight: 460)
        .onDrop(of: [.item], isTargeted: $targeted) { model.handleDrop($0) }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(nsImage: Logo.image(size: 26, tile: true)).resizable().frame(width: 26, height: 26)
            Text("SilenceCut").font(.headline)
            Spacer()
            Button { model.showSettings.toggle() } label: {
                Image(systemName: model.bridgeOK == false ? "exclamationmark.triangle" : "gearshape")
                    .foregroundStyle(model.bridgeOK == false ? .orange : .secondary)
            }
            .buttonStyle(.borderless)
            .help("Réglages")
            .popover(isPresented: $model.showSettings, arrowEdge: .bottom) { SettingsView(model: model) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 2)
    }

    // MARK: Clip

    @ViewBuilder private var clipSection: some View {
        Section {
            if let file = model.file {
                HStack {
                    Image(systemName: "film").foregroundStyle(.secondary)
                    Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Changer") { model.choose() }.buttonStyle(.link)
                }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.down.doc").font(.title2)
                    Text("Glissez un clip ici")
                    Button("ou choisir un fichier") { model.choose() }.buttonStyle(.link)
                }
                .frame(maxWidth: .infinity, minHeight: 90)
                .foregroundStyle(targeted ? Color.accentColor : .secondary)
                .background(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5]))
                    .foregroundStyle(targeted ? Color.accentColor : .secondary.opacity(0.5)))
            }
            if model.busy {
                ProgressView(value: model.progress) { Text(model.status).font(.caption).foregroundStyle(.secondary) }
            } else if !model.status.isEmpty {
                Text(model.status).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Cuts

    private func seconds(_ s: Double?) -> String { s.map { String(format: "−%.0f s", $0) } ?? "" }

    private func row(_ title: String, _ removed: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(removed).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func cutsSection(_ profile: AudioProfile) -> some View {
        Section("Coupes") {
            row("Silences", seconds(model.removedBySilences))
            Toggle(isOn: $model.scriptedAI) {
                row("Doublons et hors-script", model.mode == .silences ? seconds(model.removedByTakes) : "")
            }
            if model.scriptedAI {
                DisclosureGroup(isExpanded: $showScript) {
                    TextEditor(text: $model.script)
                        .font(.callout)
                        .frame(minHeight: 110)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                    if model.scriptChanged, !model.busy {
                        Button("Refaire avec ce script") { model.generate(scripted: model.mode == .silences) }
                    }
                } label: {
                    HStack {
                        Text("Script")
                        Spacer()
                        Text(model.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "à coller" : "collé")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Toggle(isOn: $model.cutCamera) {
                row("Caméraman", model.mode == .silences && model.cutCamera ? seconds(model.removedByCamera) : "")
            }
            .disabled(!model.scriptedAI)
            Toggle("Durée cible", isOn: $model.useTarget).disabled(!model.scriptedAI)
            if model.mode == .auto {
                LabeledContent(clock(model.targetSeconds)) {
                    Slider(value: $model.targetSeconds, in: 10 ... max(30, profile.duration), step: 5)
                }
                if model.auto != nil, model.autoTarget != model.targetSeconds, !model.busy {
                    Button("Refaire le montage à \(clock(model.targetSeconds))") { model.generate(scripted: false) }
                }
            }
            DisclosureGroup("Réglages des silences", isExpanded: $showSilenceSettings) {
                LabeledContent("Seuil") {
                    Slider(value: $model.settings.thresholdDB, in: -70 ... -10, step: 1)
                    Text("\(Int(model.settings.thresholdDB)) dB").monospacedDigit().frame(width: 48, alignment: .trailing)
                }
                LabeledContent("Silence min.") {
                    Slider(value: $model.settings.minDuration, in: 0.1 ... 3, step: 0.05)
                    Text(String(format: "%.2f s", model.settings.minDuration)).monospacedDigit().frame(width: 48, alignment: .trailing)
                }
                LabeledContent("Marge") {
                    Slider(value: $model.settings.padding, in: 0 ... 0.5, step: 0.01)
                    Text(String(format: "%.2f s", model.settings.padding)).monospacedDigit().frame(width: 48, alignment: .trailing)
                }
            }
        }
    }

    // MARK: Result

    @ViewBuilder private func resultSection(_ profile: AudioProfile) -> some View {
        if let plan = model.activePlan {
            Section("Résultat") {
                CutStrip(profile: profile, plan: plan)
                HStack(alignment: .firstTextBaseline) {
                    Text("\(clock(profile.duration)) → \(clock(plan.keptSeconds))").font(.title3.monospacedDigit())
                    Spacer()
                    Text("\(plan.segments.filter { !$0.silent }.count) clips").foregroundStyle(.secondary)
                }
                if let r = model.shownResult {
                    DisclosureGroup("Ce qui est retiré", isExpanded: $showDetail) { removedList(r) }
                    Button("Relancer Claude") { model.generate(scripted: model.mode == .silences) }
                        .buttonStyle(.link).disabled(model.busy)
                }
            }
        }
    }

    @ViewBuilder private func removedList(_ r: AutoResult) -> some View {
        let cut = model.mode == .auto || model.cutCamera
        let takes = r.phrases.filter { !r.ids.contains($0.id) && !r.camera.contains($0.id) }
        let camera = r.phrases.filter { r.camera.contains($0.id) || !$0.cameraWords.isEmpty }
        if takes.isEmpty && (camera.isEmpty || !cut) {
            Text("Rien d'autre que les silences.").font(.caption).foregroundStyle(.secondary)
        }
        ForEach(takes, id: \.id) { p in removedLine(p.text, p.start, tag: r.offScript.contains(p.id) ? "Hors script" : "Doublon") }
        if cut {
            ForEach(camera, id: \.id) { p in
                let words = r.camera.contains(p.id) ? p.text
                    : p.cameraWords.sorted().filter { $0 < p.words.count }.map { p.words[$0].text }.joined(separator: " ")
                removedLine(words, p.start, tag: "Caméra")
            }
        }
    }

    private func removedLine(_ text: String, _ start: Double, tag: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(clock(start)).monospacedDigit().foregroundStyle(.tertiary)
            Text(text).strikethrough().lineLimit(2)
            Spacer(minLength: 4)
            Text(tag).foregroundStyle(.tertiary)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    // MARK: Export

    @ViewBuilder private func exportSection(_ profile: AudioProfile) -> some View {
        if let active = model.activePlan {
            Section {
                Label("Glisser dans la timeline", systemImage: "arrow.down.to.line")
                    .font(.body.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.22)))
                    .overlay(DragSource(title: "\(profile.name) · \(active.segments.filter { !$0.silent }.count) clips") {
                        model.activePlan.map { clipsXML(profile, $0) } ?? ""
                    })
                HStack {
                    Label("En un seul bloc", systemImage: "square.stack.3d.up")
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15)))
                        .overlay(DragSource(title: "\(profile.name) · bloc") {
                            model.activePlan.map { compoundXML(profile, $0) } ?? ""
                        })
                        .help("Glisser comme un seul clip composé")
                    Spacer()
                    Button("Nouveau projet") { model.importIntoFinalCut() }.buttonStyle(.link).font(.caption)
                }
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Réglages").font(.headline)
            switch model.bridgeOK {
            case true?: Label("Claude connecté (abonnement)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case false?:
                Label("Relais Claude injoignable", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("Lancez Extension/install.sh une fois, puis vérifiez que la commande claude marche dans le Terminal.")
            case nil: ProgressView().controlSize(.small)
            }
            Button("Revérifier") { model.checkBridge() }
            Picker("Modèle", selection: $model.model) {
                Text("Sonnet").tag("sonnet")
                Text("Opus").tag("opus")
            }
            Text("La transcription reste sur ce Mac. Seul le texte du rush part à Claude, via la commande claude.")
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .padding(14)
        .frame(width: 290)
    }
}

@objc(SilenceCutViewController)
final class SilenceCutViewController: NSViewController {
    override func loadView() {
        view = NSHostingView(rootView: PanelView(model: MainActor.assumeIsolated { PanelModel() }))
    }
}
