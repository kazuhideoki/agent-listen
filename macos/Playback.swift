import AVFoundation
import SwiftUI

struct CommandFailure: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

struct LibraryCLI: Sendable {
  let url: URL

  func read(_ args: [String], query: String? = nil) async throws -> Data {
    try await run(
      ["viewer"] + args, request: query.map { try JSONEncoder().encode($0) }, control: false)
  }

  func command(_ args: [String], input: Data? = nil) async throws -> Any {
    let data = try await run(args, request: input, control: true)
    return try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
  }

  private func run(_ args: [String], request: Data?, control: Bool) async throws -> Data {
    try Task.checkCancellation()
    let process = Process()
    process.executableURL = url
    process.arguments = args
    let pipe = Pipe()
    process.standardOutput = pipe
    if control {
      process.standardError = pipe
    } else {
      process.standardError = FileHandle.nullDevice
    }
    let input = Pipe()
    process.standardInput = input
    try process.run()
    // Install cancellation after launch so even cancellation during run() sees a live child.
    // Drain stdout before waiting, outside Swift's cooperative thread pool.
    let data: Data = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          let writer = input.fileHandleForWriting
          let result = Result<Data, Error> {
            if let request {
              _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
              try writer.write(contentsOf: request)
            }
            try writer.close()
            return try pipe.fileHandleForReading.readToEnd() ?? Data()
          }
          if case .failure = result, process.isRunning { process.terminate() }
          process.waitUntilExit()
          continuation.resume(with: result)
        }
      }
    } onCancel: {
      if process.isRunning { process.terminate() }
    }
    try Task.checkCancellation()
    guard process.terminationStatus == 0 else {
      if control, let error = (try? JSONSerialization.jsonObject(with: data)) as? Object,
        let message = error["error"] as? String
      {
        if message == "Operation cancelled" { throw CancellationError() }
        throw CommandFailure(message: message)
      }
      throw CocoaError(.fileReadUnknown)
    }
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
  @Published private(set) var sampling: String?
  @Published private(set) var samplePaused = false
  @Published var failed = false
  @Published var failedSample: String?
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
    failedSample = nil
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
    toggleRecording()
  }

  // A saved-audio button shows Play whenever a preview owns the audio device.
  // One press should start the recording even if both players were paused.
  var recordingActive: Bool { playing && sampling == nil }
  func toggleRecording() {
    guard recording != nil else { return }
    let startRecording = !recordingActive
    stopSample(resumeMeeting: false)
    playing = startRecording
    if !playing { current?.pause() } else if current == nil { seek(position) } else { resume() }
  }

  private func resume() {
    guard playing, sampling == nil, let current else { return }
    current.rate = speed
    failed = !current.play()
    if failed {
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

  var samplePosition: Double { sample?.currentTime ?? 0 }
  var sampleDuration: Double { sample?.duration ?? 0 }

  func seekSample(_ seconds: Double) {
    if let sample { sample.currentTime = min(max(0, seconds), sample.duration) }
  }

  // A paused preview keeps ownership of the player and its exact position.
  // This also records a pause requested before the asynchronous read completes.
  func togglePreview() {
    guard let id = sampling else { return }
    samplePaused.toggle()
    guard let sample else { return }
    if samplePaused {
      sample.pause()
    } else if !sample.play() {
      failedSample = id
      stopSample()
    }
  }

  func preview(_ id: String, request: [String]? = nil) {
    if sampling == id && request == nil {
      stopSample()
      return
    }
    stopSample(resumeMeeting: false)
    current?.pause()
    sampling = id
    failedSample = nil
    audition = Task {
      do {
        let data = try await cli.read(request ?? ["speaker", "--", id])
        try Task.checkCancellation()
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        sample = player
        if !samplePaused && !player.play() { throw CocoaError(.fileReadUnknown) }
      } catch {
        if !Task.isCancelled {
          failedSample = id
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
    samplePaused = false
    if resumeMeeting { resume() }
  }

  nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    Task { @MainActor in
      if player === sample {
        if !flag { failedSample = sampling }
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
