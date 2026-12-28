import SwiftUI

struct DraftRow: Decodable, Identifiable, Equatable {
  let id, draft, source, status, text: String
  let start_ms, end_ms, preview_end: Int
  let available: Bool
  struct Part: Decodable, Equatable {
    let start_ms, end_ms: Int
  }
  let parts: [Part]?
  // The CLI uses draft ID + first segment index as the stable row identity.
  // A pending draft and its first paragraph share it. Timing may change on
  // refresh, but a playing or paused preview retains its original WAV.
  var sampleID: String { "draft:" + id }
  func request(_ part: Part? = nil) -> [String] {
    [
      "draft-audio", "--", draft, String(part?.start_ms ?? start_ms),
      String(part?.end_ms ?? preview_end),
    ]
  }
  func matches(source filter: String, words: [String]) -> Bool {
    (filter.isEmpty || filter == source) && Search.matches(text, words: words)
  }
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
  let words: [String]
  let ja: Bool
  @ObservedObject var player: Playback
  var body: some View {
    let active = player.sampling == row.sampleID
    let playing = active && !player.samplePaused
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        Button {
          if active {
            player.togglePreview()
          } else {
            player.preview(row.sampleID, request: row.request())
          }
        } label: {
          Label(clockText(row.start_ms), systemImage: playing ? "pause.fill" : "play.fill")
            .font(.system(size: 13, weight: .medium).monospacedDigit())
            .foregroundStyle(row.available ? Theme.active : Theme.muted)
        }.buttonStyle(.plain).disabled(!row.available)
          .help(
            active
              ? (ja ? "再生・一時停止" : "Play / pause")
              : row.preview_end < row.end_ms
                ? (ja ? "先頭の2分を再生" : "Play first two minutes") : (ja ? "原音を試聴" : "Play original"))
        if active {
          ToolButton("stop.fill", ja ? "試聴を終了" : "End preview") { player.stopSample() }
        }
        if row.available, let parts = row.parts, parts.count > 1 {
          Menu {
            ForEach(Array(parts.enumerated()), id: \.offset) { i, part in
              Button("\(i + 1)  ·  " + clockText(part.start_ms) + " – " + clockText(part.end_ms)) {
                player.preview(row.sampleID, request: row.request(part))
              }
            }
          } label: {
            Text(ja ? "\(parts.count)区間" : "\(parts.count) segments").font(Theme.small)
          }.menuStyle(.borderlessButton).fixedSize().help(
            ja ? "区間ごとに試聴" : "Preview individual segments")
        }
        Text(source).font(Theme.small).foregroundStyle(Theme.muted).lineLimit(1)
        Spacer()
        Badge(title: row.label(ja), tone: row.tone)
        if !row.available { Badge(title: ja ? "原音期限切れ" : "Audio expired", tone: .warning) }
      }
      if !row.text.isEmpty {
        Search.highlighted(row.text, words).font(.system(size: 15)).lineSpacing(5).textSelection(
          .enabled
        )
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      if player.failedSample == row.sampleID && row.available {
        InlineNotice(
          message: ja ? "原音が期限切れか、読み込めません。" : "The audio expired or could not be read.",
          ja: ja, retry: { player.preview(row.sampleID, request: row.request()) })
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
  @ViewState private var query = ""
  @ViewState private var searching = false
  @FocusState private var focus: LibraryFocus?
  @ViewState private var initial = true
  @ViewState private var failed = false
  @ViewState private var revision = 0
  @ViewState private var top: String?
  @ViewState private var following = true
  private var ja: Bool { recorder.ja }
  private func tr(_ en: String, _ jp: String) -> String { recorder.tr(en, jp) }
  private var sources: [String] {
    Set(rows.map(\.source) + recorder.configured + (source.isEmpty ? [] : [source])).sorted()
  }
  private func find() {
    searching = true
    focus = .find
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
        if rows != data { rows = data }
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
    let words = Search.words(query)
    let visible = rows.filter { $0.matches(source: source, words: words) }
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
        Button(action: find) {
          HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
            KeyHint("⌘F")
          }
        }.buttonStyle(ControlStyle(kind: .quiet)).accessibilityLabel(tr("Find in drafts", "下書きを検索"))
        Picker(tr("Source", "音源"), selection: $source) {
          Text(tr("All sources", "すべての音源")).tag("")
          ForEach(sources, id: \.self) { key in Text(recorder.sourceName(key)).tag(key) }
        }.labelsHidden().frame(maxWidth: 175)
        ToolButton("arrow.clockwise", tr("Refresh", "再読み込み") + "  ⌘R") { revision += 1 }
      }.readableColumn().padding(.vertical, 20)
      if searching {
        HStack(spacing: 12) {
          SearchBox(
            label: tr("Filter drafts by keyword", "下書きをキーワードで絞り込み"), query: $query, focus: $focus,
            target: .find
          )
          .onAppear { focus = .find }
          Text(tr("\(visible.count) results", "\(visible.count)件")).font(Theme.small)
            .foregroundStyle(Theme.muted)
          ToolButton("xmark", tr("Close search", "検索を閉じる") + "  Esc") { closeSearch() }
        }.readableColumn().padding(.bottom, 12)
      }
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
      timeline(visible, words: words)
    }.frame(minWidth: 650, minHeight: 420).themed()
      .task(id: revision) { await load() }
      .onDisappear { stopPreview() }
      .background(
        WindowCommands { key in
          switch key {
          case .escape: if searching { closeSearch() } else { close() }
          case .find: find()
          case .enter where focus == .find: focus = nil
          case .reload: revision += 1
          case .play, .space:
            if player.sampling?.hasPrefix("draft:") == true {
              player.togglePreview()
            } else if key == .play && (player.recording != nil || player.sampling != nil) {
              player.toggle()
            } else {
              return false
            }
          case .settings: recorder.settings()
          default: return false
          }
          return true
        })
  }

  private func closeSearch() {
    query = ""
    focus = nil
    searching = false
  }

  private func timeline(_ visible: [DraftRow], words: [String]) -> some View {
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
              DraftLine(
                row: row, source: recorder.sourceName(row.source), words: words, ja: ja,
                player: player)
            }.id(row.id)
          }
          Color.clear.frame(height: 16).id("latest")
        }.scrollTargetLayout().readableColumn()
      }
      .scrollPosition(id: $top, anchor: .top)
      .defaultScrollAnchor(.bottom, for: .initialOffset)
      // Only pin size changes while reading the end. Otherwise SwiftUI keeps
      // the upper row's identity stable as older rows expire or new ones arrive.
      .defaultScrollAnchor(following ? .bottom : nil, for: .sizeChanges)
      .onScrollGeometryChange(for: Bool.self) { geometry in
        geometry.contentSize.height - geometry.visibleRect.maxY < 42
      } action: { _, isNear in
        following = isNear
      }
      .onChange(of: visible) {
        if let id = player.sampling, id.hasPrefix("draft:"),
          !visible.contains(where: { $0.sampleID == id && $0.available })
        {
          stopPreview()
        }
      }
      .onChange(of: source) { latest(proxy) }
      .onChange(of: words) { latest(proxy) }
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
        } else if visible.isEmpty && !words.isEmpty && !failed {
          ContentUnavailableView(
            tr("No matching drafts", "一致する下書きがありません"), systemImage: "magnifyingglass")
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
