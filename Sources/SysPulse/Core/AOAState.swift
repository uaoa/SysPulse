import Darwin
import Foundation

/// Що про важку роботу знає сам AOA: черга ноута, викладка, рендер відео.
///
/// Усе - маленькі файли, які скрипти AOA й так пишуть (`scripts/lib/heavySlot.mjs`, `scripts/lib/deploy-ui.sh`,
/// `scripts/deploy-auto.mjs`, `design/AOA-video/progress.mjs`). Лише читаємо: ні процесів, ні змін у AOA.
struct AOAState: Sendable, Equatable {
  /// Прогін, що тримає місце в черзі ноута.
  struct Slot: Sendable, Equatable {
    let name: String
    let pid: Int32
    var label: String?
    var startedAt: Date?
    var session: String?
    /// Звідки запустили: за текою впізнаємо проєкт.
    var cwd: String?
  }

  /// Хто чекає своєї черги.
  struct Ticket: Sendable, Equatable {
    let pid: Int32
    let label: String
    let priority: Int
    let since: Date
    var session: String?
    var cwd: String?
  }

  struct Deploy: Sendable, Equatable {
    let pid: Int32
    /// До "go" черга стоїть, поки викладка збирає на ноуті.
    var frozen = false
    var stage: String?
    var hint: String?
    var progress: Double?
    var remaining: TimeInterval?
    var startedAt: Date?
  }

  struct Render: Sendable, Equatable {
    let pid: Int32
    let project: String
    let phase: String
    let frame: Int
    let frames: Int
    let startedAt: Date?
  }

  var slots: [Slot] = []
  var queue: [Ticket] = []
  var deploy: Deploy?
  var renders: [Render] = []
  /// Чому чекає автовикладка; nil - заявки немає.
  var autoDeploy: String?

  /// Де що лежить. Змінні ті самі, що й у скриптах AOA, тож тести дивляться у свої теки.
  struct Paths: Sendable {
    var slots: String
    var deployLock: String
    var autoDeploy: String
    var renders: String

    static let live: Paths = {
      let env = ProcessInfo.processInfo.environment
      let home = NSHomeDirectory()
      let aoa = env["SYSPULSE_AOA_DIR"] ?? home + "/Desktop/Personal/Projects/AOA"
      return Paths(
        slots: env["AOA_HEAVY_SLOT_DIR"] ?? NSTemporaryDirectory() + "aoa-heavy-slots",
        deployLock: env["AOA_DEPLOY_LOCK"] ?? "/tmp/aoa-deploy.lock",
        autoDeploy: env["AOA_DEPLOY_AUTO_DIR"] ?? aoa + "/.deploy-logs/auto",
        renders: aoa + "/design/AOA-video/.render-status")
    }()
  }

  /// Квиток, який власник не оновлював довше, черги не тримає (те саме правило, що в heavySlot.mjs).
  private static let ticketStale: TimeInterval = 30

  static func read(
    from paths: Paths = .live, now: Date = Date(), alive: (Int32) -> Bool = AOAState.isAlive
  ) -> AOAState {
    var state = AOAState()
    for root in [paths.slots, paths.slots + "-sim"] {
      for name in list(root) {
        if name == "queue" {
          state.queue += tickets(root + "/queue", now: now, alive: alive)
        } else if let pid = pid(at: "\(root)/\(name)/pid"), alive(pid) {
          let run = json("\(root)/\(name)/run.json")
          state.slots.append(
            Slot(
              name: name, pid: pid, label: run?["label"] as? String,
              startedAt: millis(run?["startedAt"]), session: run?["session"] as? String,
              cwd: run?["cwd"] as? String))
        }
      }
    }
    state.queue = ordered(state.queue, now: now)

    state.deploy = readDeploy(from: paths, alive: alive)

    for name in list(paths.renders) where name.hasSuffix(".json") {
      guard let pid = Int32(name.dropLast(5)), alive(pid), let run = json("\(paths.renders)/\(name)"),
        run["finishedAt"] == nil
      else { continue }
      let jobs = run["jobs"] as? [[String: Any]] ?? []
      let total = { (key: String) in jobs.reduce(0) { $0 + Int(number($1[key]) ?? 0) } }
      let current = jobs.last { $0["phase"] as? String != "done" && $0["phase"] as? String != "queued" }
      state.renders.append(
        Render(
          pid: pid, project: run["project"] as? String ?? "відео",
          phase: current?["phase"] as? String ?? run["phase"] as? String ?? "",
          frame: total("frame"), frames: total("frames"), startedAt: millis(run["startedAt"])))
    }

    if json(paths.autoDeploy + "/request.json") != nil {
      state.autoDeploy =
        json(paths.autoDeploy + "/state.json")?["reason"] as? String ?? "перевіряє умови"
    }
    return state
  }

  /// Лише викладка: це єдине, що menu bar питає при закритому вікні. Без замка - один невдалий `open`.
  static func readDeploy(from paths: Paths = .live, alive: (Int32) -> Bool = AOAState.isAlive) -> Deploy? {
    guard let pid = pid(at: paths.deployLock + "/pid"), alive(pid) else { return nil }
    let live = json(paths.deployLock + "/live.json")
    let percent = number(live?["pct"]) ?? 0
    let remaining = number(live?["remS"]) ?? 0
    return Deploy(
      pid: pid,
      frozen: FileManager.default.fileExists(atPath: paths.deployLock + "/freeze"),
      stage: live?["label"] as? String, hint: live?["hint"] as? String,
      progress: percent > 0 ? min(1, percent / 100) : nil,
      remaining: remaining > 0 ? remaining : nil,
      startedAt: number(live?["startedAt"]).map { Date(timeIntervalSince1970: $0) })
  }

  /// Порядок старту - як у heavySlot.mjs: рівень, кожні 20 хв чекання піднімають на один, але не вище типчеку.
  static func ordered(_ queue: [Ticket], now: Date) -> [Ticket] {
    func rank(_ ticket: Ticket) -> Int {
      guard ticket.priority > 0 else { return ticket.priority }
      return max(1, ticket.priority - Int(now.timeIntervalSince(ticket.since) / 1200))
    }
    return queue.sorted { (rank($0), $0.since, $0.pid) < (rank($1), $1.since, $1.pid) }
  }

  static func isAlive(_ pid: Int32) -> Bool {
    pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
  }

  // ── Дрібне читання ────────────────────────────────────────────────────

  private static func tickets(_ dir: String, now: Date, alive: (Int32) -> Bool) -> [Ticket] {
    list(dir).compactMap { name in
      let file = "\(dir)/\(name)"
      guard let raw = json(file), let pid = number(raw["pid"]).map({ Int32($0) }), alive(pid),
        let label = raw["label"] as? String,
        let touched = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate]
          as? Date,
        now.timeIntervalSince(touched) < ticketStale
      else { return nil }
      return Ticket(
        pid: pid, label: label, priority: Int(number(raw["priority"]) ?? 2),
        since: millis(raw["since"]) ?? now, session: raw["session"] as? String, cwd: raw["cwd"] as? String)
    }
  }

  private static func list(_ dir: String) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
  }

  private static func pid(at file: String) -> Int32? {
    guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
    return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  private static func json(_ file: String) -> [String: Any]? {
    guard let data = FileManager.default.contents(atPath: file) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  }

  private static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

  private static func millis(_ value: Any?) -> Date? {
    number(value).map { Date(timeIntervalSince1970: $0 / 1000) }
  }
}
