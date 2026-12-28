import SwiftUI

func date(_ ms: Int) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
func clockText(_ ms: Int) -> String {
  date(ms).formatted(
    .verbatim(
      "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
      timeZone: .current, calendar: Calendar(identifier: .gregorian)))
}
func length(_ seconds: Double) -> String {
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

struct Note: Decodable, Identifiable {
  let id, title, path: String
  let snapshot: String?
  let modified, recorded: Int?
  var label: String { title.isEmpty ? id : title }
}
struct Speaker: Decodable, Identifiable {
  let id, name: String
  let updated: Int?
  let seconds: Double?
}
struct Library: Decodable {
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

extension Recording {
  func gapFractions(source: String? = nil) -> [Range<Double>] {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func fraction(_ value: String) -> Double? {
      guard let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
      else { return nil }
      return min(1, max(0, (date.timeIntervalSince1970 - Double(start_ms) / 1000) / duration))
    }
    return gaps.compactMap { gap in
      guard gap.count == 3, source == nil || gap[0] == source,
        let start = fraction(gap[1]), let end = fraction(gap[2]), start < end
      else { return nil }
      return start..<end
    }
  }

  // Copy a single runnable verify command within the CLI's 20-minute limit.
  func verification(at seconds: Double, ja: Bool) -> String {
    let start = min(max(start_ms, start_ms + Int(seconds * 1000)), end_ms - 1)
    let end = min(start + 1_200_000, end_ms)
    let question =
      ja ? "この区間の発言内容を時刻付きで確認してください" : "Check what was said in this interval with timestamps"
    let snapshot = id.replacingOccurrences(of: "'", with: "'\\''")
    return "agent-listen verify \(start) \(end) --snapshot '\(snapshot)' --question '\(question)'"
  }
}

enum Page: Int, CaseIterable, Hashable {
  case notes, recordings, speakers
  func label(_ ja: Bool) -> String {
    switch self {
    case .notes: return ja ? "メモ" : "Notes"
    case .recordings: return ja ? "保存音声" : "Audio"
    case .speakers: return ja ? "話者" : "Speakers"
    }
  }
  var icon: String {
    switch self {
    case .notes: return "doc.text"
    case .recordings: return "waveform"
    case .speakers: return "person.2"
    }
  }
}

struct Entry: Identifiable {
  let page: Page
  let key, title, subtitle, metadata: String
  let time: Int?
  var note: Note?
  var recording: Recording?
  var speaker: Speaker?
  var linked: [Note] = []
  var id: String { "\(page.rawValue):\(key)" }
}

extension Library {
  func entries(ja: Bool, sourceName: (String) -> String) -> [Entry] {
    func sources(_ r: Recording) -> String { r.sources.map(sourceName).joined(separator: " · ") }
    func meta(_ ms: Int, _ r: Recording?) -> String {
      let day = date(ms).formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
      guard let r else { return day }
      return [day, r.id, sources(r), r.sources.joined(separator: " ")].joined(separator: " ")
    }
    var rows = notes.map { n in
      let r = n.snapshot.flatMap { recordings[$0] }
      let ms = r?.start_ms ?? time(n)
      return Entry(
        page: .notes, key: n.id, title: n.label,
        subtitle: r.map(sources) ?? (ja ? "原音なし" : "No audio"), metadata: meta(ms, r),
        time: ms, note: n, recording: r)
    }
    for r in snapshots {
      let links = linked[r.id] ?? []
      rows.append(
        Entry(
          page: .recordings, key: r.id,
          title: links.first?.label ?? "\(clockText(r.start_ms)) – \(clockText(r.end_ms))",
          subtitle: sources(r),
          metadata: meta(r.start_ms, r) + " " + links.map(\.label).joined(separator: " "),
          time: r.start_ms, recording: r, linked: links))
    }
    for s in speakers {
      rows.append(
        Entry(
          page: .speakers, key: s.id, title: s.name, subtitle: s.id,
          metadata: s.updated.map { meta($0, nil) } ?? "", time: s.updated, speaker: s))
    }
    return rows
  }
}

struct TabState {
  var query = ""
  var filter = false
  var selection: String?
  var filteredSelection: String?
  var listTop: String?
  var filteredTop: String?
  var filtering: Bool { filter || !query.isEmpty }
  var selected: String? {
    get { filtering ? filteredSelection ?? selection : selection }
    set { if filtering { filteredSelection = newValue } else { selection = newValue } }
  }
  var anchor: String? {
    get { filtering ? filteredTop : listTop }
    set { if filtering { filteredTop = newValue } else { listTop = newValue } }
  }
}

struct SearchHit: Decodable {
  let id: String
  let matched: [Int]
  let excerpt: String
  let count: Int
  let additional: [String]

  var excerpts: [String] { excerpt.isEmpty ? [] : [excerpt] + additional }
}

struct SearchResults {
  var query = ""
  var hits: [String: SearchHit] = [:]
  var failed = false
  var words: [String] { Search.words(query) }

  func filtered(_ entries: [Entry], page: Page? = nil, filter: Bool = false) -> [Entry] {
    let terms = words
    return entries.filter { entry in
      if let page, page != entry.page { return false }
      if filter
        && ((entry.page == .notes && entry.recording == nil)
          || (entry.page == .recordings && !entry.linked.isEmpty))
      {
        return false
      }
      if terms.isEmpty { return true }
      let body = entry.note.flatMap { hits[$0.id] }
      return Search.matches(
        [entry.title, entry.subtitle, entry.metadata, entry.key].joined(separator: "\n"),
        words: terms, body: body)
    }
  }

  static func load(_ query: String, cli: LibraryCLI, fullText: Bool) async throws -> Self {
    guard fullText, !Search.words(query).isEmpty else { return Self(query: query) }
    try await Task.sleep(for: .milliseconds(175))
    do {
      let rows: [SearchHit] = try await cli.decode(["search", "--include-partial"], query: query)
      try Task.checkCancellation()
      return Self(
        query: query, hits: Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
    } catch {
      try Task.checkCancellation()
      return Self(query: query, failed: true)
    }
  }
}

enum Search {
  static func fold(_ value: String) -> String {
    // Foundation can leave half-width kana with dakuten decomposed after NFKC.
    // Compose once more before doing literal UTF-16 range searches.
    value.precomposedStringWithCompatibilityMapping.precomposedStringWithCanonicalMapping
      .lowercased()
  }
  static func words(_ value: String) -> [String] {
    value.split(whereSeparator: { $0.isWhitespace }).map { fold(String($0)) }
  }
  static func matches(_ value: String, words: [String], body: SearchHit? = nil) -> Bool {
    if words.isEmpty { return true }
    let text = fold(value)
    return words.enumerated().allSatisfy { i, term in
      body?.matched.contains(i) == true || text.contains(term)
    }
  }

  // Map compatibility expansions and composed characters back to the original UTF-16
  // offsets, keeping both the visible spelling and AppKit text selection intact.
  static func ranges(_ value: String, words: [String]) -> [NSRange] {
    guard !words.isEmpty, !value.isEmpty else { return [] }
    let original = value as NSString
    let terms = Set(words.filter { !$0.isEmpty })
    var ranges = [NSRange]()
    // A term never spans a line. Don't allocate a character map for a whole
    // long note or normalize every grapheme on lines with no matches.
    original.enumerateSubstrings(
      in: NSRange(location: 0, length: original.length), options: .byLines
    ) {
      line, span, _, stop in
      if Task.isCancelled {
        stop.pointee = true
        return
      }
      guard let line else { return }
      let normalized = fold(line)
      let string = normalized as NSString
      var local = [NSRange]()
      for word in terms {
        var start = 0
        while start < string.length {
          let match = string.range(
            of: word, options: .literal,
            range: NSRange(location: start, length: string.length - start))
          if match.location == NSNotFound { break }
          start = NSMaxRange(match)
          local.append(match)
        }
      }
      guard !local.isEmpty else { return }
      if normalized.utf16.elementsEqual(line.utf16) || line.utf8.allSatisfy({ $0 < 128 }) {
        ranges.append(
          contentsOf: local.map {
            NSRange(location: span.location + $0.location, length: $0.length)
          })
        return
      }
      var offset = span.location
      var mapping = [NSRange]()
      for character in line {
        let raw = String(character)
        let range = NSRange(location: offset, length: raw.utf16.count)
        mapping.append(contentsOf: repeatElement(range, count: fold(raw).utf16.count))
        offset += range.length
      }
      for match in local where NSMaxRange(match) <= mapping.count {
        ranges.append(NSUnionRange(mapping[match.location], mapping[NSMaxRange(match) - 1]))
      }
    }
    var result: [NSRange] = []
    for range in ranges.sorted(by: { $0.location < $1.location }) {
      if let last = result.last, NSMaxRange(last) > range.location {
        result[result.count - 1] = NSUnionRange(last, range)
      } else {
        result.append(range)
      }
    }
    return result
  }

  static func highlighted(_ value: String, _ words: [String]) -> Text {
    guard !words.isEmpty else { return Text(value) }
    var text = AttributedString(value)
    for range in ranges(value, words: words) {
      if let r = Range(range, in: text) {
        text[r].backgroundColor = Color(nsColor: Theme.highlight)
        text[r].foregroundColor = Theme.text
      }
    }
    return Text(text)
  }
}
