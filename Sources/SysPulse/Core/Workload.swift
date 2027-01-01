import Foundation

/// Одна модель на все вікно: хто скільки бере.
///
/// Кожен процес належить рівно одному рядку, тож суми не подвоюються: прогін, який запустила сесія Claude, - це
/// робота, а не памʼять сесії; `vitest` усередині викладки - частина викладки. Тут лише обчислення, без звернень
/// до системи, тому все це перевіряють тести.
struct Workload: Sendable {
  /// Те, що можна зупинити: pid разом із часом старту, щоб не влучити в чужий процес із тим самим номером.
  struct Target: Sendable, Hashable {
    let pid: Int32
    let started: Date
  }

  struct Usage: Sendable, Equatable {
    var cpu = 0.0
    var memory: UInt64 = 0
    static func += (a: inout Usage, b: Usage) {
      a.cpu += b.cpu
      a.memory += b.memory
    }
  }

  struct Job: Identifiable, Sendable {
    let id: String
    let kind: JobKind
    let title: String
    var detail: String?
    /// Проєкт, для якого це робиться.
    var project: String?
    /// Назва сесії Claude, що це запустила.
    var owner: String?
    var progress: Double?
    var remaining: TimeInterval?
    var startedAt: Date
    var usage: Usage
    var targets: [Target]
    /// Викладку звідси не спиняємо: обірвана посередині, вона лишає прод наполовину оновленим.
    var stoppable: Bool { kind != .deploy }
  }

  struct Waiting: Identifiable, Sendable {
    let id: String
    let kind: JobKind
    let title: String
    let reason: String
    var project: String?
    var owner: String?
    let since: Date
    var targets: [Target]
  }

  struct SessionRow: Identifiable, Sendable {
    var id: Int32 { session.pid }
    let session: ClaudeSessions.Session
    var usage: Usage
    let target: Target
  }

  struct AppGroup: Identifiable, Sendable {
    var id: String { name }
    let name: String
    var usage: Usage
    var members: [ProcessInfo_]
    /// Служби macOS не зупиняємо.
    var stoppable: Bool { name != ProcessNames.system }
  }

  struct Suggestion: Identifiable, Sendable {
    let id: String
    let title: String
    let reason: String
    let memory: UInt64
    let targets: [Target]
    var simulators = false
    /// Точно нікому не потрібне - позначено одразу. Де можлива втрата чи потрібне рішення, позначку ставить людина.
    var safe = false
    /// Застосунок закриваємо як Cmd+Q: він сам спитає про незбережене.
    var quit = false
    /// Мʼяку зупинку ігнорує, а власного стану не має.
    var force = false
  }

  var jobs: [Job] = []
  var queue: [Waiting] = []
  var sessions: [SessionRow] = []
  var apps: [AppGroup] = []
  var suggestions: [Suggestion] = []

  /// Без активності довше за це сесія вважається забутою.
  static let idleSession: TimeInterval = 8 * 3600
  private static let stuckRuntime: TimeInterval = 6 * 3600

  private enum Owner: Equatable {
    case session(Int32)
    case job(Int32)
    case app(String)
  }

  init() {}

  init(
    processes: [ProcessInfo_], sessions known: [ClaudeSessions.Session], aoa: AOAState,
    onBattery: Bool, now: Date = Date()
  ) {
    let byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
    let sessionByPid = Dictionary(known.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
    let sessionFolder = Dictionary(known.map { ($0.id, $0.directory) }, uniquingKeysWith: { first, _ in first })
    let sessionTitle = Dictionary(known.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })

    var roots: [Int32: JobClassifier.Match] = [:]
    for process in processes {
      if let match = process.identity.match { roots[process.pid] = match }
    }
    func adopt(_ pid: Int32, _ kind: JobKind, _ title: String) {
      if roots[pid] == nil, byPid[pid] != nil { roots[pid] = .init(kind: kind, title: title) }
    }
    for slot in aoa.slots {
      let named = JobClassifier.describe(label: slot.label ?? (slot.name == "build" ? "next build" : slot.name))
      adopt(slot.pid, named.kind, named.title)
    }
    for ticket in aoa.queue {
      let named = JobClassifier.describe(label: ticket.label)
      adopt(ticket.pid, named.kind, named.title)
    }
    for render in aoa.renders { adopt(render.pid, .video, "Відео \"\(render.project)\"") }
    if let deploy = aoa.deploy { roots[deploy.pid] = .init(kind: .deploy, title: "Викладка AOA") }

    // ── Чий це процес ────────────────────────────────────────────────────
    // Робота - найвищий її предок, але не вище сесії Claude, яка її запустила.
    var memo: [Int32: Owner] = [:]
    func owner(_ pid: Int32) -> Owner? {
      if let done = memo[pid] { return done }
      guard let process = byPid[pid] else { return nil }
      let own = process.identity.app
      memo[pid] = .app(own)  // захист від циклу, якщо pid перевикористали між читаннями
      let parent = process.ppid > 1 ? owner(process.ppid) : nil
      let result: Owner
      if sessionByPid[pid] != nil {
        result = .session(pid)
      } else if case .job = parent {
        result = parent!
      } else if roots[pid] != nil {
        result = .job(pid)
      } else if case .session = parent {
        result = parent!
      } else if case .app(let name) = parent, name != ProcessNames.system {
        result = .app(name)
      } else {
        result = .app(own)
      }
      memo[pid] = result
      return result
    }

    var trees: [Int32: [ProcessInfo_]] = [:]
    var sessionUsage: [Int32: Usage] = [:]
    var groups: [String: AppGroup] = [:]
    func toApp(_ name: String, _ process: ProcessInfo_) {
      groups[name, default: AppGroup(name: name, usage: Usage(), members: [])].members.append(process)
      groups[name]!.usage += Usage(cpu: process.cpu, memory: process.memory)
    }
    for process in processes {
      switch owner(process.pid) {
      case .job(let root): trees[root, default: []].append(process)
      case .session(let pid):
        sessionUsage[pid, default: Usage()] += Usage(cpu: process.cpu, memory: process.memory)
      case .app(let name): toApp(name, process)
      case nil: break
      }
    }

    func launcher(of pid: Int32) -> String? {
      var current = byPid[pid]?.ppid ?? 0
      for _ in 0..<40 where current > 1 {
        if let session = sessionByPid[current] { return session.title }
        current = byPid[current]?.ppid ?? 0
      }
      return nil
    }
    /// Тека прогону з черги, далі тека самого процесу чи його нащадків, далі тека сесії, що це запустила.
    func project(_ root: ProcessInfo_, tree: [ProcessInfo_], cwd: String?, session: String?) -> String? {
      if let name = ProcessNames.project(at: cwd) ?? ProcessNames.project(of: root) { return name }
      if let name = tree.lazy.compactMap({ ProcessNames.project(of: $0) }).first { return name }
      if let name = ProcessNames.project(at: session.flatMap { sessionFolder[$0] }) { return name }
      var current = root.ppid
      for _ in 0..<40 where current > 1 {
        if let session = sessionByPid[current] { return ProcessNames.project(at: session.directory) }
        current = byPid[current]?.ppid ?? 0
      }
      return nil
    }
    func target(_ process: ProcessInfo_) -> Target { Target(pid: process.pid, started: process.started) }

    // ── Роботи й черга ───────────────────────────────────────────────────
    var found: [Job] = []
    var waiting: [(order: Int, row: Waiting)] = []
    for (root, tree) in trees {
      guard let match = roots[root], let process = byPid[root] else { continue }
      let pids = Set(tree.map(\.pid))
      let slot = aoa.slots.filter { pids.contains($0.pid) }.max { ($0.label == nil ? 0 : 1) < ($1.label == nil ? 0 : 1) }
      let usage = tree.reduce(into: Usage()) { $0 += Usage(cpu: $1.cpu, memory: $1.memory) }
      let targets = tree.map(target)
      let session = (slot?.session).flatMap { sessionTitle[$0] } ?? launcher(of: root)

      if slot == nil, let at = aoa.queue.firstIndex(where: { pids.contains($0.pid) }) {
        let ticket = aoa.queue[at]
        let named = JobClassifier.describe(label: ticket.label)
        waiting.append(
          (at, Waiting(
            id: "wait-\(root)", kind: named.kind, title: named.title,
            reason: Self.reason(at: at, aoa: aoa),
            project: project(process, tree: tree, cwd: ticket.cwd, session: ticket.session),
            owner: ticket.session.flatMap { sessionTitle[$0] } ?? session, since: ticket.since, targets: targets)))
        continue
      }
      if match.wrapper, tree.count == 1, slot == nil {
        // Обгортка без дітей ще нічого не робить: `when-powered` чекає зарядку, `run-once` - такий самий прогін.
        let power = match.kind == .other
        waiting.append(
          (1000, Waiting(
            id: "wait-\(root)", kind: match.kind, title: match.title,
            reason: power ? (onBattery ? "чекає зарядку" : "стартує") : "такий самий прогін уже йде",
            project: project(process, tree: tree, cwd: nil, session: nil),
            owner: session, since: process.started, targets: targets)))
        continue
      }
      if match.service, usage.cpu < 0.1 {
        for member in tree { toApp("Xcode", member) }
        continue
      }

      // Найточніша назва: мітка черги, далі сама команда всередині обгортки.
      var kind = match.kind
      var title = match.title
      if let label = slot?.label, match.kind != .deploy {
        (kind, title) = JobClassifier.describe(label: label)
      }
      if kind == .other, let inner = tree.compactMap({ roots[$0.pid] }).filter({ !$0.wrapper }).min(by: { $0.kind < $1.kind }) {
        (kind, title) = (inner.kind, inner.title)
      }

      var job = Job(
        id: "job-\(root)", kind: kind, title: title,
        project: kind == .deploy ? nil : project(process, tree: tree, cwd: slot?.cwd, session: slot?.session), owner: session,
        startedAt: slot?.startedAt ?? process.started, usage: usage, targets: targets)
      if let deploy = aoa.deploy, pids.contains(deploy.pid) {
        job.detail = [deploy.stage, deploy.hint].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        job.progress = deploy.progress
        job.remaining = deploy.remaining
        job.startedAt = deploy.startedAt ?? job.startedAt
      } else if let render = aoa.renders.first(where: { pids.contains($0.pid) }) {
        if render.frames > 0 {
          job.progress = min(1, Double(render.frame) / Double(render.frames))
          job.detail = "кадр \(render.frame) з \(render.frames)"
        } else {
          job.detail = render.phase == "voice" ? "озвучка" : "готує кадри"
        }
        job.startedAt = render.startedAt ?? job.startedAt
      }
      found.append(job)
    }
    jobs = Self.merged(found).sorted { ($0.kind, $0.startedAt) < ($1.kind, $1.startedAt) }
    queue = waiting.sorted { ($0.order, $0.row.since) < ($1.order, $1.row.since) }.map(\.row)
    if let reason = aoa.autoDeploy, aoa.deploy == nil {
      queue.append(
        Waiting(id: "auto-deploy", kind: .deploy, title: "Автовикладка", reason: reason, since: now, targets: []))
    }

    // ── Сесії й застосунки ───────────────────────────────────────────────
    sessions = known.compactMap { session in
      guard let process = byPid[session.pid] else { return nil }
      return SessionRow(session: session, usage: sessionUsage[session.pid] ?? Usage(), target: target(process))
    }
    .sorted { a, b in
      let rank = { (state: ClaudeSessions.State) in state == .asking ? 0 : (state == .working ? 1 : 2) }
      return (rank(a.session.state), b.session.since) < (rank(b.session.state), a.session.since)
    }
    apps = groups.values
      .map { group in
        var group = group
        group.members.sort { $0.memory > $1.memory }
        return group
      }
      .sorted { ($0.usage.memory, $0.name) > ($1.usage.memory, $1.name) }

    suggestions = Self.suggest(jobs: jobs, sessions: sessions, apps: apps, now: now)
  }

  /// Чому прогін ще не йде - ті самі причини, що в heavySlot.mjs, від найсильнішої.
  private static func reason(at index: Int, aoa: AOAState) -> String {
    if aoa.deploy?.frozen == true { return "після викладки" }
    if index > 0 { return "\(index + 1)-й у черзі" }
    if aoa.slots.contains(where: { $0.name == "build" }) { return "після збірки сайту" }
    return "наступний"
  }

  /// Симулятор - це кілька дерев процесів, а збірка Xcode тримає свою службу окремо від `xcodebuild`.
  /// Людині це одна робота.
  private static func merged(_ jobs: [Job]) -> [Job] {
    var result: [Job] = []
    for job in jobs.sorted(by: { ($0.owner == nil ? 1 : 0, $0.startedAt) < ($1.owner == nil ? 1 : 0, $1.startedAt) }) {
      let joins = job.kind == .simulator || (job.kind == .ios && job.owner == nil)
      if joins, let at = result.firstIndex(where: { $0.kind == job.kind }) {
        result[at].usage += job.usage
        result[at].targets += job.targets
        result[at].startedAt = min(result[at].startedAt, job.startedAt)
      } else {
        result.append(job)
      }
    }
    return result
  }

  // ── Що можна звільнити ─────────────────────────────────────────────────

  /// Залишки, які самі по собі ніхто не запускає у фоні: без батька вони вже нікому не потрібні.
  private static let leftovers: Set<String> = ["log", "esbuild", "chrome-headless-shell", "vitest"]
  private static let runtimes: Set<String> = ["node", "bun", "python", "python3", "Python", "deno", "ruby"]
  /// Помічники macOS, що накопичуються копіями і самі не йдуть. Система запускає їх знову на першу вимогу.
  private static let pilingUp: Set<String> = ["SetStoreUpdateService"]
  /// VS Code не пропонуємо: у ньому живуть сесії Claude.
  private static let keepOpen: Set<String> = [ProcessNames.system, "VS Code", "SysPulse", "Claude Code", "Xcode", "PostgreSQL", "Redis"]
  private static let heavyApp: UInt64 = 400 * 1_048_576

  private static func suggest(
    jobs: [Job], sessions: [SessionRow], apps: [AppGroup], now: Date
  ) -> [Suggestion] {
    var result: [Suggestion] = []

    let forgotten = sessions.filter {
      $0.session.state == .idle && now.timeIntervalSince($0.session.since) > idleSession
    }
    if !forgotten.isEmpty {
      result.append(
        Suggestion(
          id: "sessions", title: Format.count(forgotten.count, "забута сесія Claude", "забуті сесії Claude", "забутих сесій Claude"),
          reason: "Без діла понад 8 годин. Розмову можна відкрити знову.",
          memory: forgotten.reduce(0) { $0 + $1.usage.memory }, targets: forgotten.map(\.target)))
    }

    let iosBusy = jobs.contains { $0.kind == .ios }
    for job in jobs where job.kind == .simulator && job.owner == nil && !iosBusy {
      if job.usage.cpu < 0.05, now.timeIntervalSince(job.startedAt) > 1800 {
        result.append(
          Suggestion(
            id: "simulator", title: "Симулятор iOS без діла", reason: "Увімкнений, але нічого не робить.",
            memory: job.usage.memory, targets: job.targets, simulators: true, safe: true))
      }
    }
    for job in jobs where job.kind == .server && job.owner == nil {
      if job.usage.cpu < 0.02, now.timeIntervalSince(job.startedAt) > 4 * 3600 {
        result.append(
          Suggestion(
            id: "server-\(job.id)", title: [job.title, job.project].compactMap { $0 }.joined(separator: " · "), reason: "Сервер без діла, запущений \(Format.duration(now.timeIntervalSince(job.startedAt))) тому.",
            memory: job.usage.memory, targets: job.targets))
      }
    }

    let loose = apps.flatMap(\.members).filter {
      $0.ppid == 1 && leftovers.contains($0.name) && $0.runtime(at: now) > 3600
    }
    if !loose.isEmpty {
      result.append(
        Suggestion(
          id: "leftovers", title: Format.count(loose.count, "залишений процес", "залишені процеси", "залишених процесів"),
          reason: "\(Set(loose.map(\.name)).sorted().joined(separator: ", ")): запустила програма, якої вже немає.",
          memory: loose.reduce(0) { $0 + $1.memory },
          targets: loose.map { Target(pid: $0.pid, started: $0.started) }, safe: true))
    }

    // Скрипт проєкту, чий термінал чи сесія вже закриті. Ним ще може хтось користуватись через порт, тож без позначки.
    for process in apps.flatMap(\.members)
    where process.ppid == 1 && runtimes.contains(process.name) && process.runtime(at: now) > 2 * 3600 {
      guard let project = ProcessNames.project(of: process), process.cpuTime / process.runtime(at: now) < 0.01 else { continue }
      result.append(
        Suggestion(
          id: "script-\(process.pid)", title: "\(process.name) · \(project)",
          reason: "Працює без вікна \(Format.duration(process.runtime(at: now))) і майже нічого не робить.",
          memory: process.memory, targets: [Target(pid: process.pid, started: process.started)]))
    }

    // Найсвіжішу копію лишаємо: нею можуть користуватись просто зараз.
    let copies = Dictionary(
      grouping: apps.flatMap(\.members).filter { pilingUp.contains($0.name) || pilingUp.contains(($0.identity.path as NSString).lastPathComponent) },
      by: \.identity.path)
    for (path, group) in copies {
      let idle = group.filter { $0.cpu < 0.01 && $0.runtime(at: now) > 600 }
      guard idle.count > 3 else { continue }
      let name = (path as NSString).lastPathComponent
      result.append(
        Suggestion(
          id: "copies-\(name)", title: Format.count(idle.count, "зайва копія служби macOS", "зайві копії служби macOS", "зайвих копій служби macOS"),
          reason: "\(name): накопичились і стоять без діла. Потрібну macOS запустить сама.",
          memory: idle.reduce(0) { $0 + $1.memory }, targets: idle.map { Target(pid: $0.pid, started: $0.started) }, safe: true, force: true))
    }

    for app in apps where app.usage.memory > heavyApp && !keepOpen.contains(app.name) {
      // Головний процес застосунку: його нащадки закриються разом з ним.
      let pids = Set(app.members.map(\.pid))
      guard let main = app.members.first(where: { !pids.contains($0.ppid) && $0.identity.path.contains(".app/Contents/MacOS/") })
      else { continue }
      result.append(
        Suggestion(
          id: "quit-\(app.name)", title: "Закрити \(app.name)", reason: "Закриється як звичайно, про незбережене спитає сам.",
          memory: app.usage.memory, targets: [Target(pid: main.pid, started: main.started)], quit: true))
    }

    // Не миттєвий сплеск, а понад пів ядра в середньому за все життя і просто зараз.
    for app in apps where app.stoppable {
      for process in app.members where process.cpu > 0.5 {
        let runtime = process.runtime(at: now)
        guard runtime > stuckRuntime, process.cpuTime / runtime > 0.5 else { continue }
        result.append(
          Suggestion(
            id: "stuck-\(process.pid)", title: "\(app.name): \(process.name) не відпускає процесор",
            reason: "Уже \(Format.duration(runtime)) поспіль. Схоже на зациклення.",
            memory: process.memory, targets: [Target(pid: process.pid, started: process.started)]))
      }
    }
    return result.sorted { ($0.safe ? 1 : 0, $0.memory) > ($1.safe ? 1 : 0, $1.memory) }
  }
}

/// Назви для процесів, які не є роботою.
enum ProcessNames {
  static let system = "macOS"

  /// Застосунок, якому належить процес: перший `.app` у шляху, інакше знайома служба чи сама назва.
  static func app(name process: String, path: String) -> String {
    let isSystem =
      path.hasPrefix("/System/") || path.hasPrefix("/usr/libexec/") || path.hasPrefix("/usr/sbin/")
      || path.hasPrefix("/sbin/") || path.hasPrefix("/Library/Apple/")
    if path.contains("CoreSimulator") || path.contains("/Xcode.app/") || path.contains("CoreDevice") { return "Xcode" }
    if isSystem, !path.hasPrefix("/System/Applications/") { return system }
    if let range = path.range(of: ".app/") {
      let name = (String(path[..<range.lowerBound]) as NSString).lastPathComponent
      return name == "Visual Studio Code" ? "VS Code" : (name == "Google Chrome" ? "Chrome" : name)
    }
    if process.hasPrefix("postgres") { return "PostgreSQL" }
    if process.hasPrefix("redis") { return "Redis" }
    if process == "claude" { return "Claude Code" }
    if path.isEmpty { return system }
    return process
  }

  static func project(of process: ProcessInfo_) -> String? { project(at: process.identity.cwd) }

  /// Проєкт за робочою текою. Ті самі правила, що в лабораторії (`lab/src/now.mjs`, `projectOf`).
  static func project(at cwd: String?) -> String? {
    guard let cwd else { return nil }
    for copy in ["/aoa-commit-copy", "/aoa-lr", "/.aoa/"] where cwd.contains(copy) { return "AOA" }
    for root in ["/Projects/", "/Git/", "/Desktop/"] {
      guard let range = cwd.range(of: root) else { continue }
      let name = String(cwd[range.upperBound...].prefix { $0 != "/" })
      return name.isEmpty || (root == "/Desktop/" && ["Personal", "Work"].contains(name)) ? nil : name
    }
    return nil
  }
}
