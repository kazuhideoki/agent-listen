import Foundation
import AVFoundation
import Speech

struct Segment: Encodable {
    let start_ms: Int
    let end_ms: Int
    let text: String
}

@main struct SpeechWorker {
    static func main() async {
        guard CommandLine.arguments.count == 3 else { exit(2) }
        let parent = getppid()
        let monitor = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if getppid() != parent { exit(1) }
            }
        }
        defer { monitor.cancel() }
        do {
            let language = CommandLine.arguments[1]
            guard SpeechTranscriber.isAvailable,
                  let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language))
            else { exit(3) }
            let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[2]))
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let consumer = Task { () throws -> [Segment] in
                var segments: [Segment] = []
                for try await result in transcriber.results {
                    let start = result.range.start.seconds
                    let end = start + result.range.duration.seconds
                    guard start.isFinite, end.isFinite, start >= 0, end >= start else { continue }
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        segments.append(Segment(start_ms: Int((start * 1000).rounded()), end_ms: Int((end * 1000).rounded()), text: text))
                    }
                }
                return segments
            }
            _ = try await analyzer.analyzeSequence(from: file)
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            let segments = try await consumer.value
            FileHandle.standardOutput.write(try JSONEncoder().encode(segments))
        } catch {
            exit(1)
        }
    }
}
