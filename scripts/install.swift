// Run with "make install". Prepare and verify the replacement while the old
// recorder is still capturing. Never change the user's recording intent.
import AppKit
import Darwin
import Foundation

let id = "com.kazuhideoki.agent-listen"
let files = FileManager.default

struct Failure: LocalizedError {
  let errorDescription: String?
  init(_ text: String) { errorDescription = text }
}

@discardableResult
func run(_ path: String, _ args: [String]) throws -> String {
  let task = Process()
  task.executableURL = URL(fileURLWithPath: path)
  task.arguments = args
  let pipe = Pipe()
  task.standardOutput = pipe
  task.standardError = pipe
  try task.run()
  let data = pipe.fileHandleForReading.readDataToEndOfFile()
  task.waitUntilExit()
  let output = String(decoding: data, as: UTF8.self)
  guard task.terminationStatus == 0 else { throw Failure("\(path) failed. \(output)") }
  return output
}

struct Build {
  let version: String
  let number: Int
  let requirement: String?

  init(_ app: URL) throws {
    let plist = app.appendingPathComponent("Contents/Info.plist")
    let data = try Data(contentsOf: plist)
    guard
      let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
      info["CFBundleIdentifier"] as? String == id,
      info["CFBundleExecutable"] as? String == "AgentListen",
      let version = info["CFBundleShortVersionString"] as? String,
      let build = info["CFBundleVersion"] as? String, let number = Int(build),
      files.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/agent-listen").path)
    else { throw Failure("Not an Agent Listen application at \(app.path)") }
    try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    self.version = version
    self.number = number
    let signature = try run("/usr/bin/codesign", ["-d", "--verbose=4", "-r-", app.path])
    if signature.contains("Signature=adhoc") {
      requirement = nil
    } else {
      let prefix = "designated => "
      guard let line = signature.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else {
        throw Failure("Cannot determine the signing requirement of \(app.path)")
      }
      requirement = String(line.dropFirst(prefix.count))
    }
  }
}

func running(_ target: URL) -> NSRunningApplication? {
  NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
    $0.bundleURL?.resolvingSymlinksInPath().path == target.path && !$0.isTerminated
  }
}

func waitFor(_ condition: () -> Bool) -> Bool {
  let timeout = ProcessInfo.processInfo.systemUptime + 15
  while !condition() {
    if ProcessInfo.processInfo.systemUptime >= timeout { return false }
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
  }
  return true
}

func install(_ source: URL, in directory: URL) throws {
  let target = directory.appendingPathComponent("AgentListen.app")
  let sourcePath = source.resolvingSymlinksInPath().path
  guard source.pathExtension == "app", files.fileExists(atPath: source.appendingPathComponent("Contents/Info.plist").path),
        directory.path != sourcePath, !directory.path.hasPrefix(sourcePath + "/") else {
    throw Failure("Choose an existing .app bundle and a separate installation directory.")
  }
  guard target.path == target.resolvingSymlinksInPath().path,
        (try? files.destinationOfSymbolicLink(atPath: target.path)) == nil else {
    throw Failure("Refusing to replace a symlink at \(target.path)")
  }
  let fd = open(directory.path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_DIRECTORY)
  guard fd >= 0 else { throw Failure("Cannot lock \(directory.path). Check the directory and other installs.") }
  defer { close(fd) }
  let old = files.fileExists(atPath: target.path) ? try Build(target) : nil
  let stage = directory.appendingPathComponent(".agent-listen-\(UUID().uuidString)")
  try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  var cleanup = true
  defer { if cleanup { try? files.removeItem(at: stage) } }
  let prepared = stage.appendingPathComponent("AgentListen.app")
  try run("/usr/bin/ditto", [source.path, prepared.path])
  let next = try Build(prepared)
  if let old {
    guard next.number >= old.number, next.version.compare(old.version, options: .numeric) != .orderedAscending else {
      throw Failure("Refusing to downgrade \(old.version) (\(old.number)) to \(next.version) (\(next.number)).")
    }
    if let requirement = old.requirement {
      try run("/usr/bin/codesign", ["--verify", "--strict", "-R", "=" + requirement, prepared.path])
    }
    if files.contentsEqual(atPath: target.path, andPath: prepared.path) {
      print("Agent Listen \(next.version) already installed at \(target.path)")
      return
    }
  }
  let previous = running(target)
  if let previous {
    guard previous.terminate(), waitFor({ previous.isTerminated }) else {
      throw Failure("Agent Listen did not quit. The installed application was not replaced.")
    }
  }

  // Exchange on one volume. The previous bundle remains available for rollback.
  let mode = UInt32(old == nil ? RENAME_EXCL : RENAME_SWAP)
  if renamex_np(prepared.path, target.path, mode) != 0 {
    let message = String(cString: strerror(errno))
    if previous != nil { _ = try? run("/usr/bin/open", ["-g", target.path]) }
    throw Failure("Could not install Agent Listen. \(message)")
  }
  if previous != nil {
    do {
      try run("/usr/bin/open", ["-g", target.path])
      guard waitFor({ running(target)?.isFinishedLaunching == true }) else {
        throw Failure("Updated app did not finish launching.")
      }
    } catch {
      if running(target) != nil || old == nil || renamex_np(prepared.path, target.path, mode) != 0 {
        cleanup = false
        throw Failure("Check the app at \(target.path). Previous bundle retained at \(prepared.path).")
      }
      try run("/usr/bin/open", ["-g", target.path])
      throw Failure("Restored the previous application. \(error.localizedDescription)")
    }
  }
  print("Installed Agent Listen \(next.version) (\(next.number)) at \(target.path)")
}

do {
  let args = CommandLine.arguments
  guard args.count == 3, !args[1].isEmpty, !args[2].isEmpty else {
    throw Failure("Use make install [APP=/path/to/AgentListen.app] [INSTALL_DIR=/Applications]")
  }
  try install(URL(fileURLWithPath: args[1]), in: URL(fileURLWithPath: args[2]).resolvingSymlinksInPath())
} catch {
  FileHandle.standardError.write(Data("Install failed. \(error.localizedDescription)\n".utf8))
  exit(1)
}
