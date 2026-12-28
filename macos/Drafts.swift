import SwiftUI

struct DraftRow: Decodable, Identifiable, Equatable {
  let id, draft, source, status, text: String
  let start_ms, end_ms, preview_end: Int
  let available: Bool
  var sampleID: String { "draft:" + id }
  var request: [String] { ["draft-audio", "--", draft, String(start_ms), String(preview_end)] }
  func label(_ ja: Bool) -> String {
    switch status {
    case "ready": return ja ? "作成済み" : "Ready"
    case "pending": return ja ? "作成待ち" : "Pending"
    case "failed": return ja ? "失敗" : "Failed"
    case "silence": return ja ? "無音" : "Silence"
    case "empty": return ja ? "発話なし" : "No speech"
    case "missing": return ja ? "音声なし" : "Missing"
    case "deferred": return ja ? "保留" : "Deferred"
    default: return status
    }
  }
  var tone: Badge.Tone {
    switch status {
    case "ready": return .active
    case "failed": return .error
    case "missing": return .warning
    default: return .neutral
    }
  }
}

private struct DraftLine: View {
  let row: DraftRow
  let source: String
  let ja: Bool
  @ObservedObject var player: Playback
  var body: some View {
    let active = player.sampling == row.sampleID
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        Button {
          player.preview(row.sampleID, request: row.request)
        } label: {
          Label(clockText(row.start_ms), systemImage: active ? "stop.fill" : "play.fill")
            .font(.system(size: 13, weight: .medium).monospacedDigit())
            .foregroundStyle(row.available ? Theme.active : Theme.muted)
        }.buttonStyle(.plain).disabled(!row.available)
          .help(
            row.preview_end < row.end_ms
              ? (ja ? "先頭の2分を再生" : "Play first two minutes") : (ja ? "原音を試聴" : "Play original"))
        Text(source).font(Theme.small).foregroundStyle(Theme.muted).lineLimit(1)
        Spacer()
        Badge(title: row.label(ja), tone: row.tone)
        if !row.available { Badge(title: ja ? "原音期限切れ" : "Audio expired", tone: .warning) }
      }
      if !row.text.isEmpty {
        Text(row.text).font(.system(size: 15)).lineSpacing(5).textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      if player.failedSample == row.sampleID && row.available {
        InlineNotice(
          message: ja ? "原音が期限切れか、読み込めません。" : "The audio expired or could not be read.",
          ja: ja, retry: { player.preview(row.sampleID, request: row.request) })
      }
    }.padding(.vertical, 14).padding(.horizontal, 12)
      .background(active ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 8))
      .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
  }
}

struct LocalDrafts: View {
  @ObservedObject var recorder: Recorder
  let player: Playback
  let close: () -> Void
  @ViewState private var rows: [DraftRow] = []
  @ViewState private var source = ""
  @ViewState private var initial = true
  @ViewState private var failed = false
  @ViewState private var revision = 0
  @ViewState private var nearBottom = true
  @ViewState private var top: String?
  @ViewState private var following = true
  @ViewState private var refreshing = false
  private var ja: Bool { recorder.ja }
  private func tr(_ en: String, _ jp: String) -> String { recorder.tr(en, jp) }
  private var sources: [String] {
    Set(rows.map(\.source) + recorder.configured + (source.isEmpty ? [] : [source])).sorted()
  }
  private func stopPreview() {
    if player.sampling?.hasPrefix("draft:") == true { player.stopSample() }
  }
  private func latest(_ proxy: ScrollViewProxy) {
    following = true
    DispatchQueue.main.async { proxy.scrollTo("latest", anchor: .bottom) }
  }
  private func load() async {
    while !Task.isCancelled {
      do {
        let data: [DraftRow] = try await recorder.cli.decode(["drafts"])
        try Task.checkCancellation()
        if rows != data {
          // Capture the old viewport before the new rows can change its distance to the end.
          following = initial || nearBottom
          refreshing = true
          rows = data
          if let id = player.sampling, id.hasPrefix("draft:"),
            !data.contains(where: { $0.sampleID == id && $0.available })
          {
            stopPreview()
          }
        }
        failed = false
      } catch {
        if Task.isCancelled { return }
        failed = true
      }
      initial = false
      do { try await Task.sleep(for: .seconds(5)) } catch { return }
    }
  }
  var body: some View {
    VStack(spacing: 0) {
      HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 6) {
          Text(tr("Local drafts", "下書きを確認")).font(Theme.heading)
          Text(
            tr("Last 12 hours · Select a time to hear the original.", "直近12時間 · 時刻を選ぶと原音を試聴できます。")
          )
          .font(Theme.small).foregroundStyle(Theme.muted)
        }
        Spacer()
        Picker(tr("Source", "音源"), selection: $source) {
          Text(tr("All sources", "すべての音源")).tag("")
          ForEach(sources, id: \.self) { key in Text(recorder.sourceName(key)).tag(key) }
        }.labelsHidden().frame(maxWidth: 175)
        ToolButton("arrow.clockwise", tr("Refresh", "再読み込み") + "  ⌘R") { revision += 1 }
      }.readableColumn().padding(.vertical, 20)
      HStack {
        Badge(title: recorder.draftLabel, tone: recorder.draftTone)
        Text(tr("Automatic transcription may be inaccurate.", "自動認識のため誤りを含む場合があります。"))
          .font(Theme.small).foregroundStyle(Theme.muted)
        Spacer()
        if recorder.failed > 0 {
          Button(tr("Retry failed drafts", "失敗した下書きを再試行")) {
            recorder.perform(["retry"]) { revision += 1 }
          }.buttonStyle(ControlStyle()).disabled(recorder.changing)
        }
      }.readableColumn().padding(.bottom, 14)
      RecorderNotice(recorder: recorder).readableColumn()
      if failed {
        InlineNotice(
          message: tr("Could not load drafts.", "下書きを読み込めません。"), ja: ja,
          retry: { revision += 1 }
        ).readableColumn()
      }
      Rectangle().fill(Theme.line).frame(height: 1)
      let visible = source.isEmpty ? rows : rows.filter { $0.source == source }
      timeline(visible)
    }.frame(minWidth: 650, minHeight: 420).themed()
      .task(id: revision) { await load() }
      .onDisappear { stopPreview() }
      .background(
        WindowCommands { key in
          switch key {
          case .escape: close()
          case .reload: revision += 1
          case .play, .space: stopPreview()
          case .settings: recorder.settings()
          default: return false
          }
          return true
        })
  }

  private func timeline(_ visible: [DraftRow]) -> some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(Array(visible.enumerated()), id: \.element.id) { index, row in
            VStack(alignment: .leading, spacing: 0) {
              if index == 0
                || !Calendar.current.isDate(
                  date(visible[index - 1].start_ms), inSameDayAs: date(row.start_ms))
              {
                Text(date(row.start_ms), style: .date).font(Theme.section).padding(.top, 16)
                  .padding(.leading, 12)
              }
              DraftLine(row: row, source: recorder.sourceName(row.source), ja: ja, player: player)
            }.id(row.id)
          }
          Color.clear.frame(height: 16).id("latest")
        }.scrollTargetLayout().readableColumn()
      }
      .scrollPosition(id: $top, anchor: .top)
      .defaultScrollAnchor(.bottom, for: .initialOffset)
      .onScrollGeometryChange(for: Bool.self) { geometry in
        geometry.contentSize.height - geometry.visibleRect.maxY < 42
      } action: { _, isNear in
        nearBottom = isNear
        if !refreshing { following = isNear }
      }
      .onChange(of: rows) {
        if following { latest(proxy) }
        DispatchQueue.main.async { refreshing = false }
      }
      .onChange(of: source) {
        stopPreview()
        latest(proxy)
      }
      .overlay(alignment: .bottom) {
        if !following && !visible.isEmpty {
          Button {
            latest(proxy)
          } label: {
            Label(tr("Jump to latest", "最新へ移動"), systemImage: "arrow.down")
          }.buttonStyle(ControlStyle(kind: .primary)).shadow(
            color: .black.opacity(0.1), radius: 4, y: 2
          )
          .padding(.bottom, 18)
        }
      }
      .overlay {
        if initial {
          ProgressView()
        } else if visible.isEmpty && !failed {
          ContentUnavailableView(
            tr("No drafts in the last 12 hours", "直近12時間の下書きはありません"),
            systemImage: "text.quote",
            description: Text(
              recorder.enabled
                ? tr("Drafts appear after audio is processed.", "録音の処理が終わると表示されます。")
                : tr("Local transcription is off.", "ローカル下書きはオフです。")))
        }
      }
    }
  }
}
