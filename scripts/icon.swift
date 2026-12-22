import AppKit

// A circular replay arrow around a five-bar waveform.
func render(_ pixels: Int) throws -> Data {
  let image = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  defer { NSGraphicsContext.restoreGraphicsState() }
  let ns = NSGraphicsContext(bitmapImageRep: image)!
  NSGraphicsContext.current = ns
  let c = ns.cgContext
  c.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
  let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
  let body = NSBezierPath(roundedRect: rect, xRadius: 192, yRadius: 192)
  c.saveGState()
  c.setShadow(
    offset: CGSize(width: 0, height: -13), blur: 27,
    color: NSColor.black.withAlphaComponent(0.27).cgColor)
  NSColor.black.setFill()
  body.fill()
  c.restoreGState()
  NSGradient(
    starting: NSColor(srgbRed: 0.21, green: 0.28, blue: 0.48, alpha: 1),
    ending: NSColor(srgbRed: 0.035, green: 0.06, blue: 0.15, alpha: 1))!.draw(in: body, angle: -82)
  let mint = NSColor(srgbRed: 0.35, green: 0.93, blue: 0.81, alpha: 1)
  mint.setStroke()
  let arrow = NSBezierPath()
  arrow.appendArc(withCenter: CGPoint(x: 512, y: 512), radius: 262, startAngle: 187, endAngle: 500)
  arrow.lineWidth = pixels <= 32 ? 65 : 54
  arrow.lineCapStyle = .round
  arrow.stroke()
  let head = NSBezierPath()
  head.move(to: .init(x: 298, y: 786))
  head.line(to: .init(x: 301, y: 668))
  head.line(to: .init(x: 418, y: 680))
  head.lineJoinStyle = .round
  head.lineCapStyle = .round
  head.lineWidth = arrow.lineWidth
  head.stroke()
  let heights: [CGFloat] = pixels <= 32 ? [148, 300, 188] : [84, 208, 324, 180, 88]
  let width: CGFloat = pixels <= 32 ? 62 : 45
  for (i, height) in heights.enumerated() {
    let x = 512 + (CGFloat(i) - CGFloat(heights.count - 1) / 2) * width * 1.62
    let bar = NSBezierPath(
      roundedRect: CGRect(x: x - width / 2, y: 512 - height / 2, width: width, height: height),
      xRadius: width / 2, yRadius: width / 2)
    NSColor.white.setFill()
    bar.fill()
  }
  ns.flushGraphics()
  return image.representation(using: .png, properties: [:])!
}

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
for n in [16, 32, 128, 256, 512] {
  for scale in 1...2 {
    let name = "icon_\(n)x\(n)" + (scale == 1 ? "" : "@2x") + ".png"
    try render(n * scale).write(to: directory.appendingPathComponent(name))
  }
}
