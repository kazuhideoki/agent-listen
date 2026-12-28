import AVFoundation
import SwiftUI

enum SettingsPage: Int, CaseIterable {
  case general, recording, storage, listening, diagnostics
  func label(_ ja: Bool) -> String {
    let labels =
      ja
      ? ["一般", "録音と下書き", "保存先", "聴取", "診断"]
      : ["General", "Recording", "Storage", "Listening", "Diagnostics"]
    return labels[rawValue]
  }
  var icon: String { ["gearshape", "waveform", "folder", "headphones", "stethoscope"][rawValue] }
}

@MainActor final class SettingsNavigation: ObservableObject {
  @Published var page = SettingsPage.general
}

// Keep the recorder's last snapshot as the compare-and-swap baseline. Merge
// independent edits per field and per source, never replacing a newer list.
struct SettingsForm {
  private(set) var previous: Object = [:]
  var values: [String: String] = [:]
  var sources: [String] = []
  var transcription = false
  private(set) var conflicts: Set<String> = []

  private static let strings = ["language", "locale", "model"]
  private static let numbers = ["retention_days", "max_gb"]
  static let folders = ["data", "recordings", "drafts", "snapshots", "notes", "speakers", "cache"]

  private static func fields(_ config: Object) -> [String: String] {
    let paths = config["paths"] as? [String: String] ?? [:]
    var fields: [String: String] = [:]
    for key in folders { fields[key + "_dir"] = paths[key + "_dir"] ?? "" }
    for key in strings + numbers { fields[key] = text(config[key]) }
    return fields
  }

  mutating func update(_ current: Object) {
    guard !current.isEmpty, !(previous as NSDictionary).isEqual(to: current) else { return }
    let old = Self.fields(previous)
    for (key, value) in Self.fields(current) {
      if previous.isEmpty || values[key] == old[key] || values[key] == value {
        values[key] = value
        conflicts.remove(key)
      } else if value != old[key] {
        conflicts.insert(key)
      }
    }
    let oldSources = Set(previous["sources"] as? [String] ?? [])
    let latest = current["sources"] as? [String] ?? []
    let removed = oldSources.subtracting(sources)
    sources =
      latest.filter { !removed.contains($0) }
      + sources.filter { !oldSources.contains($0) && !latest.contains($0) }
    if previous.isEmpty || (previous["transcription"] as? Bool) == transcription {
      transcription = current["transcription"] as? Bool == true
    }
    previous = current
  }

  mutating func resolve(keepEdits: Bool) {
    if !keepEdits {
      let latest = Self.fields(previous)
      for key in conflicts { values[key] = latest[key] }
    }
    conflicts.removeAll()
  }

  var request: Data? {
    guard !previous.isEmpty, conflicts.isEmpty else { return nil }
    var next = previous
    for key in Self.strings { next[key] = values[key] }
    for key in Self.numbers { next[key] = Int(values[key] ?? "") ?? 0 }
    var paths: [String: String] = [:]
    for key in Self.folders { paths[key + "_dir"] = values[key + "_dir"] ?? "" }
    next["paths"] = paths
    next["sources"] = sources
    next["transcription"] = transcription
    return json(["previous": previous, "next": next])
  }
}

struct Preferences: View {
  @ObservedObject var recorder: Recorder
  @ObservedObject var navigation: SettingsNavigation
  private var paths: Object { recorder.status["paths"] as? Object ?? [:] }
  private var ja: Bool { recorder.ja }
  let close: () -> Void
  @ViewState private var form = SettingsForm()
  @ViewState private var numbers = false
  @ViewState private var saving = false
  @ViewState private var error: String?
  @ViewState private var discoveryError: String?
  @ViewState private var revision = 0
  @ViewState private var report: Object?
  @ViewState private var doctorError: String?
  private func tr(_ en: String, _ jp: String) -> String { ja ? jp : en }
  private func binding(_ key: String) -> Binding<String> {
    Binding(get: { form.values[key] ?? "" }, set: { form.values[key] = $0 })
  }
  private func save() {
    guard !saving, !recorder.config.isEmpty else { return }
    form.update(recorder.config)
    guard let data = form.request else { return }
    saving = true
    error = nil
    Task {
      defer { saving = false }
      do {
        _ = try await recorder.cli.command(["config", "apply"], input: data)
        close()
      } catch is CancellationError {
        self.error = tr("Changes were not applied.", "変更は適用されませんでした。")
      } catch {
        self.error = error.localizedDescription
      }
    }
  }

  var body: some View {
    HStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        Text(tr("Settings", "設定")).font(.system(size: 18, weight: .semibold)).padding(.leading, 10)
          .padding(.bottom, 14)
        ForEach(SettingsPage.allCases, id: \.self) { page in
          let selected = navigation.page == page
          Button {
            navigation.page = page
          } label: {
            HStack(spacing: 10) {
              Image(systemName: page.icon).frame(width: 24).opacity(numbers ? 0 : 1)
                .overlay { if numbers { KeyHint("⌘\(page.rawValue + 1)") } }
              Text(page.label(ja)).font(.system(size: 14, weight: selected ? .semibold : .regular))
              Spacer()
            }.padding(.horizontal, 10).frame(height: 38)
              .foregroundStyle(selected ? Theme.active : Theme.text)
              .background(
                selected ? Theme.selection : Color.clear, in: RoundedRectangle(cornerRadius: 8)
              )
              .contentShape(Rectangle())
          }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
        }
        Spacer()
        Badge(title: recorder.title().1, tone: recorder.tone).padding(.horizontal, 6)
      }.padding(.vertical, 24).padding(.horizontal, 12).frame(width: 176).background(Theme.sidebar)
      Rectangle().fill(Theme.line).frame(width: 1)
      VStack(spacing: 0) {
        ScrollView {
          VStack(alignment: .leading, spacing: 24) {
            Text(navigation.page.label(ja)).font(Theme.heading)
            switch navigation.page {
            case .general: general
            case .recording: recording
            case .storage: storage
            case .listening: listening
            case .diagnostics: diagnostics
            }
          }.frame(maxWidth: .infinity, alignment: .leading).padding(26)
        }.id(navigation.page)
          .disabled(recorder.config.isEmpty && navigation.page != .diagnostics)
        if !form.conflicts.isEmpty {
          HStack {
            Text(
              tr("Also changed elsewhere", "ほかの操作で変更されました") + "  "
                + form.conflicts.sorted().joined(separator: ", ")
            )
            .font(Theme.small).foregroundStyle(Theme.warning)
            Spacer()
            Button(tr("Use latest", "最新の値を使う")) { form.resolve(keepEdits: false) }
            Button(tr("Keep edits", "編集を残す")) { form.resolve(keepEdits: true) }
          }.buttonStyle(ControlStyle()).padding(12).background(Theme.warningSurface)
        }
        if let error {
          InlineNotice(message: error, ja: ja, retry: save, dismiss: { self.error = nil }).padding(
            12)
        }
        Rectangle().fill(Theme.line).frame(height: 1)
        HStack(spacing: 10) {
          if saving { ProgressView().controlSize(.small) }
          Spacer()
          Button(tr("Cancel", "キャンセル"), action: close).buttonStyle(ControlStyle())
          Button(tr("Save", "保存"), action: save).buttonStyle(ControlStyle(kind: .primary))
            .disabled(recorder.config.isEmpty || !form.conflicts.isEmpty).keyboardShortcut(
              .defaultAction)
        }.padding(.horizontal, 24).frame(height: 64)
      }
    }.frame(width: 760, height: 560).themed().disabled(saving)
      .onChange(of: recorder.config as NSDictionary, initial: true) {
        form.update(recorder.config)
      }
      .background(
        WindowCommands { key in
          switch key {
          case .escape: if !saving { close() }
          case .drafts: recorder.showDrafts()
          case .hints(let show): numbers = show
          case .number(let index):
            if let page = SettingsPage(rawValue: index) { navigation.page = page }
          case .reload: revision += 1
          default: return false
          }
          return true
        })
  }

  private func section<Content: View>(_ name: String, @ViewBuilder _ content: () -> Content)
    -> some View
  {
    VStack(alignment: .leading, spacing: 12) {
      Text(name).font(Theme.section)
      VStack(alignment: .leading, spacing: 0, content: content).frame(
        maxWidth: .infinity, alignment: .leading
      ).panel()
    }
  }

  private func row<Control: View>(
    _ label: String, _ hint: String = "", @ViewBuilder control: () -> Control
  ) -> some View {
    HStack(spacing: 16) {
      VStack(alignment: .leading, spacing: 5) {
        Text(label).font(.system(size: 14, weight: .medium)).textSelection(.enabled)
        if !hint.isEmpty {
          Text(hint).font(Theme.small).foregroundStyle(Theme.muted)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
      }
      Spacer(minLength: 0)
      control()
    }.padding(14)
  }
  private var line: some View {
    Rectangle().fill(Theme.line).frame(height: 1).padding(.horizontal, 14)
  }
  private func input(_ key: String, _ label: String, width: CGFloat = 110) -> some View {
    TextField("", text: binding(key)).fieldStyle().frame(width: width).accessibilityLabel(label)
  }
  private var general: some View {
    Group {
      section(tr("Appearance", "表示")) {
        row(tr("Language", "表示言語"), tr("Appearance follows macOS.", "ライトとダークはmacOSの外観に合わせます。")) {
          Picker(tr("Language", "表示言語"), selection: binding("language")) {
            Text(tr("System", "システム")).tag("system")
            Text("English").tag("en")
            Text("日本語").tag("ja")
          }.labelsHidden().frame(width: 138)
        }
      }
      section(tr("Rolling recordings", "常時録音")) {
        row(tr("Retention (days)", "保持日数"), tr("1–3,650 days", "1〜3,650日")) {
          input("retention_days", tr("Days", "日数"))
        }
        line
        row(tr("Maximum size (GB)", "容量上限 (GB)"), tr("In use", "使用容量") + "  " + recorder.capacity) {
          input("max_gb", tr("Maximum size", "容量上限"))
        }
      }
      Text(
        tr(
          "Lower limits can remove older recordings immediately. Saved audio and notes are kept.",
          "上限を下げると古い録音がすぐに削除される場合があります。保存音声とメモは残ります。")
      )
      .font(Theme.small).foregroundStyle(Theme.muted)
    }
  }

  private var sourceKeys: [String] {
    let keys = Set(recorder.apps.keys).union(form.sources).union(recorder.configured).subtracting([
      "microphone"
    ])
    return ["microphone"]
      + keys.sorted {
        recorder.sourceName($0).localizedStandardCompare(recorder.sourceName($1))
          == .orderedAscending
      }
  }
  private var recording: some View {
    VStack(alignment: .leading, spacing: 22) {
      section(tr("Local drafts", "ローカル下書き")) {
        row(
          tr("Transcribe on this Mac", "このMacで下書きを作成"),
          tr(
            "Apple Speech may download language assets on first use.",
            "初回はApple Speechの言語データをダウンロードする場合があります。")
        ) {
          Toggle(tr("Local transcription", "下書き"), isOn: $form.transcription).labelsHidden()
            .toggleStyle(TrackSwitch())
        }
        line
        row(tr("Speech locale", "認識言語"), "ja-JP / en-US") { input("locale", tr("Locale", "認識言語")) }
        line
        row(tr("Last 12 hours", "直近12時間")) {
          Button(tr("Local drafts", "下書きを確認")) { recorder.showDrafts() }.buttonStyle(ControlStyle())
        }
      }
      HStack {
        Text(tr("Recording sources", "録音対象")).font(Theme.section)
        Spacer()
        ToolButton("arrow.clockwise", tr("Find applications", "アプリを再取得")) { revision += 1 }
      }
      Text(
        tr(
          "Save to apply changes. An app can include audio from other tabs or calls.",
          "変更は保存時に反映されます。アプリには別のタブや通話の音声も含まれる場合があります。")
      )
      .font(Theme.small).foregroundStyle(Theme.muted)
      if let discoveryError {
        InlineNotice(message: discoveryError, ja: ja, retry: { revision += 1 })
      }
      VStack(spacing: 0) {
        ForEach(sourceKeys, id: \.self) { key in
          if key != "microphone" { line }
          row(
            recorder.sourceName(key),
            key == "microphone" ? "" : String(key.dropFirst("application:".count))
          ) {
            if let state = recorder.states[key] {
              Badge(title: recorder.sourceState(state), tone: recorder.sourceTone(state))
            }
            Toggle(
              recorder.sourceName(key),
              isOn: Binding(
                get: { form.sources.contains(key) },
                set: { enabled in
                  if enabled && !form.sources.contains(key) { form.sources.append(key) }
                  if !enabled { form.sources.removeAll { $0 == key } }
                })
            ).labelsHidden().toggleStyle(TrackSwitch())
          }
        }
      }.panel()
    }.task(id: revision) {
      do {
        try await recorder.discover()
        discoveryError = nil
      } catch { if !Task.isCancelled { discoveryError = error.localizedDescription } }
    }
  }

  private var storage: some View {
    let labels =
      ja
      ? ["基本", "録音", "下書き", "保存音声", "メモ", "話者音声", "キャッシュ"]
      : ["Base", "Recordings", "Drafts", "Saved audio", "Notes", "Voice samples", "Cache"]
    return VStack(alignment: .leading, spacing: 16) {
      Text(
        tr(
          "Blank fields inherit defaults. Choose private folders. Existing files stay in place.",
          "空欄は既定値を使用します。所有者専用のフォルダを選んでください。既存のデータは移動しません。")
      )
      .foregroundStyle(Theme.muted).font(.system(size: 13)).fixedSize(
        horizontal: false, vertical: true)
      ForEach(Array(SettingsForm.folders.enumerated()), id: \.offset) { i, key in
        let field = key + "_dir"
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text(labels[i]).font(Theme.section)
            Spacer()
            ToolButton("folder", tr("Choose folder", "フォルダを選択")) { choose(field) }
          }
          if let path = paths[key] as? String {
            Text(tr("Current", "現在") + "  " + path).font(Theme.small.monospaced())
              .textSelection(.enabled).foregroundStyle(Theme.muted).fixedSize(
                horizontal: false, vertical: true)
          }
          TextField(tr("Default", "既定値"), text: binding(field), axis: .vertical)
            .font(.system(size: 13, design: .monospaced)).fieldStyle().accessibilityLabel(labels[i])
        }.padding(14).panel()
      }
    }
  }

  private func choose(_ key: String) {
    guard let window = NSApp.keyWindow else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.beginSheetModal(for: window) { response in
      if response == .OK { form.values[key] = panel.url?.path }
    }
  }

  private var listening: some View {
    Group {
      section(tr("Delegated listening", "委譲聴取")) {
        row(tr("Codex model", "Codexモデル")) { input("model", tr("Model", "モデル"), width: 270) }
      }
      Text(
        tr(
          "Direct listening uses the active session. Delegated listening needs an authenticated Codex CLI with audio support.",
          "直接聴取には現在のセッションを使います。委譲には音声入力に対応した認証済みのCodex CLIが必要です。"))
      section(tr("What leaves this Mac", "モデルに渡る情報")) {
        Text(
          tr(
            "Recording and indexing run locally. Queries can send draft excerpts, notes, audio, selected speaker references and glossary terms to a model. Only process authorized material.",
            "録音と下書き作成はローカルで行います。検索・聴取時には下書きの抜粋、メモ、原音、選んだ話者音声、用語がモデルに渡ります。許可された範囲で利用してください。")
        )
        .lineSpacing(5).padding(16)
      }
    }
  }

  private var diagnostics: some View {
    VStack(alignment: .leading, spacing: 16) {
      RecorderNotice(recorder: recorder)
      if let error = recorder.status["maintenance_error"] as? String {
        InlineNotice(message: error, ja: ja, retry: { revision += 1 })
      }
      if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
        InlineNotice(
          message: tr(
            "Allow microphone access in System Settings → Privacy & Security.",
            "システム設定の「プライバシーとセキュリティ」でマイクを許可してください。"), ja: ja)
      }
      if let doctorError { InlineNotice(message: doctorError, ja: ja, retry: { revision += 1 }) }
      if let report {
        section("Agent Listen  " + text(report["version"])) {
          ForEach(recorder.states.keys.sorted(), id: \.self) { key in
            let state = recorder.states[key] ?? "starting"
            row(recorder.sourceName(key)) {
              Badge(title: recorder.sourceState(state), tone: recorder.sourceTone(state))
            }
          }
          row(tr("Last recording", "直近の録音")) {
            Text((report["storage"] as? Object)?["latest"] as? String ?? "—").font(Theme.small)
          }
          line
          row(tr("Drafts", "下書き")) {
            Text(
              tr("Pending", "待機") + " \(recorder.pending)   " + tr("Failed", "失敗")
                + " \(recorder.failed)")
          }
          ForEach(["speech_worker", "codex"], id: \.self) { key in
            let ok = report[key] as? Bool == true
            line
            row(key == "codex" ? "Codex CLI" : "Apple Speech") {
              Badge(
                title: ok ? tr("Available", "利用可能") : tr("Not found", "未検出"),
                tone: ok ? .active : .neutral)
            }
          }
        }
      } else if doctorError == nil {
        ProgressView()
      }
      HStack {
        Text("agent-listen doctor").font(Theme.small.monospaced()).textSelection(.enabled)
        Spacer()
        Button(tr("Run again", "再診断")) { revision += 1 }.buttonStyle(ControlStyle())
      }
    }.task(id: revision) {
      do {
        let result = try await recorder.cli.command(["doctor"])
        try Task.checkCancellation()
        report = result as? Object
        doctorError = (report?["status"] as? Object)?["error"] as? String
      } catch { if !Task.isCancelled { doctorError = error.localizedDescription } }
    }
  }
}
