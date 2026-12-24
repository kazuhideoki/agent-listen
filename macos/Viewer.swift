import SwiftUI

// Command Line Tools can lack the SwiftUI State macro plugin. Use the property wrapper.
typealias ViewState<Value> = SwiftUI.State<Value>

private func date(_ ms: Int) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
func clockText(_ ms: Int) -> String {
  date(ms).formatted(
    .verbatim(
      "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
      timeZone: .current, calendar: Calendar(identifier: .gregorian)))
}
private func length(_ seconds: Double) -> String {
  let n = Int(seconds)
  return n >= 3600
    ? String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
    : String(format: "%d:%02d", n / 60, n % 60)
}

struct Recording: Decodable, Identifiable {
  let snapshot_id: String
  let start_ms, end_ms: Int
  let sources: [String]
  let complete: Bool
  let archived_range: [String]
  let gaps: [[String]]
  var id: String { snapshot_id }
  var duration: Double { Double(end_ms - start_ms) / 1000 }

  // The archive clock can differ from this Mac's current time zone.
  func linkedText(_ body: String) -> AttributedString {
    let result = NSMutableAttributedString(string: body)
    guard let first = archived_range.first, first.count >= 19,
      let base = Self.seconds(String(first.dropFirst(11).prefix(8))),
      let regex = try? NSRegularExpression(
        // Only standalone clock times are anchors. ISO metadata may refer to another day or zone.
        pattern:
          #"(?<![0-9Tt])(?<![0-9]{4}-[0-9]{2}-[0-9]{2} )([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?![0-9]|(?:[.,][0-9]+)?(?:[Zz]|[+-][0-9]{2}:?[0-9]{2}(?!:)))"#
      )
    else { return AttributedString(body) }
    for match in regex.matches(in: body, range: NSRange(location: 0, length: result.length)) {
      guard let time = Self.seconds((body as NSString).substring(with: match.range)) else {
        continue
      }
      let offset = max(0, Double((time - base + 86400) % 86400) - Double(start_ms % 1000) / 1000)
      if offset < duration, let url = URL(string: "listen://seek/\(offset)") {
        result.addAttribute(.link, value: url, range: match.range)
      }
    }
    return AttributedString(result)
  }

  private static func seconds(_ text: String) -> Int? {
    let parts = text.split(separator: ":").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return parts[0] * 3600 + parts[1] * 60 + parts[2]
  }
}

private struct Note: Decodable, Identifiable {
  let id, title: String
  let snapshot: String?
  let modified, recorded: Int?
  var label: String { title.isEmpty ? id : title }
}
private struct Speaker: Decodable, Identifiable {
  let id, name: String
  let updated: Int?
  let seconds: Double?
}
private struct Library: Decodable {
  var notes: [Note] = []
  var snapshots: [Recording] = []
  var speakers: [Speaker] = []
  var skipped = 0
  var recordings: [String: Recording] = [:]
  var linked: [String: [Note]] = [:]
  enum CodingKeys: CodingKey { case notes, snapshots, speakers, skipped }

  func time(_ n: Note) -> Int {
    n.snapshot.flatMap { recordings[$0]?.end_ms } ?? n.recorded ?? n.modified ?? 0
  }
  mutating func sort() {
    recordings = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })
    let times = notes.map { ($0, time($0)) }
    notes = times.sorted { ($0.1, $0.0.id) > ($1.1, $1.0.id) }.map { $0.0 }
    linked = Dictionary(grouping: notes, by: { $0.snapshot ?? "" })
    snapshots.sort { ($0.end_ms, $0.id) > ($1.end_ms, $1.id) }
    speakers.sort { ($0.updated ?? 0, $0.id) > ($1.updated ?? 0, $1.id) }
  }
}

// Accessory apps have no main menu to route standard window shortcuts.
final class LibraryWindow: NSWindow {
  static let command = Notification.Name("AgentListenLibraryCommand")
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    if flags == .command, let key = event.charactersIgnoringModifiers {
      switch key {
      case "w": performClose(nil)
      case "f", "r", ",":
        NotificationCenter.default.post(name: Self.command, object: key)
      case "c": return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
      case "v": return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
      case "a": return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
      default: return super.performKeyEquivalent(with: event)
      }
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
}

private enum Page: Int { case notes, recordings, speakers }

struct Viewer: View {
  let player: Playback
  let ja: Bool
  let sourceName: (String) -> String
  let settings: () -> Void
  @ViewState private var library = Library()
  @ViewState private var page = Page.notes
  @ViewState private var query = ""
  @ViewState private var results = (query: "", hits: Set<String>(), failed: false)
  @ViewState private var selection: String?
  @ViewState private var audioOnly = false
  @ViewState private var unlinked = false
  @ViewState private var revision = 0
  @ViewState private var loading = true
  @ViewState private var failed = false
  @FocusState private var searching: Bool
  private func tr(_ en: String, _ jp: String) -> String { ja ? jp : en }
  private func matches(_ fields: String...) -> Bool {
    let term = page == .notes ? results.query : query
    let words = term.split(whereSeparator: { $0.isWhitespace })
    return words.isEmpty
      || words.contains { word in
        fields.contains {
          $0.range(of: String(word), options: [.caseInsensitive, .widthInsensitive]) != nil
        }
      }
  }
  private func sources(_ item: Recording) -> String {
    item.sources.map(sourceName).joined(separator: " · ")
  }
  private var notes: [Note] {
    if !audioOnly && results.query.isEmpty { return library.notes }
    return library.notes.filter { n in
      let item = n.snapshot.flatMap { library.recordings[$0] }
      return (!audioOnly || item != nil)
        && (results.hits.contains(n.id)
          || matches(
            n.label, n.id, item.map(sources) ?? "",
            date(library.time(n)).formatted(
              Date.ISO8601FormatStyle(timeZone: .current).year().month().day())))
    }
  }
  private var recordings: [Recording] {
    if !unlinked && query.isEmpty { return library.snapshots }
    return library.snapshots.filter { r in
      let links = library.linked[r.id] ?? []
      return (!unlinked || links.isEmpty)
        && matches(
          r.id, sources(r),
          date(r.start_ms).formatted(
            Date.ISO8601FormatStyle(timeZone: .current).year().month().day()),
          links.map(\.label).joined(separator: " "))
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Picker("", selection: $page) {
          Text("\(tr("Notes","メモ"))  \(library.notes.count)").tag(Page.notes)
          Text("\(tr("Saved audio","保存音声"))  \(library.snapshots.count)").tag(Page.recordings)
          Text("\(tr("Speakers","話者"))  \(library.speakers.count)").tag(Page.speakers)
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
        Spacer()
        TextField(tr("Search", "検索"), text: $query).textFieldStyle(.roundedBorder).focused(
          $searching
        ).frame(maxWidth: 230)
        Button {
          revision += 1
        } label: {
          Image(systemName: "arrow.clockwise")
        }.keyboardShortcut("r").help(tr("Refresh", "再読み込み"))
        Button(action: settings) { Image(systemName: "gearshape") }.keyboardShortcut(",").help(
          tr("Settings", "設定"))
      }.padding(12)
      Divider()
      if page == .notes && results.failed {
        Label(
          tr(
            "Full-text search failed. Showing metadata matches only.",
            "本文を検索できないため、タイトルなどの一致のみ表示しています"), systemImage: "exclamationmark.triangle"
        ).foregroundStyle(.orange).padding(6)
      }
      if failed || library.skipped > 0 {
        Label(
          failed
            ? tr("Could not load library", "読み込みに失敗しました")
            : tr("Skipped unreadable items", "読み込めない項目があります") + " (\(library.skipped))",
          systemImage: "exclamationmark.triangle"
        ).foregroundStyle(.orange).padding(6)
      }
      Group {
        switch page {
        case .notes: notePage(notes)
        case .recordings: audioPage(recordings)
        case .speakers: speakerPage
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
      PlayerBar(player: player, ja: ja, searching: searching)
    }
    .frame(minWidth: 740, minHeight: 440)
    .onReceive(NotificationCenter.default.publisher(for: LibraryWindow.command)) { event in
      switch event.object as? String {
      case "f": searching = true
      case "r": revision += 1
      case ",": settings()
      default: break
      }
    }
    .overlay { if loading { ProgressView() } }
    .onChange(of: page) {
      query = ""
      results = ("", [], false)
      player.stopSample()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
      event in
      if (event.object as? NSWindow)?.identifier?.rawValue == "Library" { revision += 1 }
    }
    .task(id: revision) {
      do {
        var updated: Library = try await player.cli.decode(["list"])
        try Task.checkCancellation()
        updated.sort()
        library = updated
        failed = false
        if let id = player.recording?.id, updated.recordings[id] == nil { player.close() }
      } catch { if !Task.isCancelled { failed = true } }
      if !Task.isCancelled { loading = false }
    }
    .task(id: "\(revision)-\(page)-\(query)") {
      let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
      guard page == .notes, !term.isEmpty else {
        results = ("", [], false)
        return
      }
      // Publish the filter and its full-text hits together so typing keeps the selection.
      do {
        try await Task.sleep(for: .milliseconds(200))
        let ids: [String] = try await player.cli.decode(["search"], query: term)
        try Task.checkCancellation()
        results = (term, Set(ids), false)
      } catch {
        if !Task.isCancelled { results = (term, [], true) }
      }
    }
    .onExitCommand {
      query = ""
      searching = false
    }
  }

  private func grouped<T: Identifiable, Row: View>(
    _ items: [T], time: (T) -> Int, @ViewBuilder row: @escaping (T) -> Row
  ) -> some View {
    let days = Dictionary(grouping: items) { Calendar.current.startOfDay(for: date(time($0))) }
    return ForEach(days.keys.sorted(by: >), id: \.self) { day in
      Section(
        Calendar.current.isDateInToday(day)
          ? tr("Today", "今日")
          : Calendar.current.isDateInYesterday(day)
            ? tr("Yesterday", "昨日") : day.formatted(date: .abbreviated, time: .omitted)
      ) {
        ForEach(days[day] ?? [], content: row)
      }
    }
  }
  private var empty: some View {
    ContentUnavailableView(tr("No items", "該当する項目がありません"), systemImage: "tray")
  }
  private func notePage(_ items: [Note]) -> some View {
    let selected = items.first { $0.id == selection } ?? items.first
    return HSplitView {
      VStack(alignment: .leading, spacing: 0) {
        Toggle(tr("With audio", "保存音声あり"), isOn: $audioOnly).padding(10)
        List(selection: $selection) {
          grouped(items, time: library.time) { note in
            let item = note.snapshot.flatMap { library.recordings[$0] }
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(date(item?.start_ms ?? library.time(note)), style: .time)
                if let item {
                  Text(length(item.duration))
                  if !item.complete {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                  }
                } else {
                  Text(tr("No audio", "原音なし"))
                }
              }.font(.caption).foregroundStyle(.secondary)
              Text(note.label).fontWeight(.medium).lineLimit(2)
            }.padding(.vertical, 4).tag(note.id)
          }
        }.listStyle(.sidebar)
      }.frame(minWidth: 220, idealWidth: 270, maxWidth: 390)
      if let selected {
        detail(selected, selected.snapshot.flatMap { library.recordings[$0] })
          .id(selected.id + (selected.snapshot ?? "")).frame(
            minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
      } else {
        empty
      }
    }.onChange(of: selected?.id, initial: true) { selection = selected?.id }
  }

  private func detail(_ note: Note, _ item: Recording?) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      if let item {
        HStack {
          Button {
            player.play(item, title: note.label)
          } label: {
            Image(systemName: "play.fill")
          }.buttonStyle(.borderedProminent)
          Text("\(clockText(item.start_ms)) – \(clockText(item.end_ms))  ·  \(sources(item))")
            .lineLimit(1)
          if !item.complete {
            Label(tr("Gaps", "欠損あり"), systemImage: "exclamationmark.triangle").foregroundStyle(
              .orange)
          }
        }
        Divider()
      }
      NoteBody(note: note, item: item, player: player, revision: revision, ja: ja)
    }.padding(18)
  }

  private func audioPage(_ items: [Recording]) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Toggle(tr("Without notes", "メモ未作成"), isOn: $unlinked).padding(10)
      List {
        grouped(items, time: { $0.end_ms }) { r in
          let links = library.linked[r.id] ?? []
          HStack(spacing: 14) {
            Button {
              player.play(r, title: links.first?.label ?? sources(r))
            } label: {
              Image(systemName: "play.circle.fill").font(.title2)
            }.buttonStyle(.borderless)
            Text("\(clockText(r.start_ms)) – \(clockText(r.end_ms))").monospacedDigit()
            Text(length(r.duration)).foregroundStyle(.secondary)
            if !r.complete {
              Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(
                tr("Missing audio", "一部欠損"))
            }
            VStack(alignment: .leading) {
              ForEach(links) { note in
                Button(note.label) {
                  query = ""
                  audioOnly = false
                  selection = note.id
                  page = .notes
                }.buttonStyle(.link).lineLimit(1)
              }
              Text(sources(r)).foregroundStyle(.secondary).lineLimit(1)
            }
          }.padding(.vertical, 5)
        }
      }.overlay { if items.isEmpty { empty } }
    }
  }
  private var speakerPage: some View {
    let items = library.speakers.filter { matches($0.id, $0.name) }
    return List(items) { sp in
      HStack {
        Text(sp.name).fontWeight(.medium)
        Text(sp.id).foregroundStyle(.secondary)
        Spacer()
        if let updated = sp.updated {
          Text(date(updated).formatted(date: .abbreviated, time: .shortened)).foregroundStyle(
            .secondary)
          if let seconds = sp.seconds { Text(length(seconds)).monospacedDigit() }
          SampleButton(player: player, id: sp.id, ja: ja)
        } else {
          Text(tr("No sample", "音声なし")).foregroundStyle(.secondary)
        }
      }.padding(.vertical, 6)
    }.overlay { if items.isEmpty { empty } }
  }
}

private struct NoteBody: View {
  let note: Note
  let item: Recording?
  let player: Playback
  let revision: Int
  let ja: Bool
  @ViewState private var content: AttributedString?
  @ViewState private var original: AttributedString?
  @ViewState private var expanded = false

  // Only fold recognized single-line fields. Expanding restores the exact Markdown.
  nonisolated private static func render(_ body: String, item: Recording?) -> (
    AttributedString, AttributedString?
  ) {
    let full = item?.linkedText(body) ?? AttributedString(body)
    let pattern =
      #"(?m)^[ \t*`-]*(?:snapshot_id|archived_range|requested_range|listened_ranges|coverage|silence_skipped|listening_route|sources|gaps)[ *`]*[:：=].*(?:\r?\n|$)"#
    let summary = body.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
    guard summary != body, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return (full, nil)
    }
    return (item?.linkedText(summary) ?? AttributedString(summary), full)
  }
  var body: some View {
    ScrollView {
      DisclosureGroup(ja ? "詳細情報" : "Details", isExpanded: $expanded) {
        VStack(alignment: .leading) {
          Text(note.id)
          if let id = note.snapshot { Text(id) }
          if let item {
            Text(item.archived_range.joined(separator: " – "))
            ForEach(item.gaps.indices, id: \.self) { Text(item.gaps[$0].joined(separator: "  ")) }
          }
        }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
      }.font(.caption).foregroundStyle(.secondary)
      if let content {
        Text(expanded ? (original ?? content) : content).padding(.top, 10).lineSpacing(5)
          .textSelection(.enabled).frame(
            maxWidth: .infinity, alignment: .leading
          )
          .environment(
            \.openURL,
            OpenURLAction { url in
              guard let item, url.scheme == "listen", let offset = Double(url.lastPathComponent)
              else { return .discarded }
              player.play(item, title: note.label, at: offset)
              return .handled
            })
      } else {
        ProgressView()
      }
    }.task(id: "\(revision)-\(item?.id ?? "")") {
      do {
        let body: String = try await player.cli.decode(["note", note.id])
        let rendered = await Task.detached { Self.render(body, item: item) }
          .value
        try Task.checkCancellation()
        (content, original) = rendered
      } catch {
        if !Task.isCancelled {
          original = nil
          content = AttributedString(ja ? "メモを読み込めません" : "Cannot read note")
        }
      }
    }
  }
}

private struct SampleButton: View {
  @ObservedObject var player: Playback
  let id: String
  let ja: Bool
  var body: some View {
    let active = player.sampling == id
    if player.failedSample == id {
      Text(ja ? "試聴できません" : "Sample unavailable").foregroundStyle(.orange)
    }
    Button {
      player.preview(id)
    } label: {
      Label(
        active ? (ja ? "停止" : "Stop") : (ja ? "試聴" : "Listen"),
        systemImage: active ? "stop.fill" : "play.fill")
    }.buttonStyle(.bordered)
  }
}

private struct PlayerBar: View {
  @ObservedObject var player: Playback
  let ja: Bool
  let searching: Bool
  @ViewState private var dragging: Double?
  var body: some View {
    if player.failed {
      Label(ja ? "音声を再生できません" : "Cannot play audio", systemImage: "exclamationmark.triangle")
        .foregroundStyle(.orange)
    }
    if let item = player.recording {
      Divider()
      HStack(spacing: 12) {
        VStack(alignment: .leading) {
          Text(player.title).fontWeight(.medium).lineLimit(1)
          Text(date(item.start_ms), style: .date).font(.caption).foregroundStyle(.secondary)
        }.frame(width: 150, alignment: .leading)
        Button {
          player.seek(player.position - 5)
        } label: {
          Image(systemName: "gobackward.5")
        }
        Button {
          player.toggle()
        } label: {
          Image(systemName: player.playing && player.sampling == nil ? "pause.fill" : "play.fill")
        }.keyboardShortcut(searching ? nil : KeyboardShortcut(.space, modifiers: []))
        Button {
          player.seek(player.position + 5)
        } label: {
          Image(systemName: "goforward.5")
        }
        Text(clockText(item.start_ms + Int((dragging ?? player.position) * 1000)))
        Slider(
          value: Binding(get: { dragging ?? player.position }, set: { dragging = $0 }),
          in: 0...item.duration
        ) { active in
          if !active, let dragging {
            player.seek(dragging)
            self.dragging = nil
          }
        }
        Text(clockText(item.end_ms))
        Picker("", selection: $player.speed) {
          ForEach([Float(1), 1.25, 1.5], id: \.self) { rate in
            Text("\(rate.formatted())×").tag(rate)
          }
        }.labelsHidden().frame(width: 78)
      }.monospacedDigit().buttonStyle(.borderless).padding(12)
        .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { _ in
          player.tick()
        }
    }
  }
}
