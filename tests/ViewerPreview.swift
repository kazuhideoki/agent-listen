// Standalone UI smoke test. Its child processes are this executable with synthetic
// JSON responses. It does not start the service, record, or read the user's store.
import SwiftUI

@main
@MainActor
struct ViewerPreview {
  static let start =
    Int(
      Calendar.current.date(bySettingHour: 14, minute: 30, second: 0, of: Date())!
        .timeIntervalSince1970) * 1000
  static let id = "2026-12/recording-example"
  static let title = "デザインレビューと次回の進め方"
  static let englishTitle = "Audit Log Retention & Rollout"
  static let source = "application:org.example.Call"
  static let englishMarkdown = """
    # Audit Log Retention & Rollout
    snapshot_id: 2026-12/recording-example
    ## Verified decisions
    Keep rolling audio local and **verify decisive numbers in the original audio** before shipping policy changes.

    - 14:32:10 Initial proposal mentions a 30-day audit retention window
    - 14:32:15 Speaker corrects the first number and confirms **90 days**
    - 14:38:00 Automatic deletion remains deferred pending security review

    ## Open follow-up
    > Click any timestamp above to replay the archived recording around that moment.

    **Next review**  Dec 30 10:00
    ```
    status = ready
    ```
    """
  static let markdown = """
    # デザインレビューと次回の進め方
    snapshot_id: 2026-12/recording-example
    ## 今日の決定事項
    記録を読み返す画面では、**音声とメモを行き来できること**を最優先にする。次回は検索と再生の流れを確認する。

    - 14:32:10 共有用の資料は木曜までに更新
    - 14:38:00 次のレビューで検索結果の見やすさを確認
    - 作業ブランチは `design/review` を使用する

    ## 確認したいこと
    > 該当箇所の前後を聴き直したいときに、時刻からすぐ戻れるとよい。

    **次回の予定**　12月30日 10:00
    ```
    status = ready
    ```
    """
  static var snapshot: Object {
    let stamp = ISO8601DateFormatter()
    stamp.timeZone = .current
    stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func iso(_ seconds: Int) -> String { stamp.string(from: date(start + seconds * 1000)) }
    return [
      "snapshot_id": id, "start_ms": start, "end_ms": start + 1_950_000,
      "sources": ["microphone", source], "complete": false,
      "archived_range": [iso(0), iso(1950)], "gaps": [[source, iso(750), iso(840)]],
    ]
  }
  static var status: Object {
    [
      "config": [
        "language": "ja", "sources": ["microphone", source], "transcription": true,
        "max_gb": 10, "retention_days": 7, "locale": "ja-JP", "model": "example-model",
      ],
      "state": "degraded", "sources": ["microphone": "recording", source: "waiting_for_app_audio"],
      "storage": ["bytes": 1_430_000_000], "drafts": ["pending": 2, "failed": 0],
      "paths": [
        "notes":
          "/Example/Library/Application Support/An example location for local data/notes/2026-12/"
      ],
    ]
  }

  static func respond(_ args: [String]) {
    let en = ProcessInfo.processInfo.environment["VIEWER_TEST_LANG"] == "en"
    let command = args.first == "viewer" ? args.dropFirst().first : args.first
    var value: Any = []
    switch command {
    case "list":
      let names =
        en
        ? [
          englishTitle, "API Rate Limit Follow-up", "Weekly Product Sync",
          "Onboarding Setup Check", "Architecture Walkthrough", "Release Retrospective",
        ]
        : [title, "アプリの動作確認", "来週の予定とタスク整理", "開発環境のセットアップ", "プロジェクト定例", "リリースの振り返り"]
      let notes: [Object] = names.enumerated().map { i, label in
        var note: Object = [
          "id": "2026-12/\(i).md", "title": label, "path": "/Example/\(i).md",
          "modified": start - 12_500_000 * i,
        ]
        if i == 0 { note["snapshot"] = id }
        return note
      }
      let speakerNames =
        en
        ? ["Alex Chen", "Maya Patel", "Kenji Sato", "Elena Rostova"]
        : ["青木 葵", "林 健太", "佐藤 リナ", "John Doe"]
      let speakers: [Object] = speakerNames.enumerated().map { i, name in
        ["id": "speaker-00\(i+1)", "name": name, "updated": start - i, "seconds": 7.5]
      }
      value =
        ["notes": notes, "snapshots": [snapshot], "speakers": speakers, "skipped": 0] as Object
    case "note":
      switch args.last {
      case "2026-12/0.md": value = en ? englishMarkdown : markdown
      case "2026-12/1.md":
        value = (0..<60).map { "## テスト \($0)\n項目の内容を確認します。\n" }.joined() + "最終段落"
      default: value = en ? "Synthetic listening note body." : "テスト用のメモ本文です。"
      }
    case "search":
      let data = FileHandle.standardInput.readDataToEndOfFile()
      let query = (try? JSONDecoder().decode(String.self, from: data)) ?? ""
      let matching = Search.words(query).enumerated().compactMap { i, s in
        markdown.contains(s) ? i : nil
      }
      if !matching.isEmpty {
        value = [
          [
            "id": "2026-12/0.md", "excerpt": "次回は検索と再生の流れを確認する。", "matched": matching,
            "additional": ["14:38:00 次のレビューで検索結果の見やすさを確認"], "count": 3,
          ] as Object
        ]
      }
    case "draft-audio", "play":
      // A five-second silent mono PCM WAV. Never read or play real recordings.
      var wav = Data()
      func field<T: FixedWidthInteger>(_ n: T) {
        withUnsafeBytes(of: n.littleEndian) { wav.append(contentsOf: $0) }
      }
      let size = UInt32(16_000 * 2 * 5)
      wav.append(contentsOf: "RIFF".utf8)
      field(size + 36)
      wav.append(contentsOf: "WAVEfmt ".utf8)
      field(UInt32(16))
      field(UInt16(1))
      field(UInt16(1))
      field(UInt32(16_000))
      field(UInt32(32_000))
      field(UInt16(2))
      field(UInt16(16))
      wav.append(contentsOf: "data".utf8)
      field(size)
      wav.append(Data(count: Int(size)))
      FileHandle.standardOutput.write(wav)
      return
    case "drafts":
      let samples = ["次のデザインレビューは木曜日です。", "保存音声の一覧から関連するメモを開けます。", "検索と再生の流れを確認しましょう。", "", ""]
      var rows: [Object] = samples.enumerated().map { i, s in
        let ms = start + i * 15000
        return [
          "id": "row-\(i)", "draft": "fake", "source": i % 2 == 0 ? source : "microphone",
          "parts": i == 2
            ? [
              ["start_ms": ms, "end_ms": ms + 5000], ["start_ms": ms + 5200, "end_ms": ms + 13000],
            ] : [],
          "status": ["ready", "ready", "ready", "failed", "pending"][i], "available": i != 0,
          "start_ms": ms, "end_ms": ms + 13000, "preview_end": ms + 13000, "text": s,
        ]
      }
      if ProcessInfo.processInfo.environment["VIEWER_TEST_PENDING"] == "1" {
        rows[2]["status"] = "pending"
        rows[2]["text"] = ""
        rows[2]["start_ms"] = start + 29000
        rows[2]["preview_end"] = start + 44000
        rows[2]["end_ms"] = start + 44000
        rows[2]["parts"] = []
      }
      let count = Int(ProcessInfo.processInfo.environment["VIEWER_TEST_EXTRA_ROWS"] ?? "0") ?? 0
      let extra: [Object] = (0..<count).map { index in
        let ms = start + 75000 + index * 15000
        return [
          "id": "extra-\(index)", "draft": "extra", "source": "microphone", "status": "ready",
          "available": true, "start_ms": ms, "end_ms": ms + 12000, "preview_end": ms + 12000,
          "text": "テスト用の下書き \(index)",
        ]
      }
      value = rows + extra
    case "sources": value = [["name": "Example Call", "source": source]]
    case "doctor":
      value =
        [
          "version": "Example", "codex": true, "speech_worker": true,
          "storage": ["latest": "14:32"],
        ] as Object
    default: exit(2)
    }
    FileHandle.standardOutput.write(json(value)!)
  }

  static func main() {
    if let idx = CommandLine.arguments.firstIndex(of: "--readme-screenshots"),
      idx + 1 < CommandLine.arguments.count
    {
      let lang = CommandLine.arguments[idx + 1]
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.accessory)
      Task {
        do {
          try await renderReadmeScreenshots(en: lang == "en")
          exit(0)
        } catch {
          print(error)
          exit(1)
        }
      }
      NSApp.run()
      return
    }
    if CommandLine.arguments.count > 1 {
      respond(Array(CommandLine.arguments.dropFirst()))
      return
    }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    Task {
      do {
        try await render()
        print("Synthetic viewer preview passed")
        exit(0)
      } catch {
        print(error)
        exit(1)
      }
    }
    NSApp.run()
  }
  static func renderReadmeScreenshots(en: Bool) async throws {
    let folder = URL(fileURLWithPath: "docs/images")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let cli = LibraryCLI(url: URL(fileURLWithPath: CommandLine.arguments[0]))
    let recorder = Recorder(cli: cli)
    recorder.status = status
    recorder.apps = [source: "Example Call"]
    let player = Playback(cli: cli)
    let rec = try JSONDecoder().decode(Recording.self, from: json(snapshot)!)
    player.recording = rec
    player.title = en ? englishTitle : title
    player.position = en ? 135 : 130
    let window = LibraryWindow(
      contentRect: NSRect(x: -3000, y: 0, width: 1080, height: 700),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false

    func save(_ name: String) async throws {
      try await Task.sleep(for: .milliseconds(350))
      let view = window.contentView!
      view.layoutSubtreeIfNeeded()
      let box = view.bounds
      let image = view.bitmapImageRepForCachingDisplay(in: box)!
      view.cacheDisplay(in: box, to: image)
      try image.representation(using: .png, properties: [:])!.write(
        to: folder.appendingPathComponent(name + ".png"))
      print(name, box.size)
    }

    if en {
      setenv("VIEWER_TEST_LANG", "en", 1)
      recorder.status["config"] = [
        "language": "en", "transcription": true, "sources": ["microphone", source], "max_gb": 10,
      ]
    } else {
      unsetenv("VIEWER_TEST_LANG")
    }
    defer { unsetenv("VIEWER_TEST_LANG") }
    let prefix = en ? "library-en" : "library-ja"
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = NSHostingView(
      rootView: Viewer(player: player, recorder: recorder, ja: !en))
    window.makeKeyAndOrderFront(nil)
    try await Task.sleep(for: .milliseconds(650))
    try await save("\(prefix)-light")
    window.appearance = NSAppearance(named: .darkAqua)
    try await save("\(prefix)-dark")
    window.orderOut(nil)
  }

  static func render() async throws {
    let folder = URL(fileURLWithPath: "target/preview")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let cli = LibraryCLI(url: URL(fileURLWithPath: CommandLine.arguments[0]))
    let recorder = Recorder(cli: cli)
    recorder.status = status
    recorder.apps = [source: "Example Call"]
    let player = Playback(cli: cli)
    player.recording = try JSONDecoder().decode(Recording.self, from: json(snapshot)!)
    player.title = title
    player.position = 130
    let window = LibraryWindow(
      contentRect: NSRect(x: -3000, y: 0, width: 1080, height: 700),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.isReleasedWhenClosed = false
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    window.contentView = NSHostingView(
      rootView: Viewer(player: player, recorder: recorder, ja: true, clipboard: board))
    window.makeKeyAndOrderFront(nil)

    func settle(_ ms: Int = 250) async throws { try await Task.sleep(for: .milliseconds(ms)) }
    func snap(_ name: String) async throws {
      try await settle()
      let view = window.contentView!
      view.layoutSubtreeIfNeeded()
      let box = view.bounds
      let image = view.bitmapImageRepForCachingDisplay(in: box)!
      view.cacheDisplay(in: box, to: image)
      try image.representation(using: .png, properties: [:])!.write(
        to: folder.appendingPathComponent(name + ".png"))
      print(name, box.size)
    }
    func key(_ value: String, _ flags: NSEvent.ModifierFlags = .command, _ code: UInt16 = 0)
      async throws
    {
      let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: value,
        charactersIgnoringModifiers: value,
        isARepeat: false, keyCode: code)!
      window.sendEvent(event)
      try await settle(120)
    }
    func type(_ value: String, wait: Int = 380) async throws {
      guard let editor = window.firstResponder as? NSTextView, editor.isEditable else {
        throw CommandFailure(
          message: "No text focus before \(value): \(String(describing:window.firstResponder))")
      }
      editor.insertText(value, replacementRange: editor.selectedRange())
      try await settle(wait)
    }
    try await settle(600)
    func reader() throws -> NSTextView {
      func findText(_ view: NSView) -> NSTextView? {
        if let text = view as? NSTextView, !text.isEditable, text.isSelectable { return text }
        for child in view.subviews { if let t = findText(child) { return t } }
        return nil
      }
      guard let text = findText(window.contentView!) else {
        throw CommandFailure(message: "Missing reader")
      }
      return text
    }
    func check(_ condition: Bool, _ message: String) throws {
      if !condition { throw CommandFailure(message: message) }
    }
    try check(try reader().string.contains("今日の決定事項"), "Missing formatted note")
    try await snap("library")
    window.appearance = NSAppearance(named: .darkAqua)
    try await snap("dark")
    window.appearance = NSAppearance(named: .aqua)
    try await key("f")
    try await type("検索")
    try await key("g")
    try await snap("find")
    try await key("k")
    try await key("", [], 53)
    try check(
      (window.firstResponder as? NSTextView)?.string == "検索", "Find field lost focus after actions")
    try await key("", [], 53)
    try await key("f", [.command, .shift])
    try await type("検索　再生")
    try await snap("search")
    try await key("", [], 36)
    try await snap("jump")
    try check(
      (window.firstResponder as? NSTextView)?.string == "検索　再生",
      "A search hit should open the in-note finder")
    try await key("", [], 53)
    try await key("p")
    try await type("アプリの動作", wait: 45)
    try await key("", [], 36)
    try await settle(550)
    try check(
      try reader().string.contains("最終段落"), "Early Return did not open the freshly filtered item")
    try await key("1")
    try await settle()
    try await key("k")
    try await snap("actions")
    try await key("", [], 53)
    try await key("/")
    try await snap("keys")
    try check(window.route?(.copyBody) == false, "Shortcut picker exposed the underlying note")
    try await type("再生")
    try await snap("keys-filter")
    try await key("", [], 53)
    try await key("p")
    try await snap("quick")
    try await type(id)
    try await key("", [], 125)
    try await key("", [], 36)
    try await snap("audio")
    try await key("p")
    try await type("speaker-001")
    try await key("", [], 36)
    try await snap("speakers")
    try await key("p")
    try await type("2026-12/0.md")
    try await key("", [], 36)
    window.setContentSize(.init(width: 800, height: 510))
    try await snap("small")
    try await key("b")
    try await snap("collapsed")
    try await key("b")
    try check(
      (try reader().enclosingScrollView?.contentView.bounds.minY ?? -1) < 2,
      "Sidebar toggle moved the top of the note")
    try await key("2")
    try await settle()
    let long = try reader()
    try check(long.string.contains("最終段落"), "Number jump did not load note 2")
    guard let scroll = long.enclosingScrollView else {
      throw CommandFailure(message: "No scroll view")
    }
    scroll.contentView.scroll(to: .init(x: 0, y: 340))
    try await settle()
    let y = scroll.contentView.bounds.minY
    try check(y > 100, "Reader did not scroll")
    try await key("r")
    try await settle()
    try check(abs(scroll.contentView.bounds.minY - y) < 2, "Refresh lost scroll position")
    try await key("f", [.command, .shift])
    try await key("", [], 53)
    try check(abs(scroll.contentView.bounds.minY - y) < 2, "Library search lost reading position")
    try await key("f")
    try await type("最終段落")
    try check(scroll.contentView.bounds.minY > y, "Find did not reveal a distant match")
    try await key("", [], 53)
    try await settle()
    try check(abs(scroll.contentView.bounds.minY - y) < 2, "Closing find lost reading position")
    try await key("1")
    try await settle()
    try await key("2")
    try await settle()
    try check(
      abs((try reader().enclosingScrollView?.contentView.bounds.minY ?? 0) - y) < 2,
      "Reselecting a note lost its scroll position")
    try await key("1")
    try await settle()
    _ = window.route?(.hints(true))
    try await snap("numbers")
    _ = window.route?(.hints(false))
    let body = try reader()
    window.makeFirstResponder(body)
    body.setSelectedRange(NSRange(location: 0, length: 0))
    try await key("c")
    try check(
      board.string(forType: .string) == body.string.trimmingCharacters(in: .newlines),
      "Copy without selection should use the visible, formatted body")
    board.clearContents()
    window.contentView = NSHostingView(rootView: RecorderPanel(recorder: recorder, dismiss: {}))
    window.setContentSize(window.contentView!.fittingSize)
    try await snap("status")
    unsetenv("VIEWER_TEST_EXTRA_ROWS")
    unsetenv("VIEWER_TEST_PENDING")
    window.contentView = NSHostingView(
      rootView: LocalDrafts(recorder: recorder, player: player, close: {}))
    window.setContentSize(.init(width: 820, height: 640))
    try await settle()
    try await snap("drafts")
    try check(window.route?(.space) == false, "Idle draft window swallowed Space")
    let recording = player.recording
    try await key("p", [.command, .option])
    try check(player.playing, "Library player did not receive the draft window shortcut")
    try await key("p", [.command, .option])
    try check(!player.playing, "Library playback did not pause")
    player.close()
    try check(window.route?(.play) == false, "Drafts swallowed a shortcut without audio")
    let draftRows: [DraftRow] = try await cli.decode(["drafts"])
    let sample = draftRows[2]
    let words = Search.words("再生　検索")
    try check(
      sample.matches(source: source, words: words)
        && !sample.matches(source: "microphone", words: words)
        && !sample.matches(source: "", words: words + ["missing"]), "Draft filters must combine")
    setenv("VIEWER_TEST_PENDING", "1", 1)
    try await key("r")
    let pendingRows: [DraftRow] = try await cli.decode(["drafts"])
    let pending = pendingRows[2]
    try check(
      pending.status == "pending" && pending.request() != sample.request(),
      "Invalid pending fixture")
    player.preview(pending.sampleID, request: pending.request())
    _ = window.route?(.space)
    try await settle(450)
    try check(
      player.samplePaused && player.sampleDuration > 4 && player.samplePosition == 0,
      "A pause during loading must survive the response")
    try await key("p", [.command, .option])
    try await settle(250)
    try await key(" ", [], 49)
    let paused = player.samplePosition
    try await settle(200)
    try check(
      player.samplePaused && paused > 0 && abs(paused - player.samplePosition) < 0.04,
      "Space must pause without resetting playback")
    unsetenv("VIEWER_TEST_PENDING")
    try await key("r")
    try await settle()
    try check(
      player.sampling == sample.sampleID && player.samplePaused
        && abs(player.samplePosition - paused) < 0.04,
      "Processing a pending draft lost its paused audio or position")
    try await key(" ", [], 49)
    try await settle(200)
    try check(
      !player.samplePaused && player.samplePosition > paused,
      "Space did not resume from the same position")
    try await key("f")
    try await type("再生　検索")
    try await key("p", [.command, .option])
    try check(
      player.samplePaused && player.sampling == sample.sampleID, "Draft playback lost during search"
    )
    try await snap("drafts-find")
    try await type("絞り込み")
    try check(player.sampling == nil, "A hidden preview should stop")
    try await key("", [], 53)
    try check(
      (window.firstResponder as? NSTextView)?.isEditable != true,
      "Esc did not dismiss the draft filter")
    player.recording = recording
    player.preview(sample.sampleID, request: sample.request())
    player.togglePreview()
    try check(!player.playing && player.samplePaused, "Expected two paused players")
    player.toggleRecording()
    try await settle()
    try check(
      player.recordingActive && player.sampling == nil && !player.failed,
      "One press of the recording button should end the preview and start saved audio")
    player.toggleRecording()
    try check(!player.playing, "The recording button should also pause")
    func timeline(_ root: NSView) -> NSScrollView? {
      if let view = root as? NSScrollView, view.bounds.height > 200 { return view }
      for child in root.subviews { if let scroll = timeline(child) { return scroll } }
      return nil
    }
    setenv("VIEWER_TEST_EXTRA_ROWS", "35", 1)
    try await key("r")
    try await settle(600)
    try await snap("latest")
    if let drafts = timeline(window.contentView!), let track = drafts.documentView {
      let distance = track.bounds.height - drafts.contentView.bounds.maxY
      print("Draft viewport", track.bounds, drafts.contentView.bounds, "distance", distance)
      try check(
        track.bounds.height > drafts.bounds.height && distance < 50,
        "Drafts did not follow the latest row")
      drafts.contentView.scroll(to: .init(x: 0, y: 420))
      try await settle()
      let before = drafts.contentView.bounds.minY
      print("Reading past drafts at", before)
      try check(before < 650, "Could not leave the latest drafts")
      setenv("VIEWER_TEST_EXTRA_ROWS", "42", 1)
      try await key("r")
      try await settle(600)
      try await snap("past")
      print("Past drafts after update", drafts.contentView.bounds.minY)
      try check(
        abs(before - drafts.contentView.bounds.minY) < 50, "New drafts displaced older content")
    } else {
      print("Timeline uses SwiftUI scrolling")
    }
    unsetenv("VIEWER_TEST_EXTRA_ROWS")
    let navigation = SettingsNavigation()
    recorder.status = [:]
    navigation.page = .diagnostics
    window.contentView = NSHostingView(
      rootView: Preferences(recorder: recorder, navigation: navigation, close: {}))
    window.setContentSize(.init(width: 760, height: 560))
    try await settle()
    recorder.status = status
    try await settle()
    try await key("2")
    try check(navigation.page == .recording, "Could not switch settings after delayed config")
    _ = window.route?(.hints(true))
    try await snap("settings-hints")
    _ = window.route?(.hints(false))
    var changed = recorder.config
    changed["transcription"] = false
    changed["sources"] = ["microphone"]
    recorder.status["config"] = changed
    window.appearance = NSAppearance(named: .darkAqua)
    try await snap("settings-updated")
    window.appearance = NSAppearance(named: .aqua)
    recorder.status = status
    for page in SettingsPage.allCases {
      navigation.page = page
      try await snap("settings-\(page.rawValue)")
    }
    setenv("VIEWER_TEST_LANG", "en", 1)
    recorder.status["config"] = [
      "language": "en", "transcription": true, "sources": ["microphone", source], "max_gb": 10,
    ]
    player.recording = recording
    player.title = englishTitle
    player.position = 130
    window.contentView = NSHostingView(
      rootView: Viewer(player: player, recorder: recorder, ja: false))
    window.setContentSize(.init(width: 1080, height: 700))
    try await settle(500)
    try await snap("english-library")
    window.appearance = NSAppearance(named: .darkAqua)
    try await snap("english-dark")
    window.appearance = NSAppearance(named: .aqua)
    window.setContentSize(.init(width: 800, height: 510))
    try await settle(300)
    try await snap("english")
    unsetenv("VIEWER_TEST_LANG")
    window.orderOut(nil)
  }
}
