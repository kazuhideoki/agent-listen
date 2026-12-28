import SwiftUI

@MainActor final class ReaderFind: ObservableObject {
  @Published var query = ""
  @Published var count = 0
  @Published var index = 0
  func move(_ direction: Int) {
    guard count > 0 else { return }
    index = (index + count + direction) % count
  }
  func reset() {
    query = ""
    count = 0
    index = 0
  }
}

struct FindBar: View {
  @ObservedObject var find: ReaderFind
  let ja: Bool
  let focus: FocusState<LibraryFocus?>.Binding
  let close: () -> Void
  var body: some View {
    HStack(spacing: 6) {
      SearchBox(
        label: ja ? "メモ内を検索" : "Find in note", query: $find.query, focus: focus, target: .find)
      Text("\(find.count == 0 ? 0 : find.index+1) / \(find.count)")
        .font(Theme.small.monospacedDigit()).foregroundStyle(Theme.muted)
      ToolButton("chevron.up", (ja ? "前へ" : "Previous") + "  ⌘⇧G") { find.move(-1) }.disabled(
        find.count == 0)
      ToolButton("chevron.down", (ja ? "次へ" : "Next") + "  ⌘G") { find.move(1) }.disabled(
        find.count == 0)
      ToolButton("xmark", (ja ? "閉じる" : "Close") + "  Esc", action: close)
    }.readableColumn().padding(.bottom, 12)
  }
}

struct DetailHeading: View {
  let row: Entry
  let ja: Bool
  let copy: () -> Void
  let actions: () -> Void
  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      if let speaker = row.speaker {
        Initials(id: speaker.id, name: speaker.name, size: 46).padding(.trailing, 6)
      }
      Text(row.title).font(Theme.heading).textSelection(.enabled).lineLimit(3).help(row.title)
        .frame(maxWidth: .infinity, alignment: .leading)
      if row.note != nil {
        ToolButton("doc.on.doc", ja ? "Markdownをコピー" : "Copy Markdown", action: copy)
      }
      Button(action: actions) {
        HStack(spacing: 6) {
          Image(systemName: "ellipsis")
          KeyHint("⌘K")
        }
      }.buttonStyle(ControlStyle(kind: .quiet)).fixedSize().accessibilityLabel(
        ja ? "操作" : "Actions"
      )
      .help(ja ? "項目の操作  ⌘K" : "Item actions  ⌘K")
    }
  }
}

struct PlayControl: View {
  @ObservedObject var player: Playback
  let item: Recording
  let title: String
  let ja: Bool
  var body: some View {
    let active = player.recording?.id == item.id && player.playing && player.sampling == nil
    Button {
      if player.recording?.id == item.id {
        player.toggle()
      } else {
        player.play(item, title: title)
      }
    } label: {
      Label(
        active ? (ja ? "一時停止" : "Pause") : (ja ? "再生" : "Play"),
        systemImage: active ? "pause.fill" : "play.fill")
    }.buttonStyle(ControlStyle(kind: .primary)).fixedSize().help("⌘⌥P")
  }
}

private struct Reading: View {
  @ObservedObject var player: Playback
  let row: Entry
  let memory: ReaderMemory
  let document: MarkdownDocument
  let matches: [NSRange]
  let current: Int?
  var body: some View {
    let playing =
      row.recording != nil && player.recording?.id == row.recording?.id && player.sampling == nil
    ReaderText(
      id: row.id, memory: memory, document: document, matches: matches, current: current,
      playingTime: playing ? player.position : nil
    ) { seconds in
      if let item = row.recording { player.play(item, title: row.title, at: seconds) }
    }
  }
}

struct NoteDetail: View {
  let row: Entry
  let player: Playback
  let ja: Bool
  let revision: Int
  let memory: ReaderMemory
  let heading: DetailHeading
  @ObservedObject var find: ReaderFind
  let finding: Bool
  let filterWords: [String]
  let reload: () -> Void
  @ViewState private var document: MarkdownDocument?
  @ViewState private var failed = false
  @ViewState private var info = false
  @ViewState private var matches: [NSRange] = []
  @ViewState private var generation = 0
  private var words: [String] { finding ? Search.words(find.query) : filterWords }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      heading
      HStack(spacing: 10) {
        if let item = row.recording {
          PlayControl(player: player, item: item, title: row.title, ja: ja)
        }
        VStack(alignment: .leading, spacing: 4) {
          if let ms = row.time {
            Text(
              date(ms).formatted(date: .abbreviated, time: .omitted) + "  ·  "
                + (row.recording.map { clockText($0.start_ms) + " – " + clockText($0.end_ms) }
                  ?? clockText(ms))
            )
            .monospacedDigit()
          }
          Text(row.subtitle).lineLimit(1).help(row.subtitle)
        }.font(Theme.small).foregroundStyle(Theme.muted)
        Spacer(minLength: 0)
        if row.recording?.complete == false { Badge(title: ja ? "欠損あり" : "Gaps", tone: .warning) }
        ToolButton("info.circle", ja ? "詳細情報" : "Details") { info.toggle() }
          .popover(isPresented: $info) { metadata }
      }
      Rectangle().fill(Theme.line).frame(height: 1)
      if failed {
        InlineNotice(message: ja ? "メモを読み込めません。" : "Could not load note.", ja: ja, retry: reload)
      }
      if let document {
        Reading(
          player: player, row: row, memory: memory, document: document, matches: matches,
          current: finding && !matches.isEmpty ? find.index : nil)
      } else if !failed {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        Spacer()
      }
    }.readableColumn()
      .task(id: revision) {
        do {
          let raw: String = try await player.cli.decode(["note", row.key])
          try Task.checkCancellation()
          if document?.raw != raw {
            let title = row.title
            let recording = row.recording
            let rendered = await Task.detached {
              MarkdownDocument(raw, title: title, recording: recording)
            }.value
            try Task.checkCancellation()
            matches = []
            document = rendered
            generation += 1
          }
          failed = false
        } catch { if !Task.isCancelled { failed = true } }
      }
      .task(id: FindRequest(generation: generation, words: words, finding: finding)) {
        guard let document else { return }
        let terms = words
        let result = await Task.detached { Search.ranges(document.body.string, words: terms) }.value
        guard !Task.isCancelled else { return }
        matches = result
        if finding {
          find.count = result.count
          find.index = 0
        }
      }
  }

  private struct FindRequest: Equatable {
    let generation: Int
    let words: [String]
    let finding: Bool
  }
  private var metadata: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        Text(ja ? "詳細情報" : "Details").font(Theme.section)
        Text(row.key)
        if let id = row.note?.snapshot { Text(id) }
        if let item = row.recording {
          Text(item.archived_range.joined(separator: " – "))
          ForEach(item.gaps.indices, id: \.self) { i in
            Text(item.gaps[i].joined(separator: "  ")).foregroundStyle(Theme.warning)
          }
        }
        if let document, !document.details.isEmpty { Text(document.details) }
      }.font(Theme.small.monospaced()).lineSpacing(4).textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading).padding(20)
    }.frame(width: 420, height: 280).themed()
  }
}

private struct DetailScroll<Content: View>: View {
  let id: String
  let memory: ReaderMemory
  let content: Content
  @ViewState private var position: ScrollPosition

  init(id: String, memory: ReaderMemory, @ViewBuilder content: () -> Content) {
    self.id = id
    self.memory = memory
    self.content = content()
    _position = State(initialValue: ScrollPosition(y: memory.offsets[id] ?? 0))
  }
  var body: some View {
    ScrollView { content }.scrollPosition($position)
      .onScrollGeometryChange(for: CGFloat.self) {
        max(0, $0.contentOffset.y)
      } action: { _, y in
        memory.offsets[id] = y
      }
  }
}

struct RecordingDetail: View {
  let row: Entry
  let item: Recording
  let memory: ReaderMemory
  let player: Playback
  let ja: Bool
  let heading: DetailHeading
  let name: (String) -> String
  let go: (Note) -> Void
  let snapshot: () -> Void
  let verify: () -> Void
  private func tr(_ en: String, _ jp: String) -> String { ja ? jp : en }

  var body: some View {
    DetailScroll(id: row.id, memory: memory) {
      VStack(alignment: .leading, spacing: 24) {
        VStack(alignment: .leading, spacing: 12) {
          heading
          HStack(spacing: 12) {
            PlayControl(player: player, item: item, title: row.title, ja: ja)
            VStack(alignment: .leading, spacing: 3) {
              Text(date(item.start_ms), style: .date)
              Text(
                "\(clockText(item.start_ms)) – \(clockText(item.end_ms))  ·  \(length(item.duration))"
              )
            }.font(Theme.small.monospacedDigit()).foregroundStyle(Theme.muted)
          }
        }
        VStack(alignment: .leading, spacing: 14) {
          HStack {
            Text(tr("Recording coverage", "音源と録音区間")).font(Theme.section)
            Spacer()
            if !item.complete { Badge(title: tr("Amber · gaps", "オレンジ · 欠損区間"), tone: .warning) }
          }
          ForEach(item.sources, id: \.self) { source in
            let gaps = item.gapFractions(source: source)
            VStack(alignment: .leading, spacing: 8) {
              Label(name(source), systemImage: source == "microphone" ? "mic" : "app")
              CoverageBar(gaps: gaps)
              ForEach(gaps.indices, id: \.self) { i in
                let gap = gaps[i]
                Text(tr("Gap", "欠損") + "  " + time(gap.lowerBound) + " – " + time(gap.upperBound))
                  .font(Theme.small.monospacedDigit()).foregroundStyle(Theme.warning)
              }
            }.padding(16).panel()
          }
        }
        VStack(alignment: .leading, spacing: 12) {
          Text(tr("Linked notes", "関連メモ")).font(Theme.section)
          if row.linked.isEmpty { Text(tr("No notes yet", "メモ未作成")).foregroundStyle(Theme.muted) }
          ForEach(row.linked) { note in
            Button {
              go(note)
            } label: {
              Label(note.label, systemImage: "doc.text")
            }.buttonStyle(.link)
          }
        }
        Rectangle().fill(Theme.line).frame(height: 1)
        VStack(alignment: .leading, spacing: 10) {
          Text(tr("Original audio", "原音の確認")).font(Theme.section)
          Text(item.id).font(Theme.small.monospaced()).textSelection(.enabled)
          HStack {
            Button(tr("Copy snapshot ID", "Snapshot IDをコピー"), action: snapshot)
            Button(tr("Copy verify command", "検証コマンドをコピー"), action: verify)
          }.buttonStyle(ControlStyle())
          Text(
            tr(
              "verify sends up to 20 minutes from the playhead to a listening worker when run.",
              "verify を実行すると再生位置から最大20分の原音を聴取用モデルに渡します。")
          )
          .font(Theme.small).foregroundStyle(Theme.muted)
        }
      }.readableColumn().padding(.bottom, 32)
    }
  }
  private func time(_ fraction: Double) -> String {
    clockText(item.start_ms + Int((item.duration * 1000 * fraction).rounded()))
  }
}

struct SpeakerDetail: View {
  let speaker: Speaker
  let memory: ReaderMemory
  let heading: DetailHeading
  let player: Playback
  @ObservedObject var recorder: Recorder
  let reload: () -> Void
  private func tr(_ en: String, _ jp: String) -> String { recorder.tr(en, jp) }
  var body: some View {
    DetailScroll(id: heading.row.id, memory: memory) {
      VStack(alignment: .leading, spacing: 24) {
        heading
        VStack(alignment: .leading, spacing: 12) {
          Text(tr("Voice sample", "話者サンプル")).font(Theme.section)
          if speaker.updated != nil {
            SamplePlayer(player: player, speaker: speaker, ja: recorder.ja)
          } else {
            Text(tr("No sample", "音声なし")).foregroundStyle(Theme.muted)
          }
        }
        VStack(alignment: .leading, spacing: 12) {
          LabeledContent(tr("Speaker ID", "話者 ID")) {
            Text(speaker.id).monospaced().textSelection(.enabled)
          }
          if let updated = speaker.updated {
            LabeledContent(tr("Updated", "更新日時")) {
              Text(date(updated).formatted(date: .abbreviated, time: .shortened))
            }
          }
        }.font(.system(size: 13)).foregroundStyle(Theme.muted)
        Rectangle().fill(Theme.line).frame(height: 1)
        VStack(alignment: .leading, spacing: 10) {
          Button {
            player.stopSample()
            recorder.perform(["speakers", "remove", "--", speaker.id], success: reload)
          } label: {
            Label(tr("Delete sample…", "話者サンプルを削除…"), systemImage: "trash")
          }
          .buttonStyle(ControlStyle(kind: .destructive)).disabled(recorder.changing)
          Text(
            tr(
              "Deletes the reference and its cached clips after confirmation. Recordings and notes stay.",
              "確認後、参照音声とそのキャッシュを削除します。録音とメモは残ります。")
          )
          .font(Theme.small).foregroundStyle(Theme.muted)
        }
      }.readableColumn().padding(.bottom, 32)
    }
  }
}
