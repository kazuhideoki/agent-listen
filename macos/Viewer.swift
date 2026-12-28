import SwiftUI

struct Viewer: View {
  let player: Playback
  let recorder: Recorder
  let ja: Bool
  var clipboard: NSPasteboard = .general
  @ViewState private var entries: [Entry] = []
  @ViewState private var page = Page.notes
  @ViewState private var tabs: [Page: TabState] = [:]
  @ViewState private var filters: [Page: SearchResults] = [:]
  @ViewState private var revision = 0
  @ViewState private var loading = true
  @ViewState private var problem: String?
  @ViewState private var status = false
  @ViewState private var hidden = false
  @ViewState private var numbers = false
  @ViewState private var mode: PickerMode?
  @ViewState private var query = ""
  @ViewState private var results = SearchResults()
  @ViewState private var cursor = 0
  @ViewState private var pendingOpen: String?
  @ViewState private var finding = false
  @StateObject private var find = ReaderFind()
  @ViewState private var memory = ReaderMemory()
  @ViewState private var snack: Snack?
  @ViewState private var copyError: String?
  @ViewState private var retryCopy: (() -> Void)?
  @FocusState private var focus: LibraryFocus?
  @ViewState private var origin: LibraryFocus?
  @ViewState private var findOrigin: LibraryFocus?
  private func tr(_ en: String, _ jp: String) -> String { ja ? jp : en }
  private var tab: TabState {
    get { tabs[page] ?? TabState() }
    nonmutating set { tabs[page] = newValue }
  }
  private func binding(for key: Page) -> Binding<TabState> {
    Binding(get: { tabs[key] ?? TabState() }, set: { tabs[key] = $0 })
  }
  private var filtered: SearchResults {
    tab.query.isEmpty ? SearchResults() : (filters[page] ?? SearchResults())
  }
  private var rows: [Entry] { filtered.filtered(entries, page: page, filter: tab.filter) }
  private func selected(_ rows: [Entry]) -> Entry? {
    let id = tab.selected
    return rows.first { $0.id == id } ?? rows.first
  }
  private struct FilterRequest: Equatable {
    let page: Page
    let query: String
    let revision: Int
  }

  var body: some View {
    let rows = self.rows
    let row = selected(rows)
    let choices = pickerChoices(row)
    let execute: (Shortcut) -> Bool = { handle($0, rows: rows, row: row, choices: choices) }
    return VStack(spacing: 0) {
      RecorderNotice(recorder: recorder)
      if let problem {
        InlineNotice(message: problem, ja: ja, retry: refresh, dismiss: { self.problem = nil })
      }
      if let copyError {
        InlineNotice(
          message: copyError, ja: ja, retry: retryCopy,
          dismiss: {
            self.copyError = nil
            retryCopy = nil
          })
      }
      GeometryReader { geometry in
        HStack(spacing: 0) {
          if !hidden {
            Sidebar(
              recorder: recorder, status: $status, tab: binding(for: page), page: page,
              rows: rows, selected: row?.id, results: filtered, numbers: numbers && mode == nil,
              focus: $focus,
              switchPage: switchPage,
              select: {
                select($0)
                focus = .list
              },
              choices: actions, command: { _ = execute($0) }
            )
            .frame(width: max(284, min(406, geometry.size.width * 0.28)))
            .disabled(mode != nil)
            Rectangle().fill(Theme.line).frame(width: 1)
          }
          ZStack {
            detailPane(row, execute: execute).disabled(mode != nil)
              .accessibilityHidden(mode != nil)
            if mode == .library {
              picker(.library, choices).frame(maxWidth: .infinity, maxHeight: .infinity).background(
                Theme.surface)
            }
          }
        }
      }
      PlayerBar(player: player, ja: ja, reveal: { open(.recordings, id: $0) })
    }.frame(minWidth: 800, minHeight: 510).themed()
      .overlay(alignment: .bottom) { Snackbar(snack: $snack) }
      .overlay {
        if let mode, mode != .library {
          GeometryReader { geo in
            ZStack {
              Color.black.opacity(0.20).onTapGesture { dismiss() }
              picker(mode, choices).frame(
                width: min(560, geo.size.width - 64), height: min(460, geo.size.height - 72)
              )
              .clipShape(RoundedRectangle(cornerRadius: 14))
              .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
              .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
            }
          }
        }
      }
      .background(WindowCommands(perform: execute))
      .onReceive(NotificationCenter.default.publisher(for: LibraryWindow.refresh)) { _ in refresh()
      }
      .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
        event in
        if (event.object as? NSWindow)?.identifier?.rawValue == "Library" { refresh() }
      }
      .onChange(of: row?.id) {
        if let row { tab.selected = row.id }
        if player.sampling?.hasPrefix("draft:") == false { player.stopSample() }
        find.index = 0
        find.count = 0
      }
      .onChange(of: query) {
        cursor = 0
        if pendingOpen != query { pendingOpen = nil }
      }
      .task(id: revision) { await load() }
      .task(id: FilterRequest(page: page, query: tab.query, revision: revision)) {
        let target = page
        if let value = try? await SearchResults.load(
          tab.query, cli: player.cli, fullText: target == .notes),
          !Task.isCancelled
        {
          filters[target] = value
        }
      }
      .task(id: FilterRequest(page: page, query: query, revision: revision)) {
        guard mode?.fullText == true else { return }
        if let data = try? await SearchResults.load(query, cli: player.cli, fullText: true),
          !Task.isCancelled
        {
          guard data.query == query, mode?.fullText == true else { return }
          results = data
          cursor = 0
          if pendingOpen == data.query {
            pendingOpen = nil
            pickerChoices(nil).first?.run?()
          }
        }
      }
  }

  private func load() async {
    do {
      var library: Library = try await player.cli.decode(["list"])
      try Task.checkCancellation()
      library.sort()
      entries = library.entries(ja: ja, sourceName: recorder.sourceName)
      problem =
        library.skipped == 0
        ? nil : tr("Skipped unreadable items", "読み込めない項目があります") + " (\(library.skipped))"
      if let id = player.recording?.id, library.recordings[id] == nil { player.close() }
      if let id = player.sampling, !id.hasPrefix("draft:"),
        !library.speakers.contains(where: { $0.id == id })
      {
        player.stopSample()
      }
    } catch {
      if Task.isCancelled { return }
      problem = tr("Could not load the library.", "ライブラリを読み込めません。")
    }
    loading = false
  }
  private func refresh() { revision += 1 }

  private func detailPane(_ row: Entry?, execute: @escaping (Shortcut) -> Bool) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 4) {
        ToolButton("sidebar.left", tr("Toggle sidebar", "サイドバーを開閉") + "  ⌘B") {
          _ = execute(.sidebar)
        }
        if hidden { StatusEntry(recorder: recorder, presented: $status).frame(width: 252) }
        Spacer()
        Button {
          _ = execute(.search)
        } label: {
          HStack {
            Image(systemName: "magnifyingglass")
            Text(tr("Search library", "横断検索"))
            KeyHint("⌘⇧F")
          }
        }.buttonStyle(ControlStyle(kind: .quiet))
        if row?.note != nil {
          ToolButton("doc.text.magnifyingglass", tr("Find in note", "メモ内を検索") + "  ⌘F") {
            _ = execute(.find)
          }
        }
        ToolButton("arrow.clockwise", tr("Refresh", "再読み込み") + "  ⌘R", action: refresh)
        if hidden { ToolButton("gearshape", tr("Settings", "設定")) { recorder.settings() } }
      }.padding(.horizontal, 16).frame(height: 60).padding(.bottom, 8)
      if finding { FindBar(find: find, ja: ja, focus: $focus, close: closeFind) }
      Group {
        if let row {
          detail(row)
        } else if loading {
          ProgressView()
        } else {
          ContentUnavailableView {
            Label(tr("No items", "該当する項目がありません"), systemImage: page.icon)
          } description: {
            if tab.filtering {
              Text(tr("Try a different filter.", "絞り込み条件を変更してください。"))
            } else if page == .notes {
              Text(
                tr(
                  "Notes appear here once saved. Check local drafts for recent audio.",
                  "保存したメモがここに表示されます。最近の録音は下書きから確認できます。"))
            }
          } actions: {
            if tab.filtering {
              Button(tr("Clear filter", "絞り込みを解除")) {
                tab.query = ""
                tab.filter = false
              }
              .buttonStyle(ControlStyle())
            } else if page == .notes {
              Button(tr("Local drafts", "下書きを確認")) { recorder.showDrafts() }.buttonStyle(
                ControlStyle())
            }
          }
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .focusable().focused($focus, equals: .detail).focusEffectDisabled()
    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }

  @ViewBuilder private func detail(_ row: Entry) -> some View {
    let heading = DetailHeading(
      row: row, ja: ja, copy: { copyNote(row, raw: true) }, actions: { present(.actions) })
    if row.note != nil {
      NoteDetail(
        row: row, player: player, ja: ja, revision: revision, memory: memory, heading: heading,
        find: find, finding: finding, filterWords: filtered.words, reload: refresh
      )
      .id(row.id + (row.recording?.id ?? ""))
    } else if let item = row.recording {
      RecordingDetail(
        row: row, item: item, memory: memory, player: player, ja: ja, heading: heading,
        name: recorder.sourceName,
        go: { open(.notes, id: $0.id) }, snapshot: { copy(item.id) },
        verify: { copyVerification(item) }
      ).id(row.id)
    } else if let sp = row.speaker {
      SpeakerDetail(
        speaker: sp, memory: memory, heading: heading, player: player, recorder: recorder,
        reload: refresh
      ).id(row.id)
    }
  }

  private func switchPage(_ target: Page) {
    if target != page {
      finding = false
      find.reset()
      page = target
    }
    focus = .list
  }
  private func select(_ row: Entry) {
    tab.selected = row.id
  }
  private func open(_ target: Page, id: String) {
    let phrase = mode == .library && target == .notes ? results.query : ""
    let excerpt = results.hits[id]?.excerpt ?? ""
    if mode != nil { dismiss(restoreFocus: false) }
    switchPage(target)
    if !rows.contains(where: { $0.key == id }) {
      tab.query = ""
      tab.filter = false
    }
    if let row = entries.first(where: { $0.page == target && $0.key == id }) {
      select(row)
      tab.anchor = row.id
    }
    focus = hidden ? .detail : .list
    if !phrase.isEmpty && !excerpt.isEmpty && !excerpt.hasPrefix("# ") {
      findOrigin = focus
      find.query = phrase
      finding = true
      // The underlying field is disabled until the picker has left the view tree.
      DispatchQueue.main.async {
        if finding && mode == nil { focus = .find }
      }
    }
  }
  private func present(_ target: PickerMode) {
    if mode == nil { origin = memory.readerFocused ? .detail : focus }
    status = false
    pendingOpen = nil
    cursor = 0
    query = ""
    results = SearchResults()
    mode = target
    focus = .picker
  }
  private func dismiss(restoreFocus: Bool = true) {
    pendingOpen = nil
    mode = nil
    query = ""
    if restoreFocus { restore(origin) }
  }
  private func closeFind() {
    finding = false
    find.reset()
    restore(findOrigin)
  }
  private func restore(_ target: LibraryFocus?) {
    focus = target
    if target == .detail { memory.focusReader() }
  }

  private func picker(_ mode: PickerMode, _ choices: [Choice]) -> some View {
    QuickPicker(
      mode: mode, ja: ja, query: $query, cursor: $cursor, focus: $focus, choices: choices,
      words: mode.fullText ? results.words : Search.words(query),
      searching: mode.fullText && query != results.query, failed: mode.fullText && results.failed,
      retry: refresh, dismiss: { dismiss() })
  }
  private func pickerChoices(_ row: Entry?) -> [Choice] {
    guard let mode else { return [] }
    let words = Search.words(query)
    switch mode {
    case .actions: return row.map { actions($0).filter { $0.matches(words) } } ?? []
    case .shortcuts:
      return Shortcut.groups.flatMap { groupEN, groupJP, items in
        items.map { key, en, jp in
          Choice(
            id: key, title: tr(en, jp), icon: "keyboard", key: key,
            keywords: [groupEN, groupJP, en, jp].joined(separator: " "),
            section: tr(groupEN, groupJP))
        }
      }.filter { $0.matches(words) }
    case .quick, .library:
      var options = [Choice]()
      if mode == .quick {
        let drafts = Choice(
          id: "drafts", title: tr("Local drafts", "下書きを確認"), icon: "text.quote",
          key: "⌘D", keywords: "drafts 下書き",
          run: {
            dismiss()
            recorder.showDrafts()
          })
        if drafts.matches(words) { options.append(drafts) }
      }
      for item in results.filtered(entries) {
        let hit = item.note.flatMap { results.hits[$0.id] }
        let stamp =
          item.time.map { date($0).formatted(date: .abbreviated, time: .shortened) + "  ·  " } ?? ""
        let excerpts = hit?.excerpts ?? []
        options.append(
          Choice(
            id: item.id, title: item.title, icon: item.page.icon, detail: stamp + item.subtitle,
            key: item.page.label(ja),
            excerpts: mode == .library ? excerpts : Array(excerpts.prefix(1)),
            count: mode == .library ? hit?.count : nil, run: { open(item.page, id: item.key) }))
      }
      return options
    }
  }

  private func actions(_ row: Entry) -> [Choice] {
    var items = [Choice]()
    func add(
      _ keyword: String, _ icon: String, _ en: String, _ jp: String, _ run: @escaping () -> Void
    ) {
      items.append(
        Choice(
          id: keyword, title: tr(en, jp), icon: icon, keywords: keyword + " " + en + " " + jp,
          run: {
            if mode == .actions { dismiss() }
            run()
          }))
    }
    if let note = row.note {
      add("markdown", "doc.on.doc", "Copy Markdown", "Markdownをコピー") { copyNote(row, raw: true) }
      add("text", "text.alignleft", "Copy plain text", "本文をコピー") { copyNote(row, raw: false) }
      add("path", "folder", "Copy path", "ファイルパスをコピー") { copy(note.path) }
      add("finder", "magnifyingglass", "Reveal in Finder", "Finderで表示") {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: note.path)])
      }
      add("id", "number", "Copy note ID", "メモIDをコピー") { copy(note.id) }
    }
    if let id = row.recording?.id ?? row.note?.snapshot {
      add("snapshot", "waveform", "Copy snapshot ID", "Snapshot IDをコピー") { copy(id) }
    }
    if let item = row.recording {
      add("verify cli", "terminal", "Copy verify command", "CLI検証コマンドをコピー") {
        copyVerification(item)
      }
      add("play", "play", "Play from start", "先頭から再生") { player.play(item, title: row.title) }
      if row.note != nil {
        add("recording", "waveform", "Show saved audio", "保存音声を表示") {
          open(.recordings, id: item.id)
        }
      }
    }
    if let speaker = row.speaker {
      add("speaker", "number", "Copy speaker ID", "話者IDをコピー") { copy(speaker.id) }
      if speaker.updated != nil {
        add("listen", "play", "Preview sample", "サンプルを試聴") { player.preview(speaker.id) }
      }
    }
    return items
  }
  private func copyVerification(_ item: Recording) {
    copy(item.verification(at: player.recording?.id == item.id ? player.position : 0, ja: ja))
  }
  private func copyNote(_ row: Entry, raw: Bool) {
    Task {
      do {
        let value: String = try await player.cli.decode(["note", row.key])
        if raw {
          copy(value)
        } else {
          let plain = await Task.detached {
            MarkdownDocument(value, title: row.title, recording: nil).body.string
          }.value
          copy(plain.trimmingCharacters(in: .newlines))
        }
      } catch {
        copyError = tr("Cannot read this note.", "このメモを読み込めません。")
        retryCopy = { copyNote(row, raw: raw) }
      }
    }
  }
  private func copy(_ string: String) {
    clipboard.clearContents()
    if clipboard.setString(string, forType: .string) {
      snack = Snack(message: tr("Copied to clipboard", "コピーしました"))
      copyError = nil
      retryCopy = nil
    } else {
      copyError = tr("Cannot write to the clipboard.", "クリップボードに書き込めません。")
      retryCopy = { copy(string) }
    }
  }

  private func handle(_ key: Shortcut, rows: [Entry], row: Entry?, choices: [Choice]) -> Bool {
    if case .hints(let on) = key {
      numbers = on
      return true
    }
    if status {
      if key == .escape {
        status = false
        return true
      }
      return false
    }
    if key == .play || (key == .space && mode == nil) {
      if player.recording != nil || player.sampling != nil {
        player.toggle()
      } else if let row, let item = row.recording {
        player.play(item, title: row.title)
      } else if let speaker = row?.speaker, speaker.updated != nil {
        player.preview(speaker.id)
      } else {
        return false
      }
      return true
    }
    if case .skip(let n) = key {
      if player.sampling != nil {
        player.seekSample(player.samplePosition + Double(n))
      } else {
        player.seek(player.position + Double(n))
      }
      return true
    }
    if let mode {
      switch key {
      case .escape: dismiss()
      case .up, .down:
        if !choices.isEmpty {
          cursor = (cursor + choices.count + (key == .down ? 1 : -1)) % choices.count
        }
      case .enter:
        if mode.fullText && results.query != query {
          // Return may arrive during the debounce. Never open the stale selection.
          pendingOpen = query
        } else if choices.indices.contains(cursor) {
          choices[cursor].run?()
        }
      case .quick: present(.quick)
      case .help: present(.shortcuts)
      case .search: present(.library)
      default: return false
      }
      return true
    }
    switch key {
    case .quick: present(.quick)
    case .help: present(.shortcuts)
    case .search: present(.library)
    case .actions: if row != nil { present(.actions) }
    case .copyBody:
      guard let row, row.note != nil, let view = memory.textView, view.window != nil,
        view.identifier?.rawValue == row.id
      else { return false }
      copy(view.string.trimmingCharacters(in: .newlines))
    case .settings: recorder.settings()
    case .drafts: recorder.showDrafts()
    case .reload: refresh()
    case .sidebar:
      hidden.toggle()
      if hidden && (focus == .list || focus == .filter) { focus = .detail }
    case .panes:
      if hidden {
        hidden = false
        focus = .list
      } else if focus == .list || focus == .filter {
        restore(.detail)
      } else {
        focus = .list
      }
    case .find:
      if row?.note != nil {
        if !finding { findOrigin = memory.readerFocused ? .detail : focus }
        finding = true
        focus = .find
      } else {
        hidden = false
        focus = .filter
      }
    case .next, .previous, .enter, .backEnter:
      if finding && (focus == .find || key == .next || key == .previous) {
        find.move(key == .next || key == .enter ? 1 : -1)
      } else if key == .enter && focus == .filter {
        focus = .list
      } else {
        return false
      }
    case .number(let index):
      if rows.indices.contains(index) { select(rows[index]) }
    case .up, .down:
      guard !hidden, focus == .list || focus == .filter, !rows.isEmpty else { return false }
      let index = rows.firstIndex { $0.id == row?.id } ?? 0
      select(rows[max(0, min(rows.count - 1, index + (key == .down ? 1 : -1)))])
    case .escape:
      if finding {
        closeFind()
      } else if !tab.query.isEmpty {
        tab.query = ""
      } else if focus == .filter {
        focus = .list
      } else if tab.filter {
        tab.filter = false
      }
    case .space, .play, .skip: return false
    case .hints: break
    }
    return true
  }
}
