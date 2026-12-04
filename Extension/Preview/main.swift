import Cocoa
import SwiftUI

// Opens the panel in a plain window (no Final Cut) and saves a PNG once the AI has answered.
// Usage: preview <rush> <out.png> [width]
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let model = MainActor.assumeIsolated { PanelModel() }
let width = CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[3])! : 360
let host = MainActor.assumeIsolated { NSHostingView(rootView: PanelView(model: model)) }
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
window.contentView = host
window.orderFront(nil)
MainActor.assumeIsolated { model.load(URL(fileURLWithPath: CommandLine.arguments[1])) }

func snap() {
    let v = window.contentView!
    let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
    v.cacheDisplay(in: v.bounds, to: rep)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
}
var waited = 0.0
Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { t in
    waited += 0.5
    MainActor.assumeIsolated {
        if (!model.busy && model.scripted != nil) || waited > 240 {
            // PREVIEW_TOGGLE="3,5": flips those phrases by hand before the snapshot, to check the edited state.
            for id in (ProcessInfo.processInfo.environment["PREVIEW_TOGGLE"] ?? "").split(separator: ",").compactMap({ Int($0) }) {
                if let r = model.scripted { model.toggle(id, keep: !r.ids.contains(id)) }
            }
            window.displayIfNeeded()
            snap()
            if let r = model.scripted {
                for p in r.phrases where !r.ids.contains(p.id) || r.camera.contains(p.id) || !p.cameraWords.isEmpty {
                    print(r.camera.contains(p.id) || !p.cameraWords.isEmpty ? "caméra" : "prise ", clock(p.start), p.text)
                }
            }
            exit(0)
        }
    }
}
app.run()
