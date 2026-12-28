import SwiftUI

// Keep raw Markdown for exact copies. Only generated clock links can perform an action.
// In particular, URLs, images and HTML in a note never trigger a network request.
struct MarkdownDocument: @unchecked Sendable {
  let raw: String
  let body: NSAttributedString
  let details: String
  let anchors: [(seconds: Double, range: NSRange)]

  static let metadata = try! NSRegularExpression(
    pattern:
      #"^[ \t*\x60-]*(?:snapshot_id|archived_range|requested_range|listened_ranges|coverage|silence_skipped|listening_route|sources|gaps)[ *\x60]*[:：=]"#
  )
  private static let bullet = try! NSRegularExpression(pattern: #"^(?:[-+*]|\d+[.)])\s+"#)

  init(_ raw: String, title: String, recording: Recording?) {
    self.raw = raw
    let result = NSMutableAttributedString(string: "")
    var hidden = [String]()
    var fence: String?
    var droppedTitle = false
    var blank = false
    for fragment in raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      let line = String(fragment)
      var value = line.trimmingCharacters(in: .whitespaces)
      if let marker = fence, value.hasPrefix(marker) {
        fence = nil
        blank = true
        continue
      }
      if fence == nil {
        if value.hasPrefix("```") || value.hasPrefix("~~~") {
          fence = String(value.prefix(3))
          continue
        }
        if value.isEmpty {
          blank = true
          continue
        }
        if !droppedTitle && value == "# " + title {
          droppedTitle = true
          continue
        }
        if Self.metadata.firstMatch(in: value, range: NSRange(value.startIndex..., in: value))
          != nil
        {
          hidden.append(line)
          continue
        }
      }

      let style = NSMutableParagraphStyle()
      style.lineSpacing = 5
      style.paragraphSpacing = 5
      style.paragraphSpacingBefore = blank ? 9 : 0
      blank = false
      var size: CGFloat = 15
      var weight = NSFont.Weight.regular
      var color = Theme.ink
      let code = fence != nil
      if code {
        value = "  " + line + "  "
        size = 13
        style.lineSpacing = 2
        style.paragraphSpacing = 2
      } else {
        let depth = value.prefix(while: { $0 == "#" }).count
        if (1...6).contains(depth), value.dropFirst(depth).first == " " {
          value = String(value.dropFirst(depth + 1))
          size = depth == 1 ? 21 : (depth == 2 ? 18 : 16)
          style.paragraphSpacingBefore = result.length > 0 ? 17 : 0
          weight = .semibold
        } else if value.hasPrefix(">") {
          color = Theme.secondary
          value = "▏ " + value.dropFirst().trimmingCharacters(in: .whitespaces)
          style.headIndent = 20
          style.firstLineHeadIndent = 6
        } else if let marker = Self.bullet.firstMatch(
          in: value, range: NSRange(value.startIndex..., in: value))
        {
          let prefix =
            value.first?.isNumber == true ? String(value.prefix(while: { !$0.isWhitespace })) : "•"
          value = prefix + "  " + (value as NSString).substring(from: marker.range.length)
          style.firstLineHeadIndent = min(
            100, CGFloat(line.prefix(while: \.isWhitespace).count) * 7)
          style.headIndent = style.firstLineHeadIndent + 18
        }
      }

      func append(_ text: String, intent: InlinePresentationIntent = []) {
        let mono = code || intent.contains(.code)
        let bold = intent.contains(.stronglyEmphasized)
        var font =
          mono
          ? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
          : NSFont.systemFont(ofSize: size, weight: bold ? .semibold : weight)
        if intent.contains(.emphasized) {
          font =
            NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.italic), size: size) ?? font
        }
        var attributes: [NSAttributedString.Key: Any] = [
          .font: font, .foregroundColor: color, .paragraphStyle: style,
        ]
        if mono { attributes[.backgroundColor] = Theme.code }
        if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = 1 }
        result.append(NSAttributedString(string: text, attributes: attributes))
      }
      if !code, value.contains(where: { "*_`[~\\".contains($0) }),
        let inline = try? AttributedString(
          markdown: value,
          options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
      {
        for run in inline.runs {
          append(String(inline[run.range].characters), intent: run.inlinePresentationIntent ?? [])
        }
      } else {
        append(value)
      }
      append("\n")
    }
    if result.length == 0 && !hidden.isEmpty {
      result.append(
        NSAttributedString(
          string: hidden.joined(separator: "\n"),
          attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            .foregroundColor: Theme.secondary,
          ]))
      hidden.removeAll()
    }
    var times: [(Double, NSRange)] = []
    if let recording {
      let linked = recording.linkedText(result.string)
      for run in linked.runs {
        guard let url = run.link, let seconds = Double(url.lastPathComponent) else { continue }
        let range = NSRange(run.range, in: linked)
        result.addAttributes(
          [
            .link: url, .foregroundColor: Theme.link,
            .toolTip: "▶  " + (result.string as NSString).substring(with: range),
            .cursor: NSCursor.pointingHand,
          ], range: range)
        times.append((seconds, range))
      }
    }
    anchors = times
    body = NSAttributedString(attributedString: result)
    details = hidden.joined(separator: "\n")
  }
}

@MainActor final class ReaderMemory {
  var offsets = [String: CGFloat]()
  weak var textView: NSTextView?
  var readerFocused: Bool {
    guard let textView else { return false }
    return textView.window?.firstResponder === textView
  }
  func focusReader() {
    DispatchQueue.main.async { [weak self] in
      if let text = self?.textView { text.window?.makeFirstResponder(text) }
    }
  }
}

// SwiftUI can update an AppKit child before assigning it a frame. Apply pending
// scroll requests in layout, after TextKit knows the final wrapping width.
final class ReaderViewport: NSView {
  let scroll = NSTextView.scrollableTextView()
  var text: NSTextView { scroll.documentView as! NSTextView }
  var pendingY: CGFloat? { didSet { if pendingY != nil { needsLayout = true } } }
  var target: NSRange? { didSet { if target != nil { needsLayout = true } } }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    addSubview(scroll)
  }
  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    guard bounds.width > 0, bounds.height > 0 else { return }
    let resized = scroll.frame.size != bounds.size
    let y = pendingY ?? scroll.contentView.bounds.minY
    if resized { scroll.frame = bounds }
    guard resized || pendingY != nil || target != nil else { return }
    pendingY = nil
    scroll.layoutSubtreeIfNeeded()
    if let container = text.textContainer { text.layoutManager?.ensureLayout(for: container) }
    if let target {
      self.target = nil
      text.scrollRangeToVisible(target)
    } else {
      scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
    }
  }
}

struct ReaderText: NSViewRepresentable {
  let id: String
  let memory: ReaderMemory
  let document: MarkdownDocument
  let matches: [NSRange]
  let current: Int?
  let playingTime: Double?
  let play: (Double) -> Void

  class Coordinator: NSObject, NSTextViewDelegate {
    var play: (Double) -> Void = { _ in }
    var content: NSAttributedString?
    var matches: [NSRange] = []
    var current: Int?
    var active: NSRange?
    var priorOffset: CGFloat?
    var id = ""
    var memory: ReaderMemory?

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
      if let url = link as? URL, url.scheme == "listen", url.host == "seek",
        let seconds = Double(url.lastPathComponent)
      {
        play(seconds)
      }
      return true
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator() }
  func makeNSView(context: Context) -> ReaderViewport {
    let view = ReaderViewport(frame: .zero)
    let scroll = view.scroll
    let text = view.text
    text.delegate = context.coordinator
    text.isEditable = false
    text.isSelectable = true
    text.isAutomaticLinkDetectionEnabled = false
    text.isAutomaticDataDetectionEnabled = false
    text.usesFindBar = false
    text.drawsBackground = false
    text.textContainerInset = NSSize(width: 0, height: 12)
    text.textContainer?.lineFragmentPadding = 0
    text.linkTextAttributes = [
      .foregroundColor: Theme.link, .cursor: NSCursor.pointingHand,
      .underlineStyle: NSUnderlineStyle.single.rawValue,
    ]
    scroll.drawsBackground = false
    scroll.hasHorizontalScroller = false
    scroll.hasVerticalScroller = true
    memory.textView = text
    return view
  }

  static func dismantleNSView(_ view: ReaderViewport, coordinator: Coordinator) {
    coordinator.memory?.offsets[coordinator.id] =
      coordinator.priorOffset ?? view.pendingY ?? view.scroll.contentView.bounds.minY
  }

  func updateNSView(_ view: ReaderViewport, context: Context) {
    let text = view.text
    let scroll = view.scroll
    guard let layout = text.layoutManager else { return }
    let c = context.coordinator
    c.play = play
    c.memory = memory
    c.id = id
    text.identifier = NSUserInterfaceItemIdentifier(id)
    let changed = c.content !== document.body
    if changed {
      let y = c.content == nil ? memory.offsets[id] ?? 0 : scroll.contentView.bounds.minY
      text.textStorage?.setAttributedString(document.body)
      c.content = document.body
      view.pendingY = y
    }
    let active = playingTime.flatMap { time in
      document.anchors.filter { $0.seconds <= time }.max { $0.seconds < $1.seconds }?.range
    }
    let moved = c.current != current || matches != c.matches
    guard changed || moved || active != c.active else { return }
    let all = NSRange(location: 0, length: document.body.length)
    layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
    if let active {
      layout.addTemporaryAttribute(
        .backgroundColor, value: NSColor.adaptive(0xd3e5fd, 0x293f60), forCharacterRange: active)
    }
    for (i, range) in matches.enumerated() where NSMaxRange(range) <= all.length {
      layout.addTemporaryAttribute(
        .backgroundColor, value: current == i ? Theme.current : Theme.highlight,
        forCharacterRange: range)
    }
    if moved, let current, matches.indices.contains(current),
      NSMaxRange(matches[current]) <= all.length
    {
      if c.priorOffset == nil { c.priorOffset = view.pendingY ?? scroll.contentView.bounds.minY }
      view.target = matches[current]
    } else if current == nil, let previous = c.priorOffset {
      view.target = nil
      view.pendingY = previous
      c.priorOffset = nil
    }
    c.matches = matches
    c.current = current
    c.active = active
  }
}
