import Foundation
import Vision
import ImageIO
// ocr <image> <accurate|fast> <cpu|auto> [revision]: text lines as JSON, boxes in 0..1, origin top-left.
// A separate process on purpose: when Vision hangs, the caller kills it and tries the next engine (steps.py).
// Languages: IPHONE_HID_LANGS, comma separated, default en-US.
let a = CommandLine.arguments
guard a.count > 3, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: a[1]) as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { print("[]"); exit(1) }
let req = VNRecognizeTextRequest()
if a.count > 4, let r = Int(a[4]) { req.revision = r }
req.recognitionLevel = a[2] == "fast" ? .fast : .accurate
req.usesLanguageCorrection = false
let have = try req.supportedRecognitionLanguages()
let want = (ProcessInfo.processInfo.environment["IPHONE_HID_LANGS"] ?? "en-US").split(separator: ",").map(String.init)
let langs = want.filter(have.contains)
req.recognitionLanguages = langs.isEmpty ? ["en-US"] : langs
if a[3] == "cpu" {
  for (stage, devs) in try req.supportedComputeStageDevices {
    if let cpu = devs.first(where: { if case .cpu = $0 { return true } else { return false } }) { req.setComputeDevice(cpu, for: stage) }
  }
}
do { try VNImageRequestHandler(cgImage: img, options: [:]).perform([req]) } catch {
  FileHandle.standardError.write("ERR \(error)\n".data(using: .utf8)!); exit(3)
}
var out: [[String: Any]] = []
for o in req.results ?? [] {
  guard let t = o.topCandidates(1).first else { continue }
  let b = o.boundingBox
  out.append(["text": t.string, "x": b.minX, "y": 1 - b.maxY, "w": b.width, "h": b.height])
}
print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
