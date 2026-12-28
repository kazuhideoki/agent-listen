import SwiftUI

// Command Line Tools can lack the SwiftUI State macro plugin. Use the property wrapper.
typealias ViewState<Value> = SwiftUI.State<Value>

extension NSColor {
  static func rgb(_ hex: Int) -> NSColor {
    NSColor(
      srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
      blue: CGFloat(hex & 255) / 255, alpha: 1)
  }

  static func adaptive(_ light: Int, _ dark: Int) -> NSColor {
    NSColor(name: nil) { appearance in
      .rgb(appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light)
    }
  }
}

enum Theme {
  static let ink = NSColor.adaptive(0x2b2f36, 0xe6eaf1)
  static let secondary = NSColor.adaptive(0x657188, 0xa6b3c8)
  static let link = NSColor.adaptive(0x245fc7, 0x90baff)
  static let code = NSColor.adaptive(0xeff3f8, 0x303947)
  static let highlight = NSColor.adaptive(0xffedab, 0x635321)
  static let current = NSColor.adaptive(0xffc364, 0x8d531b)
  static let text = Color(nsColor: ink)
  static let muted = Color(nsColor: secondary)
  static let surface = Color(nsColor: .adaptive(0xffffff, 0x1c2027))
  static let sidebar = Color(nsColor: .adaptive(0xeef1f5, 0x15191f))
  static let line = Color(nsColor: .adaptive(0xe4e7eb, 0x363e4b))
  static let accent = Color(nsColor: .adaptive(0x2f6fe4, 0x75aaff))
  static let action = Color(nsColor: .adaptive(0x2f6fe4, 0x356ed0))
  static let selected = Color(nsColor: .adaptive(0xedf5ff, 0x23344e))
  static let selection = Color(nsColor: .adaptive(0xd3e5fd, 0x293f60))
  static let active = Color(nsColor: link)
  static let warning = Color(nsColor: .adaptive(0x855500, 0xffca68))
  static let warningSurface = Color(nsColor: .adaptive(0xfff6df, 0x41341e))
  static let danger = Color(nsColor: .adaptive(0x9d362a, 0xff9e95))
  static let dangerSurface = Color(nsColor: .adaptive(0xfff1ef, 0x452728))
  static let snack = Color(nsColor: .rgb(0x23344a))
  static let radius: CGFloat = 8
  static let control: CGFloat = 32
  static let column: CGFloat = 740
  static let heading = Font.system(size: 24, weight: .semibold)
  static let section = Font.system(size: 15, weight: .semibold)
  static let body = Font.system(size: 14)
  static let small = Font.system(size: 12)
  static let spacing: CGFloat = 8
}

extension View {
  func themed() -> some View {
    font(Theme.body).foregroundStyle(Theme.text).tint(Theme.accent).background(Theme.surface)
  }
  func panel(_ fill: Color = Theme.surface, stroke: Color = Theme.line) -> some View {
    background(fill, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(
        RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(stroke).allowsHitTesting(false))
  }
  func fieldStyle() -> some View {
    textFieldStyle(.plain).padding(.horizontal, 10).frame(minHeight: Theme.control).panel()
  }
  func readableColumn() -> some View {
    frame(maxWidth: Theme.column, alignment: .leading).padding(.horizontal, 32)
      .frame(maxWidth: .infinity, alignment: .center)
  }
}

struct ControlStyle: ButtonStyle {
  enum Kind { case primary, normal, quiet, destructive }
  var kind: Kind = .normal
  @Environment(\.isEnabled) private var enabled
  @ViewState private var hover = false

  func makeBody(configuration: Configuration) -> some View {
    let primary = kind == .primary
    let fill: Color = primary ? Theme.action : (kind == .quiet ? .clear : Theme.surface)
    return configuration.label
      .font(.system(size: 13, weight: .medium))
      .foregroundStyle(primary ? .white : (kind == .destructive ? Theme.danger : Theme.text))
      .padding(.horizontal, kind == .quiet ? 6 : 12)
      .frame(minWidth: Theme.control, minHeight: Theme.control)
      .contentShape(Rectangle())
      .panel(
        hover && !primary ? Theme.selected : fill,
        stroke: kind == .quiet || primary ? .clear : Theme.line
      )
      .brightness(configuration.isPressed ? -0.08 : (primary && hover ? 0.04 : 0))
      .opacity(enabled ? 1 : 0.48)
      .onHover { hover = $0 }
  }
}

// The native inactive-window switch loses its tint. Keep the on state
// distinguishable while exposing the native switch to assistive technology.
struct TrackSwitch: ToggleStyle {
  @Environment(\.isEnabled) private var enabled
  @Environment(\.accessibilityReduceMotion) private var reduced

  func makeBody(configuration: Configuration) -> some View {
    Button {
      configuration.isOn.toggle()
    } label: {
      Capsule()
        .fill(configuration.isOn ? Theme.action : Theme.muted.opacity(0.40))
        .frame(width: 38, height: 22)
        .overlay(alignment: configuration.isOn ? .trailing : .leading) {
          Circle().fill(.white).frame(width: 18, height: 18)
            .shadow(color: .black.opacity(0.16), radius: 1, y: 1).padding(2)
        }
        .animation(reduced ? nil : .easeOut(duration: 0.14), value: configuration.isOn)
        .frame(height: Theme.control).contentShape(Rectangle())
        .opacity(enabled ? 1 : 0.5)
    }.buttonStyle(.plain)
      .accessibilityRepresentation {
        Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
      }
  }
}

struct ToolButton: View {
  let icon: String
  let label: String
  let action: () -> Void
  init(_ icon: String, _ label: String, action: @escaping () -> Void) {
    self.icon = icon
    self.label = label
    self.action = action
  }
  var body: some View {
    Button(action: action) { Image(systemName: icon).font(.system(size: 15)) }
      .buttonStyle(ControlStyle(kind: .quiet)).help(label).accessibilityLabel(label)
  }
}

struct KeyHint: View {
  let name: String
  init(_ name: String) { self.name = name }
  var body: some View {
    Text(name).font(Theme.small.monospacedDigit()).foregroundStyle(Theme.muted)
      .padding(.horizontal, 5).frame(minHeight: 20)
      .background(Theme.surface, in: RoundedRectangle(cornerRadius: 4))
      .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.line))
      .fixedSize()
  }
}

struct Badge: View {
  enum Tone { case neutral, active, warning, error }
  let title: String
  var tone: Tone = .neutral
  private var colors: (Color, Color) {
    switch tone {
    case .neutral: return (Theme.muted, Theme.sidebar)
    case .active: return (Theme.active, Theme.selected)
    case .warning: return (Theme.warning, Theme.warningSurface)
    case .error: return (Theme.danger, Theme.dangerSurface)
    }
  }
  var body: some View {
    HStack(spacing: 5) {
      Circle().frame(width: 6, height: 6)
      Text(title).fixedSize(horizontal: false, vertical: true)
    }.font(Theme.small.weight(.medium)).foregroundStyle(colors.0)
      .padding(.horizontal, 8).padding(.vertical, 4).background(
        colors.1, in: RoundedRectangle(cornerRadius: 6))
  }
}

struct SearchBox: View {
  var label: String
  @Binding var query: String
  var hint = ""
  var focus: FocusState<LibraryFocus?>.Binding
  var target: LibraryFocus
  private var active: Bool { focus.wrappedValue == target }

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
      TextField(label, text: $query).textFieldStyle(.plain).focused(focus, equals: target)
      if !query.isEmpty {
        Button {
          query = ""
          focus.wrappedValue = target
        } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted)
        }.buttonStyle(.plain).accessibilityLabel(Text("Clear"))
      } else if !hint.isEmpty {
        KeyHint(hint)
      }
    }.padding(.horizontal, 12).frame(minHeight: 38)
      .panel(stroke: active ? Theme.accent : Theme.line)
  }
}

struct InlineNotice: View {
  let message: String
  let ja: Bool
  var retry: (() -> Void)?
  var dismiss: (() -> Void)?
  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle")
      Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
      if let retry {
        Button(ja ? "再試行" : "Retry", action: retry).buttonStyle(ControlStyle()).fixedSize()
      }
      if let dismiss { ToolButton("xmark", ja ? "閉じる" : "Dismiss", action: dismiss) }
    }.font(.system(size: 13)).foregroundStyle(Theme.warning).padding(10)
      .panel(Theme.warningSurface, stroke: .clear)
  }
}

struct Snack: Identifiable {
  let id = UUID()
  let message: String
}

struct Snackbar: View {
  @Binding var snack: Snack?
  @ViewState private var hovering = false
  var body: some View {
    if let snack {
      HStack {
        Image(systemName: "checkmark.circle.fill")
        Text(snack.message)
      }.font(Theme.body).foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 12)
        .background(Theme.snack, in: RoundedRectangle(cornerRadius: Theme.radius)).shadow(
          radius: 5, y: 2
        )
        .onHover { hovering = $0 }
        .task(id: hovering) {
          guard !hovering else { return }
          do {
            try await Task.sleep(for: .seconds(4))
            if self.snack?.id == snack.id { self.snack = nil }
          } catch {}
        }.id(snack.id).padding(.bottom, 20)
    }
  }
}

struct Initials: View {
  let id: String
  let name: String
  var size: CGFloat = 34
  static let palette = [
    0x2e61ad, 0x9d4666, 0x147566, 0x7250ad, 0xab5627, 0x316d91,
    0x8a538c, 0x61712d, 0xb14745, 0x525ab2, 0x13777e, 0x975e30,
  ]
  static func colorIndex(_ id: String) -> Int {
    if let n = Int(id.split(separator: "-").last ?? ""), n > 0 { return (n - 1) % palette.count }
    return id.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
  }
  var body: some View {
    Text(String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
      .font(.system(size: size * 0.5, weight: .semibold)).foregroundStyle(.white)
      .frame(width: size, height: size)
      .background(Color(nsColor: .rgb(Self.palette[Self.colorIndex(id)])), in: Circle())
      .accessibilityHidden(true)
  }
}
