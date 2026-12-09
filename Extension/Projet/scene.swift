// SilenceCut : étiquettes de scène Apple Vision, pour choisir la LUT de style intérieur ou extérieur des plans Lumix.
//   scene <image> [<image> ...]  -> JSON : par image, {étiquette: confiance} au-dessus de 0,05
// Compilé une fois par montage_projet.py (swiftc -O) dans ~/Library/Application Support/SilenceCut/bin.
import Foundation
import Vision
import ImageIO

var out: [[String: Double]] = []
for p in CommandLine.arguments.dropFirst() {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { out.append([:]); continue }
    let req = VNClassifyImageRequest()
    try? VNImageRequestHandler(cgImage: img, options: [:]).perform([req])
    var d: [String: Double] = [:]
    for o in req.results ?? [] where o.confidence > 0.05 { d[o.identifier] = Double(o.confidence) }
    out.append(d)
}
FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: out))
