import AVFoundation
import AppKit
import CoreAudio
import ServiceManagement
import SwiftUI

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
final class Agent: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate,
  NSMenuItemValidation
{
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
  private lazy var recorder = Recorder(cli: LibraryCLI(url: cli))
  private var status: Object {
    get { recorder.status }
    set { recorder.status = newValue }
  }
  private var drafts: NSWindow?
  private let navigation = SettingsNavigation()
  private weak var liveDrafts: NSMenuItem?
  private weak var liveUsage: NSMenuItem?
  private weak var livePause: NSMenuItem?
  private var library: NSWindow?
  private lazy var player = Playback(cli: LibraryCLI(url: cli))
  private var openOnReady = false
  private var settings: NSWindow?
  private var quitting = false
  private var isOpen = false
  private var lastDiscovery = Date.distantPast
  private var config: Object { recorder.config }
  private var ja: Bool { recorder.ja }
  private func tr(_ en: String, _ jp: String) -> String { ja ? jp : en }

  func applicationDidFinishLaunching(_ notification: Notification) {
    recorder.settings = { [weak self] in self?.showSettings() }
    recorder.diagnostic = { [weak self] in self?.showSettings(diagnostics: true) }
    recorder.showDrafts = { [weak self] in self?.showDrafts() }
    let event = NSAppleEventManager.shared().currentAppleEvent
    openOnReady =
      event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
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
      RunLoop.main.perform(inModes: [.default, .eventTracking]) {
        MainActor.assumeIsolated { self?.receive(chunk) }
      }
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
        self.serviceStopped(info)
      }
    }
    do { try service.run() } catch {
      serviceStopped(error.localizedDescription)
    }
  }

  private func serviceStopped(_ message: String) {
    status = ["state": "error"]
    recorder.report(message)
    refresh()
    // Complete a manual launch even if the service never published a status.
    // Login launches and later service exits must not activate the library.
    if openOnReady { showLibrary() }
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
        let previousPaths = status["paths"] as? [String: String]
        status = value
        if previousPaths != nil && previousPaths != status["paths"] as? [String: String] {
          player.close()
          NotificationCenter.default.post(name: LibraryWindow.refresh, object: nil)
        }
        refresh()
        if openOnReady || (library != nil && previousLanguage != ja) { showLibrary(reload: true) }
      } else if event["event"] as? String == "speakers_changed" {
        NotificationCenter.default.post(name: LibraryWindow.refresh, object: nil)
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
        recorder.report(error.localizedDescription)
        return false
      }
    }
    return true
  }

  private func sourceName(_ src: String) -> String { recorder.sourceName(src) }
  private func sourceState(_ state: String) -> String { recorder.sourceState(state) }
  private func title() -> (String, String) { recorder.title() }
  private func refresh() {
    let (icon, name) = title()
    item.button?.image = NSImage(systemSymbolName: icon, accessibilityDescription: name)
    item.button?.toolTip = "Agent Listen · \(name)"
    if menu.items.isEmpty { buildMenu() }
    if isOpen {
      menu.items.first?.title = "Agent Listen  ·  " + name
      liveUsage?.title = tr("Storage", "使用容量") + "   " + recorder.capacity
      liveDrafts?.title = tr("Local drafts", "下書き") + "  ·  " + recorder.draftLabel
      livePause?.title = recorder.transportTitle
      livePause?.representedObject = [recorder.transport]
    }
  }
  func menuWillOpen(_ menu: NSMenu) {
    isOpen = true
    buildMenu()
    if Date().timeIntervalSince(lastDiscovery) > 10 {
      lastDiscovery = Date()
      Task {
        do {
          try await recorder.discover()
          if isOpen { buildMenu() }
        } catch { recorder.report(error.localizedDescription) }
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
    if let reason = recorder.failure {
      add(menu, String(reason.prefix(80)), ["@doctor"])
    }
    liveDrafts = add(menu, tr("Local drafts", "下書き") + "  ·  " + recorder.draftLabel, ["@drafts"])
    liveDrafts?.keyEquivalent = "d"
    if enabled && recorder.failed > 0 {
      add(menu, tr("Retry failed drafts", "下書きを再試行") + " (\(recorder.failed))", ["retry"])
    }
    menu.addItem(.separator())
    livePause = add(menu, recorder.transportTitle, [recorder.transport])
    if !recorder.paused {
      let p = sub(tr("Pause for", "時間を指定して停止"))
      for n in [5, 15, 30, 60] {
        add(p, "\(n) " + tr("minutes", "分"), ["pause", "--for", "\(n)m"])
      }

    }
    let sources = config["sources"] as? [String] ?? []
    let s = sub(tr("Recording sources", "録音対象"))
    var names = recorder.apps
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
    liveUsage = add(menu, tr("Storage", "使用容量") + "   " + recorder.capacity)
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
  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    guard let command = (item.representedObject as? [String])?.first,
      !command.hasPrefix("@")
    else { return true }
    return recorder.canPerform(command)
  }

  @objc private func action(_ sender: NSMenuItem) {
    guard let args = sender.representedObject as? [String] else { return }
    switch args.first {
    case "@quit": NSApp.terminate(nil)
    case "@library": showLibrary()
    case "@settings": showSettings()
    case "@doctor": showSettings(diagnostics: true)
    case "@drafts": showDrafts()
    default: recorder.perform(args)
    }
  }

  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow else { return }
    if window === library {
      player.close()
      library = nil
    } else if window === drafts {
      if player.sampling?.hasPrefix("draft:") == true { player.stopSample() }
      drafts = nil
    } else if window === settings {
      settings = nil
    }
  }

  private func showLibrary(reload: Bool = false) {
    openOnReady = false
    if let library, !reload {
      NSApp.activate(ignoringOtherApps: true)
      library.makeKeyAndOrderFront(nil)
      return
    }
    let panel =
      library
      ?? LibraryWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
        styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered,
        defer: false)
    panel.identifier = NSUserInterfaceItemIdentifier("Library")
    panel.delegate = self
    panel.isReleasedWhenClosed = false
    panel.title = tr("Agent Listen Library", "Agent Listen ライブラリ")
    panel.contentView = NSHostingView(
      rootView: Viewer(
        player: player, recorder: recorder, ja: ja))
    if library == nil {
      panel.center()
      panel.setFrameAutosaveName("AgentListenLibrary")
      library = panel
      NSApp.activate(ignoringOtherApps: true)
      panel.makeKeyAndOrderFront(nil)
    }
  }

  private func showDrafts() {
    NSApp.activate(ignoringOtherApps: true)
    if let drafts {
      drafts.makeKeyAndOrderFront(nil)
      return
    }
    let panel = LibraryWindow(
      contentRect: NSRect(x: 0, y: 0, width: 820, height: 640),
      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false
    )
    panel.title = tr("Agent Listen · Local drafts", "Agent Listen · 下書きを確認")
    panel.isReleasedWhenClosed = false
    panel.delegate = self
    panel.contentView = NSHostingView(
      rootView: LocalDrafts(recorder: recorder, player: player) {
        [weak panel] in panel?.close()
      })
    panel.center()
    panel.setFrameAutosaveName("AgentListenDrafts")
    drafts = panel
    panel.makeKeyAndOrderFront(nil)
  }

  private func showSettings(diagnostics: Bool = false) {
    NSApp.activate(ignoringOtherApps: true)
    if diagnostics || config.isEmpty { navigation.page = .diagnostics }
    if let settings, settings.isVisible {
      settings.makeKeyAndOrderFront(nil)
      return
    }
    if !diagnostics && !config.isEmpty { navigation.page = .general }
    let panel = LibraryWindow(
      contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.delegate = self
    panel.title = tr("Agent Listen Settings", "Agent Listen 設定")
    panel.contentView = NSHostingView(
      rootView: Preferences(recorder: recorder, navigation: navigation) {
        [weak panel] in panel?.close()
      })
    panel.center()
    settings = panel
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
