import SwiftUI

struct CoverageBar: View {
  var gaps: [Range<Double>]
  var progress: Double?
  var body: some View {
    GeometryReader { geo in
      let height: CGFloat = progress == nil ? 10 : 6
      let width = max(0, geo.size.width)
      let elapsed = width * min(1, max(0, progress ?? 1))
      ZStack(alignment: .leading) {
        ZStack(alignment: .leading) {
          Rectangle().fill(Theme.line)
          Rectangle().fill(Theme.accent).frame(width: elapsed)
          ForEach(gaps.indices, id: \.self) { index in
            let gap = gaps[index]
            Rectangle().fill(Color(nsColor: .adaptive(0xe39830, 0xffbf60)))
              .frame(width: max(2, width * (gap.upperBound - gap.lowerBound)))
              .offset(x: width * gap.lowerBound)
          }
        }.frame(height: height).clipShape(Capsule())
        if progress != nil {
          Circle().fill(Theme.accent).overlay(Circle().stroke(Theme.surface, lineWidth: 1.5))
            .frame(width: 13, height: 13).shadow(color: .black.opacity(0.14), radius: 2, y: 1)
            .offset(x: max(0, min(width - 13, elapsed - 6.5)))
        }
      }.frame(height: geo.size.height)
    }.frame(height: progress == nil ? 12 : 26)
  }
}

private struct SeekTrack: View {
  let item: Recording
  let position: Double
  let ja: Bool
  @Binding var dragging: Double?
  let seek: (Double) -> Void
  @ViewState private var gaps: [Range<Double>] = []
  @ViewState private var hover: CGFloat?
  var body: some View {
    GeometryReader { geo in
      let width = max(1, geo.size.width)
      CoverageBar(gaps: gaps, progress: position / item.duration)
        .contentShape(Rectangle())
        .gesture(
          DragGesture(minimumDistance: 0).onChanged { event in
            dragging = min(1, max(0, event.location.x / width)) * item.duration
          }.onEnded { event in
            seek(min(1, max(0, event.location.x / width)) * item.duration)
            dragging = nil
          }
        )
        .onContinuousHover { phase in
          switch phase {
          case .active(let point): hover = point.x
          case .ended: hover = nil
          }
        }
        .overlay(alignment: .topLeading) {
          if let hover {
            let fraction = min(1, max(0, hover / width))
            let gap = gaps.contains(where: { $0.contains(fraction) })
            Text(
              clockText(item.start_ms + Int(item.duration * fraction * 1000))
                + (gap ? (ja ? " 欠損" : " Gap") : "")
            )
            .font(Theme.small.monospacedDigit()).foregroundStyle(.white)
            .padding(6).background(Theme.snack, in: RoundedRectangle(cornerRadius: 5))
            .offset(x: min(width - 80, max(0, hover - 40)), y: -24).allowsHitTesting(false)
          }
        }
    }.frame(height: 26).onChange(of: item.id, initial: true) { gaps = item.gapFractions() }
      .accessibilityElement().accessibilityLabel(ja ? "再生位置" : "Playback position")
      .accessibilityValue(length(position)).accessibilityAdjustableAction { direction in
        seek(position + (direction == .increment ? 5 : -5))
      }
  }
}

struct PlayerBar: View {
  @ObservedObject var player: Playback
  let ja: Bool
  let reveal: (String) -> Void
  @ViewState private var dragging: Double?
  private func tr(_ en: String, _ jp: String) -> String { ja ? jp : en }
  var body: some View {
    if let item = player.recording {
      Rectangle().fill(Theme.line).frame(height: 1)
      if player.failed {
        InlineNotice(
          message: tr("Cannot play this audio.", "この音声を再生できません。"), ja: ja,
          retry: { player.play(item, title: player.title, at: player.position) }
        ).padding(.horizontal, 16)
      }
      HStack(spacing: 12) {
        Button {
          reveal(item.id)
        } label: {
          VStack(alignment: .leading, spacing: 5) {
            Text(player.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            HStack(spacing: 5) {
              Text(date(item.start_ms), style: .date).lineLimit(1)
              if !item.complete {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                  .help(tr("Amber shows gaps", "オレンジは録音の欠損区間です"))
              }
            }.font(Theme.small).foregroundStyle(Theme.muted)
          }.frame(minWidth: 100, idealWidth: 170, maxWidth: 200, alignment: .leading)
        }.buttonStyle(.plain).help(tr("Show recording", "保存音声を表示"))
        HStack(spacing: 4) {
          ToolButton("gobackward.5", tr("Back 5s", "5秒戻る") + "  ⌘⌥←") {
            player.seek(player.position - 5)
          }
          let active = player.playing && player.sampling == nil
          Button {
            player.toggle()
          } label: {
            Image(systemName: active ? "pause.fill" : "play.fill")
              .foregroundStyle(.white).frame(width: 36, height: 36).background(
                Theme.action, in: Circle())
          }.buttonStyle(.plain).help(tr("Play / Pause", "再生・一時停止") + "  ⌘⌥P")
            .accessibilityLabel(active ? tr("Pause", "一時停止") : tr("Play", "再生"))
          ToolButton("goforward.5", tr("Forward 5s", "5秒進む") + "  ⌘⌥→") {
            player.seek(player.position + 5)
          }
        }
        let time = dragging ?? player.position
        Text(clockText(item.start_ms + Int(time * 1000))).fixedSize()
        SeekTrack(item: item, position: time, ja: ja, dragging: $dragging, seek: player.seek).frame(
          minWidth: 70)
        Text(clockText(item.end_ms)).foregroundStyle(Theme.muted).fixedSize()
        Menu {
          ForEach([Float(0.75), 1, 1.25, 1.5, 1.75, 2], id: \.self) { value in
            Button {
              player.speed = value
            } label: {
              if value == player.speed {
                Label("\(value.formatted())×", systemImage: "checkmark")
              } else {
                Text("\(value.formatted())×")
              }
            }
          }
        } label: {
          Text("\(player.speed.formatted())×")
        }
        .menuStyle(.borderlessButton).fixedSize().frame(width: 64).help(tr("Speed", "再生速度"))
        ToolButton("xmark", tr("Close player", "プレイヤーを閉じる")) { player.close() }
      }.font(Theme.small.monospacedDigit()).padding(.horizontal, 18).padding(.vertical, 14)
        .onReceive(Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()) { _ in
          player.tick()
        }
        .onChange(of: item.id) { dragging = nil }
    }
  }
}

struct SamplePlayer: View {
  @ObservedObject var player: Playback
  let speaker: Speaker
  let ja: Bool
  var body: some View {
    let active = player.sampling == speaker.id
    HStack(spacing: 12) {
      Button {
        player.preview(speaker.id)
      } label: {
        Label(
          active ? (ja ? "停止" : "Stop") : (ja ? "試聴" : "Listen"),
          systemImage: active ? "stop.fill" : "play.fill")
      }.buttonStyle(ControlStyle(kind: .primary))
      TimelineView(.periodic(from: .now, by: active ? 0.15 : 60)) { _ in
        let duration = max(0.01, speaker.seconds ?? player.sampleDuration)
        let position = active ? player.samplePosition : 0
        HStack(spacing: 12) {
          Slider(value: Binding(get: { position }, set: player.seekSample), in: 0...duration)
            .disabled(!active).accessibilityLabel(ja ? "試聴位置" : "Sample position")
          Text("\(length(position)) / \(length(duration))").font(Theme.small.monospacedDigit())
            .foregroundStyle(Theme.muted)
        }
      }
    }.padding(16).panel()
    if player.failedSample == speaker.id {
      InlineNotice(
        message: ja ? "話者音声を再生できません。" : "Sample unavailable.", ja: ja,
        retry: { player.preview(speaker.id) })
    }
  }
}
