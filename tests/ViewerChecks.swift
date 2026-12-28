import AppKit

@main
struct ViewerChecks {
  static func main() async throws {
    // Stand in for the bundled CLI. The test never opens the real library.
    switch CommandLine.arguments.dropFirst().first {
    case "resume":
      try await Task.sleep(for: .seconds(1))
      FileHandle.standardOutput.write(Data("{}".utf8))
      return
    case "pause":
      FileHandle.standardOutput.write(Data("{}".utf8))
      return
    case "viewer":
      if CommandLine.arguments.last == "slow" {
        try await Task.sleep(for: .seconds(10))
      } else {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        FileHandle.standardOutput.write(input)
      }
      return
    default: break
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

    let raw = """
      # Design
      snapshot_id: test
      ## Plan
      - **Time** 23:59:59 and `API`
      > quote
      [untrusted](listen://seek/999) [web](https://example.invalid)
      ```swift
      let code = "**plain**"
      ```
      """
    let document = MarkdownDocument(raw, title: "Design", recording: item)
    precondition(document.raw == raw && document.details == "snapshot_id: test")
    precondition(!document.body.string.contains("snapshot_id"))
    precondition(document.body.string.contains("•  Time 23:59:59 and API"))
    precondition(
      document.body.string.contains("**plain**") && document.body.string.contains("quote"))
    precondition(document.anchors.map(\.seconds) == [0.5])
    var links = [String]()
    document.body.enumerateAttribute(.link, in: NSRange(location: 0, length: document.body.length))
    { url, _, _ in
      if let url = url as? URL { links.append(url.absoluteString) }
    }
    precondition(links == ["listen://seek/0.5"])
    let note = Note(
      id: "example", title: "開発", path: "/example", snapshot: nil, modified: nil, recorded: nil)
    let entry = Entry(
      page: .notes, key: note.id, title: note.title, subtitle: "通話", metadata: "2026-12-23",
      time: nil, note: note)
    let queryWithMeta = "通話　ｶﾞｲﾄﾞ   開発 ２０２６"
    let partial = SearchHit(
      id: note.id, matched: [1], excerpt: "ガイド", count: 2, additional: ["別のガイド"])
    precondition(partial.excerpts == ["ガイド", "別のガイド"])
    let hits = SearchResults(query: queryWithMeta, hits: [note.id: partial])
    precondition(hits.filtered([entry]).count == 1)
    precondition(SearchResults(query: queryWithMeta).filtered([entry]).isEmpty)
    precondition(hits.filtered([entry], page: .notes, filter: true).isEmpty)
    let visible = "🧑‍💻 ｶﾞｲﾄﾞとＡＢＣ\n㍿ ガイド"
    let highlights = Search.ranges(visible, words: Search.words("ガイド abc　株式会社"))
    precondition(
      highlights.map { (visible as NSString).substring(with: $0) } == ["ｶﾞｲﾄﾞ", "ＡＢＣ", "㍿", "ガイド"])
    var tab = TabState()
    tab.selected = "first"
    tab.anchor = "anchor"
    tab.query = "a"
    tab.selected = "filtered"
    tab.anchor = "new"
    tab.query = ""
    precondition(tab.selected == "first" && tab.anchor == "anchor")
    let gapItem = Recording(
      snapshot_id: "2026-12/recording-1", start_ms: 0, end_ms: 2_000_000,
      sources: ["microphone"], complete: false, archived_range: [],
      gaps: [["microphone", "1970-01-01T00:01:40.000+00:00", "1970-01-01T00:03:20Z"], ["broken"]])
    precondition(gapItem.gapFractions() == [0.05..<0.1])
    precondition(gapItem.gapFractions(source: "other").isEmpty)
    precondition(
      gapItem.verification(at: 5, ja: false).contains(
        "verify 5000 1205000 --snapshot '2026-12/recording-1'"))
    precondition(Initials.colorIndex("speaker-013") == Initials.colorIndex("speaker-001"))
    for (key, flags, expected): (String, NSEvent.ModifierFlags, Shortcut) in [
      ("f", .command, .find), ("F", [.command, .shift], .search),
      ("G", [.command, .shift], .previous),
      ("p", .command, .quick), ("p", [.option, .command], .play), ("n", .control, .down),
      ("0", .command, .number(9)), ("1", .command, .number(0)), ("d", .command, .drafts),
    ] {
      precondition(
        Shortcut.decode(key: key, code: 0, modifiers: flags, editing: true, composing: false)
          == expected)
      precondition(
        Shortcut.decode(key: key, code: 0, modifiers: flags, editing: true, composing: true) == nil)
    }
    precondition(
      Shortcut.decode(key: " ", code: 49, modifiers: [], editing: true, composing: false) == nil)
    precondition(
      Shortcut.decode(key: " ", code: 49, modifiers: [], editing: false, composing: false) == .space
    )
    precondition(
      Shortcut.decode(key: "", code: 53, modifiers: [], editing: true, composing: true) == nil)
    let shortcutKeys = Shortcut.groups.flatMap { $0.2.map { $0.0 } }
    precondition(Set(shortcutKeys).count == shortcutKeys.count && shortcutKeys.contains("⌘C"))
    let find = ReaderFind()
    find.count = 3
    find.move(-1)
    precondition(find.index == 2)
    find.move(1)
    precondition(find.index == 0)
    let cli = LibraryCLI(url: URL(fileURLWithPath: CommandLine.arguments[0]))
    let recorder = Recorder(cli: cli)
    recorder.status = ["state": "paused"]
    precondition(recorder.transport == "resume")
    recorder.perform(["resume"])
    precondition(recorder.changing && recorder.transport == "pause")
    precondition(recorder.canPerform("pause") && !recorder.canPerform("forget"))
    var received = 0
    recorder.perform(["pause"]) { received += 1 }
    recorder.perform(["pause", "--for", "5m"]) { received += 1 }
    for _ in 0..<100 where recorder.changing {
      try await Task.sleep(for: .milliseconds(20))
      if received == 2 { break }
    }
    precondition(received == 2 && recorder.changing)
    for _ in 0..<100 where recorder.changing { try await Task.sleep(for: .milliseconds(20)) }
    precondition(!recorder.changing && recorder.transport == "resume")
    recorder.status = [
      "state": "degraded", "sources": ["application:example": "waiting_for_app_audio"],
      "storage": ["bytes": 100_000_000], "config": ["max_gb": 3, "language": "en"],
    ]
    precondition(recorder.tone == .neutral && recorder.title().1 == "Waiting")
    precondition(recorder.capacity.contains("3 GB"))
    recorder.status["sources"] = [
      "microphone": "recording", "application:call": "waiting_for_app_audio",
    ]
    precondition(recorder.tone == .active && recorder.title().1 == "Recording")
    recorder.status["sources"] = ["microphone": "Audio stream stalled"]
    precondition(recorder.tone == .warning)
    var form = SettingsForm()
    form.update([:])
    precondition(form.request == nil)
    var current: Object = [
      "language": "ja", "locale": "ja-JP", "retention_days": 7, "max_gb": 10, "model": "m",
      "sources": ["microphone", "application:a"], "transcription": true, "schema_version": 1,
      "paths": ["notes_dir": "/original"],
    ]
    form.update(current)
    precondition(form.request != nil && form.transcription && form.values["retention_days"] == "7")
    form.values["max_gb"] = "20"
    form.sources = ["application:a", "application:b"]
    current["sources"] = ["microphone", "application:c"]
    current["transcription"] = false
    current["paths"] = ["notes_dir": "/changed"]
    form.update(current)
    form.update(current)  // A heartbeat must not replace the edited fields.
    let request = decode(form.request!)!
    precondition((request["previous"] as! NSDictionary).isEqual(to: current))
    let next = request["next"] as! Object
    precondition(next["max_gb"] as? Int == 20 && next["transcription"] as? Bool == false)
    precondition(next["sources"] as? [String] == ["application:c", "application:b"])
    precondition((next["paths"] as? Object)?["notes_dir"] as? String == "/changed")
    current["max_gb"] = 30
    form.update(current)
    precondition(form.conflicts == ["max_gb"] && form.request == nil)
    form.resolve(keepEdits: true)
    precondition(form.values["max_gb"] == "20" && form.request != nil)
    current["max_gb"] = 40
    form.update(current)
    form.resolve(keepEdits: false)
    precondition(form.values["max_gb"] == "40" && form.sources.contains("application:b"))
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
