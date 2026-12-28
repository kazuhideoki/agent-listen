import SwiftUI

struct Sidebar: View {
  @ObservedObject var recorder: Recorder
  @Binding var status: Bool
  @Binding var tab: TabState
  let page: Page
  let rows: [Entry]
  let selected: String?
  let results: SearchResults
  let numbers: Bool
  let focus: FocusState<LibraryFocus?>.Binding
  let switchPage: (Page) -> Void
  let select: (Entry) -> Void
  let choices: (Entry) -> [Choice]
  let command: (Shortcut) -> Void
  private var ja: Bool { recorder.ja }
  private func tr(_ en: String, _ jp: String) -> String { recorder.tr(en, jp) }

  var body: some View {
    VStack(spacing: 0) {
      StatusEntry(recorder: recorder, presented: $status).padding(.horizontal, 16).padding(
        .vertical, 10)
      HStack(spacing: 0) {
        ForEach(Page.allCases, id: \.self) { item in
          Button {
            switchPage(item)
          } label: {
            Text(item.label(ja)).font(
              .system(size: 14, weight: page == item ? .semibold : .regular)
            )
            .foregroundStyle(page == item ? Theme.active : Theme.muted)
            .frame(maxWidth: .infinity, minHeight: 34).contentShape(Rectangle())
            .overlay(alignment: .bottom) {
              if page == item {
                Capsule().fill(Theme.accent).frame(height: 2).padding(.horizontal, 6)
              }
            }
          }.buttonStyle(.plain).accessibilityAddTraits(page == item ? .isSelected : [])
        }
      }.padding(.horizontal, 10)
      SearchBox(label: tr("Filter", "絞り込み"), query: $tab.query, focus: focus, target: .filter)
        .padding(.horizontal, 16).padding(.top, 14)
      HStack {
        Text(tr("\(rows.count) items", "\(rows.count)件")).foregroundStyle(Theme.muted)
        Spacer()
        if page != .speakers {
          Toggle(
            page == .notes ? tr("With audio", "保存音声あり") : tr("Without notes", "メモ未作成"),
            isOn: $tab.filter
          ).toggleStyle(.checkbox).controlSize(.small)
        }
      }.font(Theme.small).frame(height: 36).padding(.horizontal, 20)
      if results.failed {
        InlineNotice(
          message: tr("Cannot search text.", "本文を検索できません。"), ja: ja,
          retry: { command(.reload) }
        ).padding(.horizontal, 12)
      }
      list.id(page)
      Rectangle().fill(Theme.line).frame(height: 1)
      HStack(spacing: 2) {
        Button {
          command(.quick)
        } label: {
          HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
            Text(tr("Quick open", "クイックオープン")).lineLimit(1)
            KeyHint("⌘P")
          }
        }.buttonStyle(ControlStyle(kind: .quiet))
        Spacer(minLength: 0)
        ToolButton("keyboard", tr("Keyboard shortcuts", "ショートカット一覧") + "  ⌘/") { command(.help) }
        ToolButton("gearshape", tr("Settings", "設定") + "  ⌘,") { command(.settings) }
      }.padding(.horizontal, 12).frame(height: 54)
    }.background(Theme.sidebar)
  }

  private var list: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 3) {
          ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
            VStack(alignment: .leading, spacing: 4) {
              if let day = heading(index) {
                Text(day).font(Theme.small.weight(.medium)).foregroundStyle(Theme.muted)
                  .padding(.leading, 14).padding(.top, 10).padding(.bottom, 4)
              }
              Button {
                select(row)
              } label: {
                EntryLabel(
                  row: row, selected: row.id == selected, focused: focus.wrappedValue == .list,
                  words: results.words,
                  number: numbers && index < 10 ? (index + 1) % 10 : nil)
              }.buttonStyle(.plain).focusable(false)
                .accessibilityAddTraits(row.id == selected ? .isSelected : [])
                .contextMenu {
                  ForEach(choices(row)) { action in
                    Button {
                      action.run?()
                    } label: {
                      Label(action.title, systemImage: action.icon)
                    }
                  }
                }
            }.id(row.id)
          }
        }.scrollTargetLayout().padding(.horizontal, 9).padding(.bottom, 12)
      }.scrollPosition(id: $tab.anchor, anchor: .top)
        .focusable().focused(focus, equals: .list).focusEffectDisabled()
        .overlay {
          if rows.isEmpty {
            Text(tr("No items", "該当する項目がありません")).font(Theme.body).foregroundStyle(Theme.muted)
          }
        }
        .onChange(of: selected) {
          if let selected { proxy.scrollTo(selected) }
        }
    }
  }

  private func heading(_ index: Int) -> String? {
    guard page != .speakers, let ms = rows[index].time else { return nil }
    let day = date(ms)
    if index > 0, let previous = rows[index - 1].time,
      Calendar.current.isDate(day, inSameDayAs: date(previous))
    {
      return nil
    }
    if Calendar.current.isDateInToday(day) { return tr("Today", "今日") }
    if Calendar.current.isDateInYesterday(day) { return tr("Yesterday", "昨日") }
    return day.formatted(date: .abbreviated, time: .omitted)
  }
}

private struct EntryLabel: View {
  let row: Entry
  let selected: Bool
  let focused: Bool
  let words: [String]
  let number: Int?
  @ViewState private var hover = false

  var body: some View {
    HStack(spacing: 10) {
      if let sp = row.speaker { Initials(id: sp.id, name: sp.name) }
      VStack(alignment: .leading, spacing: 8) {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          Search.highlighted(row.title, words).font(Theme.section).lineLimit(1)
          Spacer(minLength: 0)
          if row.page == .speakers { Color.clear.frame(width: 32, height: 1) }
          if row.page != .speakers, let ms = row.time {
            Text(String(clockText(ms).prefix(5))).font(Theme.small.monospacedDigit())
              .foregroundStyle(Theme.muted).opacity(number == nil ? 1 : 0)
          }
        }.overlay(alignment: .trailing) {
          if let number { KeyHint("⌘\(number)") }
        }
        HStack(spacing: 6) {
          if row.speaker == nil {
            Image(systemName: row.recording == nil ? "doc.text" : "waveform").font(
              .system(size: 11))
          }
          Search.highlighted(row.subtitle, words).lineLimit(1)
          Spacer(minLength: 0)
          if let item = row.recording {
            if !item.complete {
              Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.warning)
            }
            Text(length(item.duration)).monospacedDigit()
          }
        }.font(Theme.small).foregroundStyle(Theme.muted)
      }
    }.padding(.vertical, 15).padding(.horizontal, 15)
      .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
      .background(selected ? Theme.selection : (hover ? Theme.surface.opacity(0.75) : .clear))
      .overlay(alignment: .leading) {
        if selected { Rectangle().fill(Theme.accent).frame(width: 3) }
      }
      .clipShape(RoundedRectangle(cornerRadius: 7))
      .overlay {
        if selected && focused {
          RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.accent.opacity(0.5), lineWidth: 1)
            .allowsHitTesting(false)
        }
      }
      .overlay(alignment: .bottom) {
        if !selected && !hover { Rectangle().fill(Theme.line).frame(height: 1) }
      }.onHover { hover = $0 }
  }
}
