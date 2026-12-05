// Run with a cropped usage card PNG and its expected account address and plan.
import Foundation
import Vision

guard CommandLine.arguments.count == 4 else {
    exit(2)
}
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.usesLanguageCorrection = false
try VNImageRequestHandler(url: url).perform([request])
let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
let text = lines.joined().filter { !$0.isWhitespace }
let address = CommandLine.arguments[2]
let plan = CommandLine.arguments[3]
print(lines.joined(separator: " | "))
exit(text.contains(address) && lines.contains { $0.contains(plan) } ? 0 : 1)
