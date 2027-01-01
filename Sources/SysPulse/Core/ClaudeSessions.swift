import AppKit
import Darwin
import Foundation

/// Сесії Claude Code.
///
/// Claude Code сам веде `~/.claude/sessions/<pid>.json`: назва розмови, тека, чим зайнята і відколи. Файл малий
/// і привʼязаний до pid, тож видно кожну сесію окремо, навіть коли в одній теці їх пʼять.
enum ClaudeSessions {
  enum State: Sendable, Equatable {
    /// Виконує запит.
    case working
    /// Зупинилась і чекає відповіді чи дозволу.
    case asking
    /// Відповіла, черга за людиною.
    case idle
  }

  struct Session: Sendable, Equatable {
    let pid: Int32
    let id: String
    let title: String
    let directory: String
    let state: State
    /// Відколи триває цей стан.
    let since: Date
    /// Де живе: "claude-vscode", "cli" чи інше.
    var entrypoint: String? = nil
  }

  private static let root = NSHomeDirectory() + "/.claude/sessions"

  static func read(from dir: String = root, alive: (Int32) -> Bool = AOAState.isAlive) -> [Session] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
    return names.compactMap { name in
      guard name.hasSuffix(".json"), let pid = Int32(name.dropLast(5)), alive(pid),
        let data = FileManager.default.contents(atPath: "\(dir)/\(name)")
      else { return nil }
      return parse(data, pid: pid)
    }
  }

  static func parse(_ data: Data, pid: Int32) -> Session? {
    guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let directory = raw["cwd"] as? String ?? ""
    let folder = (directory as NSString).lastPathComponent
    let status = raw["status"] as? String
    let millis = (raw["statusUpdatedAt"] ?? raw["updatedAt"] ?? raw["startedAt"]) as? NSNumber
    return Session(
      pid: pid, id: raw["sessionId"] as? String ?? "",
      title: raw["name"] as? String ?? (folder.isEmpty ? "Нова сесія" : folder),
      directory: directory,
      state: status == "busy" ? .working : (status == "idle" || status == nil ? .idle : .asking),
      since: millis.map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? Date(),
      entrypoint: raw["entrypoint"] as? String)
  }

  /// Посилання на саму розмову у VS Code. Відкриту вкладку розширення показує, закриту відкриває.
  static func link(_ id: String) -> URL? {
    UUID(uuidString: id) == nil ? nil : URL(string: "vscode://anthropic.claude-code/open?session=\(id)")
  }

  /// Вікно, в якому живе розмова: посилання приймає те, що зверху, а в чужому вікні почалася б друга копія розмови.
  static func window(for directory: String, among folders: [String]) -> String? {
    folders.filter { directory == $0 || directory.hasPrefix($0 + "/") }.max { $0.count < $1.count }
  }

  /// Підняти застосунок, у якому живе сесія. Конкретне вікно термінала ззовні активувати не дають.
  @MainActor
  static func focus(pid: Int32, directory: String, parents: [Int32: Int32]) {
    var current = pid
    for _ in 0..<8 where current > 1 {
      if let app = NSRunningApplication(processIdentifier: current), app.activationPolicy == .regular {
        app.activate()
        return
      }
      current = parents[current] ?? 0
    }
    NSWorkspace.shared.open(URL(fileURLWithPath: directory))
  }
}
