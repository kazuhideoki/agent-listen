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

@MainActor
final class Recorder: ObservableObject {
  let cli: LibraryCLI
  @Published var status = Object()
  @Published var apps: [String: String] = [:]
  private enum Operation { case pause, other }
  private struct Problem {
    let message: String
    let retry: [String]?
  }
  @Published private var problems: [Operation: Problem] = [:]
  @Published private var pendingCommand: String?
  var changing: Bool { pendingCommand != nil }
  var transport: String { paused && pendingCommand != "resume" ? "resume" : "pause" }
  var transportTitle: String {
    if transport == "resume" { return tr("Resume recording", "録音を再開") }
    return paused ? tr("Stay paused", "一時停止を維持") : tr("Pause recording", "録音を一時停止")
  }
  private var installedNames: [String: String] = [:]
  var showDrafts: () -> Void = {}
  var settings: () -> Void = {}
  var diagnostic: () -> Void = {}

  init(cli: LibraryCLI) { self.cli = cli }
  var config: Object { status["config"] as? Object ?? [:] }
  var ja: Bool {
    let selected = config["language"] as? String ?? "system"
    return selected == "ja"
      || (selected == "system" && Locale.preferredLanguages.first?.hasPrefix("ja") == true)
  }
  func tr(_ en: String, _ jp: String) -> String { ja ? jp : en }
  var states: [String: String] { status["sources"] as? [String: String] ?? [:] }
  var configured: [String] { config["sources"] as? [String] ?? [] }
  var paused: Bool { status["state"] as? String == "paused" }
  var enabled: Bool { config["transcription"] as? Bool == true }
  var drafts: Object { status["drafts"] as? Object ?? [:] }
  var pending: Int { drafts["pending"] as? Int ?? 0 }
  var failed: Int { drafts["failed"] as? Int ?? 0 }
  var capacity: String {
    guard let bytes = ((status["storage"] as? Object)?["bytes"] as? NSNumber)?.int64Value else {
      return "—"
    }
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal) + " / "
      + text(config["max_gb"]) + " GB"
  }
  var draftLabel: String {
    if !enabled { return tr("Off", "オフ") }
    if drafts.isEmpty { return tr("Unavailable", "取得できません") }
    if failed > 0 { return tr("Failed", "失敗") + " (\(failed))" }
    if pending > 0 { return tr("Indexing", "作成中") + " (\(pending))" }
    return tr("Up to date", "最新")
  }
  var compactDraftLabel: String {
    if ja { return "下書き " + draftLabel }
    if !enabled { return "Drafts off" }
    if drafts.isEmpty { return "Drafts unavailable" }
    if failed > 0 { return "Drafts · \(failed) failed" }
    if pending > 0 { return "Indexing \(pending)" }
    return "Drafts ready"
  }
  var draftTone: Badge.Tone {
    if !enabled { return .neutral }
    return failed > 0 || drafts.isEmpty ? .warning : .active
  }
  var tone: Badge.Tone {
    if status["maintenance_error"] is String || failure != nil
      || status["state"] as? String == "error"
    {
      return .error
    }
    if states.values.contains(where: { sourceTone($0) == .warning }) { return .warning }
    return states.values.contains("recording") ? .active : .neutral
  }
  func sourceTone(_ state: String) -> Badge.Tone {
    switch state {
    case "recording": return .active
    case "starting", "paused", "waiting_for_app_audio": return .neutral
    default: return .warning
    }
  }
  func sourceName(_ src: String) -> String {
    if src == "microphone" { return tr("Microphone", "マイク") }
    if let name = apps[src] ?? installedNames[src] { return name }
    let id = src.replacingOccurrences(of: "application:", with: "")
    guard src.hasPrefix("application:") else { return id }
    let name =
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map {
        Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
          ?? $0.deletingPathExtension().lastPathComponent
      } ?? id
    installedNames[src] = name
    return name
  }
  func sourceState(_ state: String) -> String {
    switch state {
    case "paused": return tr("Paused", "一時停止中")
    case "starting": return tr("Starting", "起動中")
    case "recording": return tr("Recording", "録音中")
    case "waiting_for_app_audio": return tr("Waiting for app audio", "アプリ音声を待機中")
    case "recording_without_draft_index":
      return tr("Recording · index unavailable", "録音中・下書きに書き込めません")
    case "Audio stream stalled": return tr("No audio input", "音声入力なし")
    default: return state
    }
  }
  func title() -> (String, String) {
    if status["state"] as? String == "degraded",
      states.values.allSatisfy({ sourceTone($0) != .warning })
    {
      return states.values.contains("recording")
        ? ("record.circle.fill", tr("Recording", "録音中"))
        : ("circle.dashed", tr("Waiting", "待機中"))
    }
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

  func discover() async throws {
    let rows = try await cli.command(["sources", "discover"]) as? [Object] ?? []
    var found = [String: String]()
    for row in rows {
      if let key = row["source"] as? String { found[key] = row["name"] as? String }
    }
    apps = found
  }

  // The service accepts a privacy pause even while it is waiting for an
  // approval. A pause must not acquire or release the other command's slot.
  func canPerform(_ command: String) -> Bool { command == "pause" || !changing }

  func perform(_ args: [String], success: (() -> Void)? = nil) {
    guard let command = args.first, canPerform(command) else { return }
    let operation: Operation = command == "pause" ? .pause : .other
    if operation == .other { pendingCommand = command }
    problems[operation] = nil
    Task {
      defer { if operation == .other { pendingCommand = nil } }
      do {
        _ = try await cli.command(args)
        success?()
      } catch is CancellationError {
        // A refused or expired request must not be resubmitted automatically.
      } catch {
        problems[operation] = Problem(message: error.localizedDescription, retry: args)
      }
    }
  }
  // Give pause failures priority without losing a concurrent error or retry.
  private var visibleProblem: Operation { problems[.pause] == nil ? .other : .pause }
  var failure: String? { problems[visibleProblem]?.message }
  var canRetry: Bool { problems[visibleProblem]?.retry?.first.map(canPerform) ?? false }
  func retry() {
    if let args = problems[visibleProblem]?.retry { perform(args) }
  }
  func dismissFailure() { problems[visibleProblem] = nil }
  func report(_ error: String) {
    problems[.other] = Problem(message: error, retry: nil)
  }
}

struct RecorderNotice: View {
  @ObservedObject var recorder: Recorder
  var body: some View {
    if let reason = recorder.failure {
      InlineNotice(
        message: reason, ja: recorder.ja, retry: recorder.canRetry ? { recorder.retry() } : nil,
        dismiss: recorder.dismissFailure)
    }
  }
}

struct StatusEntry: View {
  @ObservedObject var recorder: Recorder
  @Binding var presented: Bool
  @Environment(\.accessibilityReduceMotion) private var reduced
  @ViewState private var pulse = false
  var body: some View {
    let tone = recorder.tone
    let color = tone == .active ? Theme.accent : (tone == .neutral ? Theme.muted : Theme.warning)
    return Button {
      presented.toggle()
    } label: {
      HStack(spacing: 12) {
        ZStack {
          if tone == .active && !reduced {
            Circle().stroke(color, lineWidth: 2).scaleEffect(pulse ? 1.16 : 0.8)
              .opacity(pulse ? 0 : 0.55)
              .onAppear {
                withAnimation(.easeOut(duration: 2.4).repeatForever(autoreverses: false)) {
                  pulse = true
                }
              }
              .onDisappear { pulse = false }
          }
          Circle().fill(color.opacity(0.12))
          Image(
            systemName: tone == .warning || tone == .error
              ? "exclamationmark.triangle.fill" : "waveform"
          )
          .font(.system(size: 17, weight: .semibold)).foregroundStyle(color)
        }.frame(width: 34, height: 34)
        VStack(alignment: .leading, spacing: 3) {
          Text("Agent Listen").font(.system(size: 17, weight: .semibold))
          HStack(spacing: 5) {
            Text(recorder.title().1).foregroundStyle(color)
            Text("·").foregroundStyle(Theme.muted)
            Text(recorder.compactDraftLabel)
              .foregroundStyle(recorder.draftTone == .warning ? Theme.warning : Theme.muted)
          }.font(Theme.small).lineLimit(1).minimumScaleFactor(0.84)
        }
        Spacer(minLength: 0)
        Image(systemName: "chevron.down").font(Theme.small).foregroundStyle(Theme.muted)
      }.padding(.horizontal, 4).frame(height: 52).contentShape(Rectangle())
    }.buttonStyle(.plain).help(recorder.tr("Recording status", "録音状態"))
      .popover(isPresented: $presented, arrowEdge: .bottom) {
        RecorderPanel(recorder: recorder, dismiss: { presented = false })
      }
  }
}

struct RecorderPanel: View {
  @ObservedObject var recorder: Recorder
  let dismiss: () -> Void
  private func tr(_ en: String, _ jp: String) -> String { recorder.tr(en, jp) }
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Text(tr("Recording", "録音状態")).font(Theme.section)
        Spacer()
        Badge(title: recorder.title().1, tone: recorder.tone)
      }
      if let until = recorder.status["paused_until"] as? String {
        Text(tr("Resumes at ", "再開予定 ") + String(until.dropFirst(11).prefix(5)))
          .foregroundStyle(Theme.muted)
      }
      if recorder.configured.isEmpty {
        Text(tr("Choose recording sources in Settings.", "設定で録音対象を選んでください。"))
          .foregroundStyle(Theme.muted)
      } else {
        ScrollView {
          VStack(spacing: 10) {
            ForEach(recorder.configured, id: \.self) { key in
              let state = recorder.states[key] ?? (recorder.paused ? "paused" : "starting")
              HStack {
                Text(recorder.sourceName(key)).lineLimit(2)
                Spacer()
                Badge(title: recorder.sourceState(state), tone: recorder.sourceTone(state))
              }
            }
          }
        }.frame(maxHeight: min(180, CGFloat(recorder.configured.count) * 44))
      }
      HStack {
        Text(tr("Local drafts", "ローカル下書き"))
        Spacer()
        Badge(title: recorder.draftLabel, tone: recorder.draftTone)
      }
      HStack {
        Text(tr("Rolling storage", "録音の使用容量"))
        Spacer()
        Text(recorder.capacity).foregroundStyle(Theme.muted).monospacedDigit()
      }
      if let reason = recorder.status["maintenance_error"] as? String {
        InlineNotice(message: reason, ja: recorder.ja)
      }
      RecorderNotice(recorder: recorder)
      HStack {
        Button(recorder.transportTitle) {
          recorder.perform([recorder.transport])
        }.buttonStyle(ControlStyle(kind: .primary)).disabled(
          !recorder.canPerform(recorder.transport))
        Button(tr("Local drafts", "下書きを確認")) {
          dismiss()
          recorder.showDrafts()
        }.buttonStyle(ControlStyle())
        Spacer()
        ToolButton("stethoscope", tr("Diagnostics", "診断")) {
          dismiss()
          recorder.diagnostic()
        }
        ToolButton("gearshape", tr("Settings", "設定")) {
          dismiss()
          recorder.settings()
        }
      }
    }.padding(20).frame(width: 376).themed()
  }
}
