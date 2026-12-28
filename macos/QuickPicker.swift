import SwiftUI

enum LibraryFocus: Hashable { case list, detail, filter, find, picker }
enum PickerMode {
  case quick, library, actions, shortcuts
  func title(_ ja: Bool) -> String {
    switch self {
    case .quick: return ja ? "クイックオープン" : "Quick open"
    case .library: return ja ? "ライブラリを横断検索" : "Search library"
    case .actions: return ja ? "項目の操作" : "Item actions"
    case .shortcuts: return ja ? "キーボードショートカット" : "Keyboard shortcuts"
    }
  }
  var fullText: Bool { self == .library || self == .quick }
}

struct Choice: Identifiable {
  let id: String
  let title: String
  let icon: String
  var detail = ""
  var key = ""
  var keywords = ""
  var section: String?
  var excerpts: [String] = []
  var count: Int?
  var run: (() -> Void)?
  func matches(_ words: [String]) -> Bool {
    Search.matches([title, key, keywords].joined(separator: " "), words: words)
  }
}

struct QuickPicker: View {
  @ViewState private var hover: String?
  let mode: PickerMode
  let ja: Bool
  @Binding var query: String
  @Binding var cursor: Int
  var focus: FocusState<LibraryFocus?>.Binding
  let choices: [Choice]
  let words: [String]
  let searching: Bool
  let failed: Bool
  let retry: () -> Void
  let dismiss: () -> Void
  private func tr(_ en: String, _ jp: String) -> String { ja ? jp : en }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text(mode.title(ja)).font(mode == .library ? Theme.heading : Theme.section)
        Spacer()
        ToolButton("xmark", tr("Close", "閉じる") + "  Esc", action: dismiss)
      }
      SearchBox(
        label: mode.fullText
          ? tr("Notes, saved audio, speakers", "メモ、保存音声、話者を検索") : tr("Search", "検索"), query: $query,
        focus: focus, target: .picker)
      if failed {
        InlineNotice(
          message: tr(
            "Showing metadata matches only. Could not search note text.",
            "本文を検索できないため、タイトルなどの一致のみ表示しています。"), ja: ja, retry: retry)
      }
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 3) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { i, choice in
              VStack(alignment: .leading, spacing: 3) {
                if let section = choice.section, i == 0 || choices[i - 1].section != section {
                  Text(section).font(Theme.small.weight(.semibold)).foregroundStyle(Theme.muted)
                    .padding(.leading, 12).padding(.top, i == 0 ? 0 : 10).accessibilityAddTraits(
                      .isHeader)
                }
                Button {
                  choice.run?()
                } label: {
                  HStack(spacing: 12) {
                    Image(systemName: choice.icon).foregroundStyle(
                      i == cursor ? Theme.active : Theme.muted
                    )
                    .frame(width: 20)
                    VStack(alignment: .leading, spacing: 5) {
                      Search.highlighted(choice.title, words).font(
                        .system(size: 14, weight: .medium)
                      )
                      .lineLimit(2)
                      if !choice.detail.isEmpty {
                        HStack(spacing: 8) {
                          Search.highlighted(choice.detail, words).foregroundStyle(Theme.muted)
                            .lineLimit(1)
                          if let count = choice.count, count > 0 {
                            Text(tr(count == 1 ? "1 match" : "\(count) matches", "\(count)か所一致"))
                              .foregroundStyle(Theme.active).fontWeight(.medium).fixedSize()
                          }
                        }.font(Theme.small)
                      }
                      ForEach(Array(choice.excerpts.enumerated()), id: \.offset) { _, line in
                        Search.highlighted(line, words).font(.system(size: 13))
                          .lineSpacing(3).lineLimit(mode == .library ? 2 : 1)
                      }
                    }
                    Spacer()
                    if !choice.key.isEmpty {
                      KeyHint(choice.key)
                    } else if i == cursor {
                      Image(systemName: "return").foregroundStyle(Theme.muted)
                    }
                  }.padding(.horizontal, 12).padding(.vertical, mode == .shortcuts ? 6 : 10)
                    .contentShape(Rectangle())
                    .background(
                      i == cursor
                        ? Theme.selected : (hover == choice.id ? Theme.sidebar : Color.clear),
                      in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).focusable(false)
                  .disabled(searching)
                  .onHover { over in
                    if over { hover = choice.id } else if hover == choice.id { hover = nil }
                  }
                  .accessibilityAddTraits(i == cursor ? .isSelected : [])
              }.id(choice.id)
            }
          }
        }.onChange(of: cursor) {
          if choices.indices.contains(cursor) { proxy.scrollTo(choices[cursor].id) }
        }
        .onChange(of: choices.first?.id) {
          if cursor == 0, let first = choices.first { proxy.scrollTo(first.id, anchor: .top) }
        }
        .overlay {
          if choices.isEmpty && !searching {
            Text(tr("No matches", "該当する項目がありません")).foregroundStyle(Theme.muted)
          }
        }
      }
      HStack {
        if searching { ProgressView().controlSize(.small) }
        Text(tr("\(choices.count) results", "\(choices.count)件"))
        Spacer()
        Text("↑ ↓  " + tr("Move", "移動"))
        if mode != .shortcuts { Text("↩  " + tr("Select", "選択")) }
        Text("Esc  " + tr("Close", "閉じる"))
      }.font(Theme.small).foregroundStyle(Theme.muted)
    }.padding(mode == .library ? 28 : 20).themed()
  }
}
