import Foundation

@main
struct ViewerChecks {
  static func main() async throws {
    // Stand in for the bundled CLI. The test never opens the real library.
    if CommandLine.arguments.dropFirst().first == "viewer" {
      if CommandLine.arguments.last == "slow" {
        try await Task.sleep(for: .seconds(10))
      } else {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        FileHandle.standardOutput.write(input)
      }
      return
    }

    let item = Recording(
      snapshot_id: "test", start_ms: 500, end_ms: 4100, sources: [], complete: true,
      archived_range: ["2026-12-23T23:59:58.500+09:00", "2026-12-24T00:00:02.100+09:00"], gaps: [])
    let body = """
      23:59:57 23:59:58 23:59:59-00:00:00 00:00:02 00:00:03
      listened_at: 2026-12-25T00:00:01Z
      2026-12-26 00:00:01 00:00:01+09:00
      """
    let linked = item.linkedText(body)
    let offsets = linked.runs.compactMap { $0.link }.compactMap { Double($0.lastPathComponent) }
    precondition(offsets == [0, 0.5, 1.5, 3.5])
    precondition(String(linked.characters) == body)
    let afternoon = Calendar.current.date(bySettingHour: 15, minute: 3, second: 21, of: Date())!
    precondition(clockText(Int(afternoon.timeIntervalSince1970) * 1000) == "15:03:21")

    let cli = LibraryCLI(url: URL(fileURLWithPath: CommandLine.arguments[0]))
    let query = String(repeating: "検索 ", count: 20000)
    let echo: String = try await cli.decode(["echo"], query: query)
    precondition(echo == query)
    let before = ContinuousClock.now
    let task = Task { try await cli.read(["slow"]) }
    try await Task.sleep(for: .milliseconds(250))
    task.cancel()
    do {
      _ = try await task.value
      preconditionFailure("Cancelled read succeeded")
    } catch is CancellationError {}
    precondition(before.duration(to: .now) < .seconds(5))
    print("Viewer checks passed")
  }
}
