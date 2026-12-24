import AVFoundation
import SwiftUI

struct LibraryCLI: Sendable {
  let url: URL

  func read(_ args: [String], query: String? = nil) async throws -> Data {
    try Task.checkCancellation()
    let process = Process()
    process.executableURL = url
    process.arguments = ["viewer"] + args
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    let input = Pipe()
    process.standardInput = input
    try process.run()
    if let query { try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(query)) }
    try input.fileHandleForWriting.close()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try Task.checkCancellation()
    guard process.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
    return data
  }

  func decode<T: Decodable>(_ args: [String], query: String? = nil) async throws -> T {
    try JSONDecoder().decode(T.self, from: await read(args, query: query))
  }
}

@MainActor
final class Playback: NSObject, ObservableObject, AVAudioPlayerDelegate {
  let cli: LibraryCLI
  @Published var recording: Recording?
  @Published var title = ""
  @Published var position = 0.0
  @Published var playing = false
  @Published var sampling: String?
  @Published var failed = false
  @Published var speed: Float = 1 {
    didSet { current?.rate = speed }
  }
  private var current: AVAudioPlayer?
  private var next: AVAudioPlayer?
  private var sample: AVAudioPlayer?
  private var start = 0
  private var loading: Task<Void, Never>?
  private var audition: Task<Void, Never>?
  private let window = 120_000

  init(cli: LibraryCLI) { self.cli = cli }

  func close() {
    playing = false
    stopSample()
    loading?.cancel()
    current?.stop()
    current = nil
    next = nil
    recording = nil
    failed = false
  }

  func play(_ item: Recording, title: String, at offset: Double = 0) {
    self.title = title
    if recording?.id != item.id {
      current?.stop()
      current = nil
    }
    recording = item
    playing = true
    seek(offset)
  }

  func tick() {
    if let current, current.isPlaying { position = Double(start) / 1000 + current.currentTime }
  }

  func toggle() {
    if sampling != nil {
      stopSample()
      return
    }
    guard recording != nil else { return }
    playing.toggle()
    if !playing { current?.pause() } else if current == nil { seek(position) } else { resume() }
  }

  private func resume() {
    guard playing, sampling == nil, let current else { return }
    current.rate = speed
    if !current.play() {
      failed = true
      playing = false
    }
  }

  func seek(_ offset: Double) {
    guard let recording else { return }
    stopSample(resumeMeeting: false)
    failed = false
    position = min(max(0, offset), recording.duration)
    let ms = Int((position * 1000).rounded())
    if let current, ms >= start, ms < start + Int((current.duration * 1000).rounded()) {
      current.currentTime = position - Double(start) / 1000
      resume()
      return
    }
    current?.stop()
    current = nil
    next = nil
    loading?.cancel()
    if ms >= recording.end_ms - recording.start_ms {
      playing = false
      position = 0
      return
    }
    start = ms
    load(recording, ms)
  }

  // Keep only the current window and one prepared successor.
  private func load(_ item: Recording, _ offset: Int) {
    let from = item.start_ms + offset
    guard from < item.end_ms else { return }
    loading = Task {
      do {
        let data = try await cli.read([
          "play", item.id, String(from), String(min(item.end_ms, from + window)),
        ])
        try Task.checkCancellation()
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        player.enableRate = true
        player.prepareToPlay()
        if start == offset {
          current = player
          resume()
          load(item, offset + window)
        } else {
          next = player
        }
      } catch {
        if !Task.isCancelled && start == offset {
          failed = true
          playing = false
        }
      }
    }
  }

  func preview(_ id: String) {
    if sampling == id {
      stopSample()
      return
    }
    stopSample(resumeMeeting: false)
    current?.pause()
    sampling = id
    failed = false
    audition = Task {
      do {
        let data = try await cli.read(["speaker", "--", id])
        try Task.checkCancellation()
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        sample = player
        if !player.play() { throw CocoaError(.fileReadUnknown) }
      } catch {
        if !Task.isCancelled {
          failed = true
          stopSample()
        }
      }
    }
  }

  func stopSample(resumeMeeting: Bool = true) {
    guard sampling != nil else { return }
    audition?.cancel()
    sample?.stop()
    sample = nil
    sampling = nil
    if resumeMeeting { resume() }
  }

  nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    Task { @MainActor in
      if player === sample {
        stopSample()
        return
      }
      guard player === current, let recording else { return }
      current = nil
      if !flag {
        playing = false
        failed = true
        return
      }
      start += window
      if recording.start_ms + start >= recording.end_ms {
        playing = false
        position = 0
        return
      }
      position = Double(start) / 1000
      if let next {
        current = next
        self.next = nil
        resume()
        load(recording, start + window)
      } else {
        loading?.cancel()
        load(recording, start)
      }
    }
  }
}
