import AVFoundation
import AppKit
import CoreAudio
import ServiceManagement
import SwiftUI

typealias Object = [String: Any]

func json(_ value: Any) -> Data? {
  try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
}
func decode(_ data: Data) -> Object? { (try? JSONSerialization.jsonObject(with: data)) as? Object }
func text(_ value: Any?) -> String {
  guard let value else { return "" }
  if let value = value as? String { return value }
  if let data = json(value), let string = String(data: data, encoding: .utf8) { return string }
  return String(describing: value)
}

func requestAudio(_ sources: [String]) {
  if sources.contains("microphone")
    && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
  {
    AVCaptureDevice.requestAccess(for: .audio) { _ in }
  }
  if sources.contains(where: { $0.hasPrefix("application:") }) {
    let description = CATapDescription(stereoMixdownOfProcesses: [])
    description.isPrivate = true
    var tap = AudioObjectID(kAudioObjectUnknown)
    if AudioHardwareCreateProcessTap(description, &tap) == noErr {
      AudioHardwareDestroyProcessTap(tap)
    }
  }
}

@main
@MainActor
final class Agent: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
  static func main() {
    umask(0o077)
    let app = NSApplication.shared
    let agent = Agent()
    app.delegate = agent
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(agent) { app.run() }
  }

  private let cli = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent(
    "agent-listen")
  private let service = Process()
  private let channel = Pipe()
  private var pending = Data()
  private var item: NSStatusItem!
  private var menu = NSMenu()
  private var status = Object()
  private var library: NSWindow?
  private lazy var player = Playback(cli: LibraryCLI(url: cli))
  private var openOnReady = false
  private var settings: NSWindow?
  private var quitting = false
  private var isOpen = false
  private var installedNames: [String: String] = [:]
  private var apps: [String: String] = [:]
  private var lastDiscovery = Date.distantPast
  private var config: Object { status["config"] as? Object ?? [:] }
  private var ja: Bool {
    let selected = config["language"] as? String ?? "system"
    return selected == "ja"
      || (selected == "system" && Locale.preferredLanguages.first?.hasPrefix("ja") == true)
  }
  private func tr(_ en: String, _ jp: String) -> String { ja ? jp : en }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let event = NSAppleEventManager.shared().currentAppleEvent
    openOnReady = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
      != OSType(keyAELaunchedAsLogInItem)
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    item.menu = menu
    menu.delegate = self
    refresh()
    let output = Pipe()
    service.executableURL = cli
    service.arguments = ["serve"]
    service.standardInput = channel
    service.standardOutput = output
    let errors = Pipe()
    service.standardError = errors
    output.fileHandleForReading.readabilityHandler = { [weak self] file in
      let chunk = file.availableData
      if chunk.isEmpty {
        file.readabilityHandler = nil
        return
      }
      DispatchQueue.main.async { self?.receive(chunk) }
    }
    service.terminationHandler = { [weak self] _ in
      let data = errors.fileHandleForReading.readDataToEndOfFile()
      DispatchQueue.main.async {
        guard let self else { return }
        if self.quitting {
          NSApp.reply(toApplicationShouldTerminate: true)
          return
        }
        let info =
          decode(data)?["error"] as? String
          ?? self.tr("Recorder stopped. Reopen Agent Listen.", "録音が停止しました。Agent Listen を開き直してください。")
        self.status = ["state": "error"]
        self.refresh()
        self.alert(info)
      }
    }
    do { try service.run() } catch { alert(error.localizedDescription) }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if !service.isRunning { return .terminateNow }
    quitting = true
    try? channel.fileHandleForWriting.close()
    return .terminateLater
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    showLibrary()
    return true
  }

  private func receive(_ chunk: Data) {
    pending.append(chunk)
    while let end = pending.firstIndex(of: 10) {
      let line = pending.prefix(upTo: end)
      pending.removeSubrange(...end)
      guard let event = decode(Data(line)) else { continue }
      if let value = event["status"] as? Object {
        let previousLanguage = ja
        status = value
        refresh()
        if openOnReady || (library != nil && previousLanguage != ja) { showLibrary(reload: true) }
      } else if event["event"] as? String == "speakers_changed" {
        NotificationCenter.default.post(name: LibraryWindow.command, object: "r")
      } else if let id = event["id"] as? String, let op = event["operation"] as? String {
        let details = event["details"] as? Object ?? [:]
        var reply: Object = ["id": id, "allow": false]
        if op == "speaker_add" {
          if let name = reviewSample(details) {
            reply["name"] = name
            reply["allow"] = true
          }
        } else {
          reply["allow"] = confirm(op, details)
        }
        if let data = json(reply) {
          try? channel.fileHandleForWriting.write(contentsOf: data + Data([10]))
        }
      }
    }
  }
  private func alert(_ message: String) {
    let alert = NSAlert()
    alert.messageText = "Agent Listen"
    alert.informativeText = message
    NSApp.activate(ignoringOtherApps: true)
    alert.runModal()
  }
  private func reviewSample(_ details: Object) -> String? {
    guard let data = Data(base64Encoded: text(details["wav"])),
      let audio = try? AVAudioPlayer(data: data), audio.prepareToPlay()
    else { return nil }
    player.stopSample(resumeMeeting: false)
    let resume = player.playing
    if resume { player.toggle() }
    let window = LibraryWindow(
      contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    window.title = tr("Register a voice sample", "話者サンプルを登録")
    window.isReleasedWhenClosed = false
    var result: String?
    let review = SampleReview(
      audio: audio, ja: ja, source: sourceName(text(details["source"])),
      range: details["range"] as? [String] ?? [], names: details["names"] as? [String] ?? [],
      name: details["name"] as? String ?? ""
    ) { name in
      result = name
      NSApp.stopModal()
    }
    let host = NSHostingView(rootView: review)
    window.contentView = host
    window.setContentSize(host.fittingSize)
    window.center()
    NSApp.activate(ignoringOtherApps: true)
    let timer = Timer(timeInterval: 180, repeats: false) { _ in NSApp.abortModal() }
    RunLoop.main.add(timer, forMode: .modalPanel)
    NSApp.runModal(for: window)
    timer.invalidate()
    audio.stop()
    window.orderOut(nil)
    if resume && !player.playing { player.toggle() }
    return result
  }

  private func confirm(_ op: String, _ d: Object) -> Bool {
    let a = NSAlert()
    var description = ""
    switch op {
    case "resume":
      a.messageText = tr("Resume local recording?", "録音を再開しますか？")
      description =
        text(d["sources"]) + "\n"
        + tr("Record only conversations you have permission to capture.", "録音が許可された会話だけを対象にしてください。")
    case "settings":
      a.messageText = tr("Apply recording settings?", "録音設定を変更しますか？")
      if let added = d["add_sources"] as? [String], !added.isEmpty {
        description += tr("New sources", "追加する音源") + "\n" + added.joined(separator: "\n") + "\n"
      }
      description += tr("Local transcription", "ローカル下書き") + "  " + text(d["transcription"]) + "\n"
      description +=
        "\(text(d["retention_days"])) " + tr("days", "日間") + "  ·  \(text(d["capacity_gb"])) GB\n"
      if let removal = d["removal"] as? Object {
        description +=
          tr("Estimated removal", "削除見込み")
          + "  \(text(removal["chunks"])) chunks · \(text(removal["bytes"])) bytes\n"
      }
      if let paths = d["paths"] as? Object {
        description += tr("Existing data stays in its current location.", "既存データは移動しません。") + "\n"
        description += ["recordings", "drafts", "notes", "snapshots", "speakers", "cache"].map {
          "\($0)  \(text(paths[$0]))"
        }.joined(separator: "\n")
      }
    case "forget":
      a.messageText = tr("Permanently delete rolling audio?", "直近の録音を削除しますか？")
      a.alertStyle = .warning
      description =
        text(d["requested"]) + "\n"
        + tr(
          "The selected audio and all overlapping drafts and temporary clips are removed. Permanent notes and snapshots are kept.",
          "指定した区間の録音と、重なる下書き・一時クリップの全体を削除します。保存済みスナップショットとノートは残ります。") + "\n"
        + tr("Overlapping snapshots kept", "残る関連スナップショット") + "  " + text(d["overlapping_snapshots"])
    case "speaker_remove":
      a.messageText = tr("Delete this speaker sample?", "話者サンプルを削除しますか？")
      a.alertStyle = .warning
      description =
        text(d["name"]) + " (" + text(d["speaker"]) + ")\n"
        + tr(
          "The reference WAV and its cached clips will be deleted. Recordings and notes stay.",
          "参照用 WAV とそのキャッシュを削除します。録音とメモは残ります。")
    case "archive":
      a.messageText = tr("Keep this original audio indefinitely?", "この音声を期限なしで保存しますか？")
      description =
        text(d["sources"]) + "\n" + text(d["requested"]) + "\n"
        + tr("Whole chunks may include adjacent audio.", "チャンク単位で前後の音声も含む場合があります。") + "\n"
        + text(d["stored_chunks"])
    case "autostart":
      a.messageText = tr("Change launch at login?", "ログイン時の起動を変更しますか？")
      description = text(d["enabled"])
    default: return false
    }
    a.informativeText = description
    a.addButton(withTitle: tr("Cancel", "キャンセル"))
    let destructive = op == "forget" || op == "speaker_remove"
    let button = a.addButton(withTitle: destructive ? tr("Delete", "削除") : tr("Allow", "許可"))
    button.hasDestructiveAction = destructive
    NSApp.activate(ignoringOtherApps: true)
    let timer = Timer(timeInterval: 100, repeats: false) { _ in NSApp.abortModal() }
    RunLoop.main.add(timer, forMode: .modalPanel)
    let ok = a.runModal() == .alertSecondButtonReturn
    timer.invalidate()
    guard ok else { return false }
    if op == "resume" { requestAudio(d["sources"] as? [String] ?? []) }
    if op == "settings" { requestAudio(d["add_sources"] as? [String] ?? []) }
    if op == "autostart" {
      do {
        if d["enabled"] as? Bool == true {
          try SMAppService.mainApp.register()
        } else {
          try SMAppService.mainApp.unregister()
        }
      } catch {
        alert(error.localizedDescription)
        return false
      }
    }
    return true
  }

  private func execute(_ args: [String], input: Data? = nil, done: ((Any) -> Void)? = nil) {
    let path = cli
    DispatchQueue.global().async {
      let process = Process()
      process.executableURL = path
      process.arguments = args
      let output = Pipe()
      process.standardOutput = output
      process.standardError = output
      let stdin = Pipe()
      process.standardInput = stdin
      do {
        try process.run()
        if let input { try stdin.fileHandleForWriting.write(contentsOf: input) }
        try stdin.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let result = try? JSONSerialization.jsonObject(with: data)
        DispatchQueue.main.async {
          if process.terminationStatus == 0, let result {
            done?(result)
          } else if let message = (result as? Object)?["error"] as? String,
            message != "Operation cancelled"
          {
            self.alert(message)
          }
        }
      } catch { DispatchQueue.main.async { self.alert(error.localizedDescription) } }
    }
  }
  private func sourceName(_ src: String) -> String {
    if src == "microphone" { return tr("Microphone", "マイク") }
    if let name = apps[src] ?? installedNames[src] { return name }
    let id = src.replacingOccurrences(of: "application:", with: "")
    guard src.hasPrefix("application:") else { return id }
    let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map {
      Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        ?? $0.deletingPathExtension().lastPathComponent
    } ?? id
    installedNames[src] = name
    return name
  }
  private func sourceState(_ state: String) -> String {
    switch state {
    case "starting": return tr("Starting", "起動中")
    case "recording": return tr("Recording", "録音中")
    case "waiting_for_app_audio": return tr("Waiting for app audio", "アプリ音声を待機中")
    case "recording_without_draft_index":
      return tr("Recording · index unavailable", "録音中・下書きに書き込めません")
    case "Audio stream stalled": return tr("No audio input", "音声入力なし")
    default: return state
    }
  }
  private func title() -> (String, String) {
    if status["state"] as? String == "degraded",
      let states = status["sources"] as? [String: String], states.values.contains("recording")
    {
      return ("exclamationmark.circle.fill", tr("Recording some sources", "一部の音源を録音中"))
    }
    switch status["state"] as? String {
    case "paused": return ("pause.circle", tr("Paused", "一時停止中"))
    case "recording": return ("record.circle.fill", tr("Recording", "録音中"))
    case "degraded", "error": return ("exclamationmark.triangle.fill", tr("Check sources", "音源を確認"))
    case "idle": return ("circle.dashed", tr("No sources", "音源なし"))
    default: return ("waveform", tr("Starting", "起動中"))
    }
  }
  private func refresh() {
    let (icon, name) = title()
    item.button?.image = NSImage(systemSymbolName: icon, accessibilityDescription: name)
    item.button?.toolTip = "Agent Listen · \(name)"
    if menu.items.isEmpty { buildMenu() }
  }
  func menuWillOpen(_ menu: NSMenu) {
    isOpen = true
    buildMenu()
    if Date().timeIntervalSince(lastDiscovery) > 10 {
      lastDiscovery = Date()
      execute(["sources", "discover"]) { rows in
        self.apps = [:]
        for row in rows as? [Object] ?? [] {
          if let key = row["source"] as? String { self.apps[key] = row["name"] as? String }
        }
        if self.isOpen { self.buildMenu() }
      }
    }
  }
  func menuDidClose(_ menu: NSMenu) { isOpen = false }
  @discardableResult
  private func add(_ m: NSMenu, _ title: String, _ args: [String] = [], checked: Bool? = nil)
    -> NSMenuItem
  {
    let it = m.addItem(
      withTitle: title, action: args.isEmpty ? nil : #selector(action(_:)), keyEquivalent: "")
    it.representedObject = args
    it.target = self
    if let checked { it.state = checked ? .on : .off }
    return it
  }
  private func sub(_ title: String) -> NSMenu {
    let sub = NSMenu()
    add(menu, title).submenu = sub
    return sub
  }
  private func buildMenu() {
    menu.removeAllItems()
    add(menu, "Agent Listen  ·  " + title().1)
    if let until = status["paused_until"] as? String {
      add(menu, tr("Until ", "再開予定 ") + String(until.dropFirst(11).prefix(5)))
    }
    if status["paused_until"] is String {
      add(menu, tr("Stay paused until resumed", "手動で再開するまで停止"), ["pause"])
    }
    if let states = status["sources"] as? [String: String] {
      for (src, s) in states.sorted(by: { $0.key < $1.key }) where s != "recording" {
        add(menu, "\(sourceName(src)) · \(sourceState(s))")
      }
    }
    if status["maintenance_error"] is String {
      add(menu, tr("Check storage", "保存先を確認"), ["@doctor"])
    }
    let enabled = config["transcription"] as? Bool == true
    if enabled, let draft = status["drafts"] as? Object {
      let failed = draft["failed"] as? Int ?? 0
      let n = draft["pending"] as? Int ?? 0
      if failed > 0 {
        add(menu, tr("Retry failed drafts", "下書きを再試行") + " (\(failed))", ["retry"])
      } else {
        add(menu, n > 0 ? tr("Indexing", "下書き作成中") + " (\(n))" : tr("Index up to date", "下書きは最新です"))
      }
    }
    menu.addItem(.separator())
    if status["state"] as? String == "paused" {
      add(menu, tr("Resume recording", "録音を再開"), ["resume"])
    } else {
      add(menu, tr("Pause recording", "録音を一時停止"), ["pause"])
      let p = sub(tr("Pause for", "時間を指定して停止"))
      for n in [5, 15, 30, 60] {
        add(p, "\(n) " + tr("minutes", "分"), ["pause", "--for", "\(n)m"])
      }

    }
    let sources = config["sources"] as? [String] ?? []
    let s = sub(tr("Recording sources", "録音対象"))
    var names = apps
    for key in sources where names[key] == nil {
      names[key] = key.replacingOccurrences(of: "application:", with: "")
    }
    names["microphone"] = tr("Microphone", "マイク")
    for key in names.keys.sorted(by: {
      ($0 != "microphone" ? names[$0]! : "") < ($1 != "microphone" ? names[$1]! : "")
    }) {
      add(
        s, names[key]!, ["sources", sources.contains(key) ? "remove" : "add", key],
        checked: sources.contains(key))
    }
    add(
      menu, tr("Local transcription", "ローカル下書き"),
      ["config", "set", "transcription", enabled ? "false" : "true"], checked: enabled)
    menu.addItem(.separator())
    let bytes = (status["storage"] as? Object)?["bytes"] as? Int64 ?? 0
    let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    add(menu, tr("Storage", "使用容量") + "   \(size) / \(text(config["max_gb"])) GB")
    let forget = sub(tr("Forget recent audio", "直近の録音を破棄"))
    for n in [5, 15, 60] {
      add(forget, "\(n) " + tr("minutes…", "分…"), ["forget", "--last", "\(n)m"])
    }
    menu.addItem(.separator())
    add(menu, tr("Library…", "ライブラリを開く…"), ["@library"]).keyEquivalent = "l"
    add(menu, tr("Settings…", "設定…"), ["@settings"]).keyEquivalent = ","
    let auto = SMAppService.mainApp.status == .enabled
    add(menu, tr("Launch at login", "ログイン時に起動"), ["autostart", auto ? "off" : "on"], checked: auto)
    add(menu, tr("Diagnostics…", "診断…"), ["@doctor"])
    menu.addItem(.separator())
    add(menu, tr("Quit Agent Listen", "Agent Listen を終了"), ["@quit"]).keyEquivalent = "q"
  }
  @objc private func action(_ sender: NSMenuItem) {
    guard let args = sender.representedObject as? [String] else { return }
    switch args.first {
    case "@quit": NSApp.terminate(nil)
    case "@library": showLibrary()
    case "@settings": showSettings()
    case "@doctor":
      execute(["doctor"]) { data in
        guard let report = data as? Object else { return }
        var lines = ["Agent Listen " + text(report["version"]) + "  ·  " + self.title().1]
        if let states = self.status["sources"] as? [String: String] {
          for (src, state) in states.sorted(by: { $0.key < $1.key }) {
            lines.append(self.sourceName(src) + "  ·  " + self.sourceState(state))
          }
        }
        if let usage = report["storage"] as? Object, let latest = usage["latest"] as? String {
          lines.append(self.tr("Last recording", "直近の録音") + "  " + latest)
        }
        if let drafts = report["drafts"] as? Object {
          lines.append(
            self.tr("Pending drafts", "下書き待ち") + "  " + text(drafts["pending"]) + "   "
              + self.tr("Failed", "失敗") + "  " + text(drafts["failed"]))
        }
        if let error = self.status["maintenance_error"] as? String { lines.append(error) }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
          lines.append(self.tr("Microphone access denied", "マイクへのアクセスが拒否されています"))
        }
        lines.append(self.tr("Full report in Terminal", "ターミナルで詳細を表示") + "  ·  agent-listen doctor")
        self.alert(lines.joined(separator: "\n"))
      }
    default: execute(args)
    }
  }

  func windowWillClose(_ notification: Notification) {
    if let window = notification.object as? NSWindow, window === library {
      player.close()
      library = nil
    }
  }

  private func showLibrary(reload: Bool = false) {
    openOnReady = false
    if let library, !reload {
      NSApp.activate(ignoringOtherApps: true)
      library.makeKeyAndOrderFront(nil)
      return
    }
    let panel = library ?? LibraryWindow(
      contentRect: NSRect(x: 0, y: 0, width: 920, height: 600),
      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
    panel.identifier = NSUserInterfaceItemIdentifier("Library")
    panel.delegate = self
    panel.isReleasedWhenClosed = false
    panel.title = tr("Agent Listen Library", "Agent Listen ライブラリ")
    panel.contentView = NSHostingView(rootView: Viewer(
      player: player, ja: ja, sourceName: sourceName, settings: showSettings))
    if library == nil {
      panel.center()
      panel.setFrameAutosaveName("AgentListenLibrary")
      library = panel
      NSApp.activate(ignoringOtherApps: true)
      panel.makeKeyAndOrderFront(nil)
    }
  }

  private func showSettings() {
    guard !config.isEmpty else { return }
    if let settings, settings.isVisible {
      settings.makeKeyAndOrderFront(nil)
      return
    }
    let panel = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 440), styleMask: [.titled, .closable],
      backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.title = tr("Agent Listen Settings", "Agent Listen 設定")
    panel.contentView = NSHostingView(
      rootView: Preferences(current: config, paths: status["paths"] as? Object ?? [:], ja: ja) {
        [weak self, weak panel] value in
        guard let self else { return }
        if let value {
          self.execute(["config", "apply"], input: json(value)) { _ in panel?.close() }
        } else {
          panel?.close()
        }
      })
    panel.center()
    settings = panel
    NSApp.activate(ignoringOtherApps: true)
    panel.makeKeyAndOrderFront(nil)
  }
}

private struct SampleReview: View {
  let audio: AVAudioPlayer
  let ja: Bool
  let source: String
  let range: [String]
  let names: [String]
  @ViewState var name: String
  let finish: (String?) -> Void
  @ViewState private var position = 0.0
  @ViewState private var playing = false
  @ViewState private var previewed = false
  @ViewState private var failed = false
  private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var duplicate: Bool {
    names.contains { $0.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label(source, systemImage: "waveform").font(.headline)
      Text(range.joined(separator: " – ")).font(.caption.monospacedDigit()).foregroundStyle(
        .secondary)
      HStack {
        Button {
          if playing {
            audio.pause()
          } else {
            if position >= audio.duration { position = 0 }
            audio.currentTime = position
            failed = !audio.play()
            previewed = !failed
          }
          playing = audio.isPlaying
        } label: {
          Label(
            playing ? (ja ? "一時停止" : "Pause") : (ja ? "試聴" : "Play"),
            systemImage: playing ? "pause.fill" : "play.fill")
        }
        Slider(
          value: Binding(
            get: { position },
            set: {
              position = $0
              audio.currentTime = $0
            }),
          in: 0...audio.duration
        )
        .accessibilityLabel(ja ? "再生位置" : "Position")
        Text(String(format: "%.1f / %.1f s", position, audio.duration)).monospacedDigit()
      }
      .onReceive(Timer.publish(every: 0.1, on: .main, in: .modalPanel).autoconnect()) { _ in
        if playing {
          playing = audio.isPlaying
          position = playing ? audio.currentTime : audio.duration
        }
      }
      TextField(ja ? "表示名" : "Display name", text: $name).textFieldStyle(.roundedBorder)
      Group {
        if failed {
          Text(ja ? "再生できませんでした" : "Playback failed").foregroundStyle(.red)
        } else if duplicate {
          Text(
            ja
              ? "同じ名前が登録済みです。別の話者として追加します。"
              : "This name exists. Saving will add a separate speaker."
          ).foregroundStyle(.orange)
        } else {
          Text(ja ? "試聴して、話者と音質を確認してください。" : "Play the sample to check the voice and quality.")
        }
      }.font(.callout).frame(height: 24)
      Text(
        ja
          ? "この音声を話者の参照用に無期限で保存します。保存の許可がある場合のみ登録してください。"
          : "This reference is kept indefinitely. Register only if you have permission to keep this voice sample."
      )
      .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button(ja ? "キャンセル" : "Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
        Button(ja ? "登録する" : "Register") { finish(trimmed) }
          .buttonStyle(.borderedProminent)
          .disabled(
            !previewed || trimmed.isEmpty || trimmed.unicodeScalars.count > 100
              || trimmed.rangeOfCharacter(from: .controlCharacters) != nil)
      }
    }.padding(22).frame(width: 500).fixedSize()
  }
}
