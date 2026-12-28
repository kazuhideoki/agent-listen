import SwiftUI

enum Shortcut: Equatable {
  case quick, actions, help, find, search, next, previous, sidebar, panes
  case settings, reload, drafts, play, copyBody
  case skip(Int)
  case number(Int)
  case hints(Bool)
  case space, up, down, enter, backEnter, escape

  static func decode(
    key: String, code: UInt16, modifiers: NSEvent.ModifierFlags, editing: Bool,
    composing: Bool
  ) -> Self? {
    guard !composing else { return nil }
    let flags = modifiers.intersection([.command, .shift, .control, .option])
    if flags == .command {
      if let n = Int(key), (0...9).contains(n) { return .number(n == 0 ? 9 : n - 1) }
      switch key.lowercased() {
      case "p": return .quick
      case "k": return .actions
      case "/": return .help
      case "f": return .find
      case "g": return .next
      case "b": return .sidebar
      case ",": return .settings
      case "r": return .reload
      case "d": return .drafts
      default: return nil
      }
    }
    if flags == [.command, .shift] {
      switch key.lowercased() {
      case "f": return .search
      case "g": return .previous
      case "b": return .panes
      default: return nil
      }
    }
    if flags == [.command, .option] {
      if code == 123 { return .skip(-5) }
      if code == 124 { return .skip(5) }
      if key.lowercased() == "p" { return .play }
    }
    if flags == .control {
      if key.lowercased() == "n" { return .down }
      if key.lowercased() == "p" { return .up }
    }
    if flags == .shift && [36, 76].contains(code) { return .backEnter }
    guard flags.isEmpty else { return nil }
    switch code {
    case 53: return .escape
    case 36, 76: return .enter
    case 125: return .down
    case 126: return .up
    case 49 where !editing: return .space
    default: return nil
    }
  }

  static let groups: [(String, String, [(String, String, String)])] = [
    (
      "Library", "ライブラリ",
      [
        ("⌘P", "Quick open", "クイックオープン"), ("⌘K", "Item actions", "項目の操作"),
        ("⌘C", "Copy selection or note body", "選択範囲またはメモ本文をコピー"),
        ("⌘D", "Local drafts", "下書きを確認"),
      ]
    ),
    (
      "Search", "検索",
      [
        ("⌘F", "Find in note or filter drafts", "メモ内検索・下書きの絞り込み"),
        ("⌘⇧F", "Search library", "ライブラリを横断検索"),
        ("⌘G  /  ↩", "Next match", "次の一致"), ("⌘⇧G  /  ⇧↩", "Previous match", "前の一致"),
      ]
    ),
    (
      "Playback", "再生",
      [
        ("⌘⌥P  /  Space", "Play or pause", "再生・一時停止"),
        ("⌘⌥←  /  ⌘⌥→", "Skip five seconds", "5秒戻る・進む"),
      ]
    ),
    (
      "Navigation", "移動",
      [
        ("⌘B", "Toggle sidebar", "サイドバーを開閉"), ("⌘⇧B", "Switch panes", "一覧と詳細を移動"),
        ("⌘1–9  /  ⌘0", "Select item 1–10 · hold ⌘ for hints", "先頭10件へ移動 · ⌘ 長押しで番号を表示"),
        ("↑ ↓  /  ⌃P ⌃N", "Move through items", "候補を移動"), ("Esc", "Close one level", "一段戻る"),
      ]
    ),
    (
      "Window and settings", "ウィンドウと設定",
      [
        ("⌘/", "Keyboard shortcuts", "ショートカット一覧"), ("⌘R", "Refresh", "再読み込み"),
        ("⌘,", "Settings", "設定"), ("⌘1–5", "Select a settings page", "設定の分類を切り替え"),
        ("⌘W", "Close window", "ウィンドウを閉じる"),
      ]
    ),
  ]
}

// Accessory apps have no main menu. Route only the active window's shortcuts,
// leaving marked text, field editing, native menus and approval sheets to AppKit.
final class LibraryWindow: NSWindow {
  static let refresh = Notification.Name("AgentListenLibraryRefresh")
  var route: ((Shortcut) -> Bool)?
  private var hintTask: Task<Void, Never>?

  override func resignKey() {
    hintTask?.cancel()
    _ = route?(.hints(false))
    super.resignKey()
  }

  private func handle(_ event: NSEvent) -> Bool {
    guard event.type == .keyDown, attachedSheet == nil else { return false }
    let client = firstResponder as? NSTextInputClient
    if client?.hasMarkedText() == true { return false }
    let key = event.charactersIgnoringModifiers ?? ""
    let modifiers = event.modifierFlags
    let editing = (firstResponder as? NSTextView)?.isEditable == true
    if modifiers.intersection([.command, .shift, .option, .control]) == .command {
      switch key.lowercased() {
      case "w" where styleMask.contains(.closable):
        performClose(nil)
        return true
      case "c":
        if !editing, (client?.selectedRange().length ?? 0) == 0, route?(.copyBody) == true {
          return true
        }
        return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
      case "v": return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
      case "x": return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
      case "a": return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
      case "z" where editing:
        firstResponder?.undoManager?.undo()
        return true
      default: break
      }
    }
    guard
      let command = Shortcut.decode(
        key: key, code: event.keyCode, modifiers: modifiers,
        editing: editing, composing: false)
    else { return false }
    return route?(command) ?? false
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    handle(event) || super.performKeyEquivalent(with: event)
  }
  override func sendEvent(_ event: NSEvent) {
    if event.type == .flagsChanged {
      hintTask?.cancel()
      if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command {
        hintTask = Task { [weak self] in
          do {
            try await Task.sleep(for: .milliseconds(350))
            _ = self?.route?(.hints(true))
          } catch {}
        }
      } else {
        _ = route?(.hints(false))
      }
    }
    if !handle(event) { super.sendEvent(event) }
  }
}

struct WindowCommands: NSViewRepresentable {
  let perform: (Shortcut) -> Bool
  final class Host: NSView {
    var perform: ((Shortcut) -> Bool)?
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      (window as? LibraryWindow)?.route = { [weak self] key in self?.perform?(key) ?? false }
    }
  }
  func makeNSView(context: Context) -> Host { Host() }
  func updateNSView(_ nsView: Host, context: Context) { nsView.perform = perform }
}
