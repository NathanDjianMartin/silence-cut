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
    /// Model alias passed to `claude --model` (the subscription's quota is used, no API key), always at medium effort.
    let model = "opus"
    @Published var bridgeOK: Bool?            // nil = not checked yet
    @Published var phrases: [Phrase]?
    @Published var auto: AutoResult?          // "Montage auto" tab
    /// "Durée cible": Claude picks and reorders phrases to reach a length (Montage auto). Needs the AI.
    @Published var useTarget = false {
        didSet {
            overrides = [:]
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
    /// Choices made by hand in the phrase list: phrase id -> kept. They win over Claude's choice until Claude runs again.
    @Published var overrides: [Int: Bool] = [:]

    /// Claude's result with the hand-made choices applied. Keeping a phrase by hand also keeps the camera operator's words in it.
    func applied(_ r: AutoResult) -> AutoResult {
        guard !overrides.isEmpty else { return r }
        var out = r
        var ids = r.ids
        for (id, keep) in overrides.sorted(by: { $0.key < $1.key }) where id < r.phrases.count {
            if keep {
                out.camera.remove(id)
                out.offScript.remove(id)
                out.phrases[id].cameraWords = []
                if !ids.contains(id) { ids.insert(id, at: ids.lastIndex(where: { $0 < id }).map { $0 + 1 } ?? 0) }
            } else {
                ids.removeAll { $0 == id }
            }
        }
        out.ids = ids
        return out
    }

    /// Flips a phrase between kept and removed.
    func toggle(_ id: Int, keep: Bool) {
        guard let r = shownResult else { return }
        overrides[id] = keep
        // Back to Claude's own choice: no need to remember it.
        let claudeKeeps = r.ids(cuttingCamera: mode == .auto || cutCamera).contains(id) && r.phrases[id].cameraWords.isEmpty
        if keep == claudeKeeps { overrides[id] = nil }
    }

    /// Recomputed from the cached audio levels, so sliders react instantly.
    var plan: CutPlan? { profile.map { makePlan($0, settings) } }

    /// AI-chosen phrases + the silence settings, recomputed live (the AI is not called again).
    var scriptedPlan: CutPlan? {
        guard let scripted = scripted.map(applied), let profile else { return nil }
        return silenceCutScripted(scripted.ids(cuttingCamera: cutCamera), scripted.phrases(cuttingCamera: cutCamera),
                                  profile, settings)
    }

    /// What gets dragged / imported: the silence cut, or the AI edit.
    var activePlan: CutPlan? {
        switch mode {
        case .auto:
            guard let auto, let profile else { return nil }
            if overrides.isEmpty { return auto.plan }
            let r = applied(auto)
            return autoPlan(ids: r.ids(cuttingCamera: true), phrases: r.phrases(cuttingCamera: true), profile: profile,
                            maxPause: settings.minDuration)
        case .silences: return scriptedAI ? (scriptedPlan ?? (busy ? nil : plan)) : plan
        }
    }

    /// Seconds removed by each step, for the option rows. nil while the step has no result.
    var removedBySilences: Double? { profile.flatMap { p in plan.map { p.duration - $0.keptSeconds } } }
    var removedByTakes: Double? {
        guard let scripted = scripted.map(applied), let profile, let plan else { return nil }
        let both = silenceCutScripted(scripted.ids(cuttingCamera: false), scripted.phrases(cuttingCamera: false), profile, settings)
        return max(plan.keptSeconds - both.keptSeconds, 0)
    }
    var removedByCamera: Double? {
        guard let scripted = scripted.map(applied), let profile else { return nil }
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
        overrides = [:]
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
        overrides = [:]
        let target: Double? = (isScripted || !useTarget) ? nil : targetSeconds
        let maxPause = settings.minDuration
        let model = self.model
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
                status = isScripted ? "Claude repère les doublons et le hors-script…" : "Claude construit le montage…"
                progress = 0.9
                let result = try await buildAutoEdit(phrases: phrases!, profile: profile, target: target,
                                                     model: model, maxPause: maxPause)
                if isScripted { scripted = result } else { auto = result; autoTarget = target }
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
    @StateObject private var projet = ProjetModel()
    @AppStorage("panelScope") private var scope = PanelScope.clip
    @State private var targeted = false
    @State private var showSilenceSettings = false
    @State private var filter = Filter.removed

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                if scope == .projet {
                    ProjetView(model: projet)
                } else {
                    clipSection
                    if let profile = model.profile {
                        cutsSection(profile)
                        resultSection(profile)
                        exportSection(profile)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 320, minHeight: 460)
        .onDrop(of: [.item], isTargeted: $targeted) { scope == .clip && model.handleDrop($0) }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Picker("Mode", selection: $scope) {
                ForEach(PanelScope.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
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
        .padding(.top, 34)      // le panneau de Final Cut dessine sous sa barre de titre (≈ 28 pt)
        .padding(.bottom, 4)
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
                HStack(alignment: .firstTextBaseline) {
                    Text("\(clock(profile.duration)) → \(clock(plan.keptSeconds))").font(.title3.monospacedDigit())
                    Spacer()
                    Text("\(plan.segments.filter { !$0.silent }.count) clips").foregroundStyle(.secondary)
                }
            }
            if let r = model.shownResult {
                Section("Phrases") {
                    phraseList(model.applied(r), claude: r)
                    HStack {
                        Button("Relancer Claude") { model.generate(scripted: model.mode == .silences) }
                            .disabled(model.busy)
                        Spacer()
                        if !model.overrides.isEmpty {
                            Button("Annuler mes choix") { model.overrides = [:] }
                        }
                    }
                    .buttonStyle(.link)
                }
            }
        }
    }

    enum Filter: String, CaseIterable { case removed = "Retirées", kept = "Gardées", doubts = "Doutes" }

    private struct Line: Identifiable {
        let id: String
        let phrase: Int
        let start: Double
        let text: String
        let tag: String
        let removed: Bool
        let doubt: String?
        let edited: Bool
    }

    /// Every phrase once, in the order of the rush. A kept phrase with the camera operator's words cut also gets a removed
    /// line for those words.
    private func lines(_ r: AutoResult) -> [Line] {
        let cut = model.mode == .auto || model.cutCamera
        let kept = Set(r.ids(cuttingCamera: cut))
        var out: [Line] = []
        for p in r.phrases {
            let doubt = r.doubts[p.id], edited = model.overrides[p.id] != nil
            if kept.contains(p.id) {
                out.append(Line(id: "\(p.id)", phrase: p.id, start: p.start, text: p.text, tag: edited ? "Remise" : "",
                                removed: false, doubt: doubt, edited: edited))
                if cut, !p.cameraWords.isEmpty {
                    let words = p.cameraWords.sorted().filter { $0 < p.words.count }.map { p.words[$0].text }.joined(separator: " ")
                    out.append(Line(id: "\(p.id)-w", phrase: p.id, start: p.start, text: words, tag: "Caméraman",
                                    removed: true, doubt: nil, edited: false))
                }
            } else {
                let tag = edited ? "Retirée" : r.camera.contains(p.id) ? "Caméraman" : r.offScript.contains(p.id) ? "Hors script" : "Doublon"
                out.append(Line(id: "\(p.id)", phrase: p.id, start: p.start, text: p.text, tag: tag,
                                removed: true, doubt: doubt, edited: edited))
            }
        }
        return out
    }

    @ViewBuilder private func phraseList(_ r: AutoResult, claude: AutoResult) -> some View {
        let all = lines(r)
        let removed = all.filter(\.removed), kept = all.filter { !$0.removed }, doubts = all.filter { $0.doubt != nil }
        Picker("", selection: $filter) {
            Text("Retirées \(removed.count)").tag(Filter.removed)
            Text("Gardées \(kept.count)").tag(Filter.kept)
            Text("Doutes \(doubts.count)").tag(Filter.doubts)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        if !doubts.isEmpty, filter != .doubts {
            Button { filter = .doubts } label: {
                Label(doubts.count == 1 ? "Claude a un doute sur 1 phrase" : "Claude a un doute sur \(doubts.count) phrases",
                      systemImage: "exclamationmark.triangle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.orange)
        }
        let shown = filter == .removed ? removed : filter == .kept ? kept : doubts
        if shown.isEmpty {
            Text(filter == .removed ? "Aucune phrase retirée." : filter == .kept ? "Aucune phrase gardée." : "Aucun doute.")
                .foregroundStyle(.secondary)
        }
        ForEach(shown) { line in phraseRow(line) }
    }

    private func phraseRow(_ line: Line) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(clock(line.start)).monospacedDigit().foregroundStyle(.tertiary)
            VStack(alignment: .leading, spacing: 3) {
                Text(line.text).strikethrough(line.removed).lineLimit(3)
                    .foregroundStyle(line.removed ? .secondary : .primary)
                if let doubt = line.doubt {
                    Label(doubt, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 4)
            if !line.tag.isEmpty {
                Text(line.tag).foregroundStyle(line.edited ? Color.accentColor : Color.secondary.opacity(0.7))
            }
            Button { model.toggle(line.phrase, keep: line.removed) } label: {
                Image(systemName: line.removed ? "plus.circle" : "minus.circle")
                    .font(.body)
                    .foregroundStyle(line.removed ? Color.accentColor : .secondary)
            }
            .buttonStyle(.borderless)
            .help(line.removed ? "Garder cette phrase" : "Retirer cette phrase")
        }
        .font(.caption)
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
