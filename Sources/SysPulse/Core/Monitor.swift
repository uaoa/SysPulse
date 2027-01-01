import AppKit
import Darwin
import Foundation

/// Те, що видно в menu bar. Окремо від вікна й публікується лише коли число справді змінилось: інакше система
/// перемальовувала б рядок меню на кожен замір.
@MainActor
final class MenuBarState: ObservableObject {
  struct Value: Equatable {
    var cpu = 0
    var memory = 0
    var alarm = false
    var verdict = "Усе спокійно"
    /// Іде викладка: відсоток, коли він відомий.
    var deploying = false
    var deployPercent: Int?
  }

  @Published private(set) var value = Value()

  func update(_ next: Value) {
    if next != value { value = next }
  }
}

/// Координатор збору.
///
/// Вікно закрите - раз на 10 с лише лічильники ядра й один погляд, чи йде викладка. Процеси, сесії й черга
/// читаються тільки при відкритому вікні, раз на 2 с. Екран спить - не робимо нічого.
@MainActor
final class Monitor: ObservableObject {
  struct View {
    var snapshot = SystemSnapshot()
    var work = Workload()
    var onBattery = false
    /// Перший замір завантаження процесів ще не готовий: потрібні дві точки.
    var measuring = true
  }

  @Published private(set) var view = View()
  /// Порти й вкладки читаються лише на вимогу.
  @Published private(set) var ports: [ListeningPort] = []
  @Published private(set) var browserTabs: [BrowserTabs.Tab] = []
  @Published private(set) var editorFolders: [EditorWindows.Folder] = []
  /// Кому вже надіслали мʼяку зупинку: якщо не пішов, наступна буде примусова.
  @Published private(set) var stopping: [Workload.Target: Date] = [:]

  /// Підсумок останньої оптимізації.
  @Published private(set) var optimized: String?
  @Published private(set) var optimizing = false

  let menuBar = MenuBarState()

  private let metrics = SystemMetrics()
  private let sampler = ProcessSampler()
  private var processes: [ProcessInfo_] = []
  private var timer: Timer?
  private var isOpen = false
  private var asleep = false

  private static let openInterval: TimeInterval = 2
  private static let closedInterval: TimeInterval = 10
  /// Скільки часу даємо на збереження перед примусовою зупинкою.
  static let grace: TimeInterval = 5

  init() {
    _ = metrics.collect()
    schedule()
    // Перше число - за секунду, а не через 10: процесор рахується як різниця двох замірів.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.tick() }

    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.setAsleep(true) }
    }
    center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.setAsleep(false) }
    }
  }

  func setOpen(_ open: Bool) {
    guard open != isOpen else { return }
    isOpen = open
    schedule()
    if open {
      tick()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
        guard let self, self.isOpen else { return }
        self.tick()
      }
    } else {
      sampler.reset()
      processes = []
      ports = []
      browserTabs = []
      editorFolders = []
      stopping = [:]
      optimized = nil
    }
  }

  private func setAsleep(_ value: Bool) {
    asleep = value
    schedule()
    guard !value else { return }
    // Лічильники ядра стоять, поки ноут спить, але йдуть у його коротких фонових пробудженнях. Різниця зі знімком
    // до сну - середнє за ті пробудження, а не завантаження зараз, тож відлік починаємо заново.
    _ = metrics.collect()
    if isOpen {
      sampler.reset()
      processes = sampler.sample()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      guard let self, !self.asleep else { return }
      self.tick()
    }
  }

  private func schedule() {
    timer?.invalidate()
    timer = nil
    guard !asleep else { return }
    let interval = isOpen ? Self.openInterval : Self.closedInterval
    let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    // Допуск дозволяє системі групувати пробудження з іншими таймерами.
    timer.tolerance = interval * 0.3
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  private func tick() {
    let snapshot = metrics.collect()
    var deploy: AOAState.Deploy?
    if isOpen {
      let hadSample = !processes.isEmpty
      processes = sampler.sample()
      let aoa = AOAState.read()
      deploy = aoa.deploy
      let onBattery = SystemMetrics.onBattery()
      let work = Workload(processes: processes, sessions: ClaudeSessions.read(), aoa: aoa, onBattery: onBattery)
      view = View(snapshot: snapshot, work: work, onBattery: onBattery, measuring: !hadSample)
      if !stopping.isEmpty {
        let alive = Set(processes.map { Workload.Target(pid: $0.pid, started: $0.started) })
        stopping = stopping.filter { alive.contains($0.key) }
      }
    } else {
      deploy = AOAState.readDeploy()
    }
    let verdict = Format.verdict(snapshot)
    menuBar.update(
      .init(
        cpu: Int((snapshot.cpuTotal * 100).rounded()), memory: Int((snapshot.memUsedShare * 100).rounded()),
        alarm: verdict.level >= 2, verdict: verdict.text, deploying: deploy != nil,
        deployPercent: deploy?.progress.map { Int(($0 * 100).rounded()) }))
  }

  // ── Зупинка ────────────────────────────────────────────────────────────

  /// Чи наступне натискання зупинить примусово.
  func needsForce(_ targets: [Workload.Target], now: Date = Date()) -> Bool {
    targets.contains { target in stopping[target].map { now.timeIntervalSince($0) > Self.grace } ?? false }
  }

  /// Спершу SIGTERM, щоб процес зберіг своє; хто за 5 с не пішов, отримує SIGKILL з другого натискання.
  func stop(_ targets: [Workload.Target], simulators: Bool = false, force: Bool = false) {
    let force = force || needsForce(targets)
    for target in targets where ProcessSampler.startTime(target.pid) == target.started {
      kill(target.pid, force ? SIGKILL : SIGTERM)
      if stopping[target] == nil { stopping[target] = Date() }
    }
    if simulators { Self.shutdownSimulators() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
      guard let self, self.isOpen else { return }
      self.tick()
      if !self.ports.isEmpty { self.refreshPorts() }
    }
  }

  /// Прибирає вибране й каже правду: скільки звільнилось за лічильником ядра, а не скільки обіцяли.
  func optimize(_ items: [Workload.Suggestion]) {
    guard !items.isEmpty, !optimizing else { return }
    optimizing = true
    optimized = nil
    let before = metrics.collect().memUsed
    for item in items {
      if item.quit {
        for target in item.targets where ProcessSampler.startTime(target.pid) == target.started {
          NSRunningApplication(processIdentifier: target.pid)?.terminate()
        }
      } else {
        stop(item.targets, simulators: item.simulators, force: item.force)
      }
    }
    // Застосунки закриваються кілька секунд.
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
      guard let self else { return }
      let after = self.metrics.collect().memUsed
      let left = items.flatMap(\.targets).filter { ProcessSampler.startTime($0.pid) == $0.started }.count
      var text = before > after + 20 * 1_048_576 ? "Звільнено \(Format.bytes(before - after))" : "Прибрано, памʼяті майже не додалось"
      if left > 0 { text += ". Ще не закрились: \(left)" }
      self.optimized = text
      self.optimizing = false
      if self.isOpen { self.tick() }
    }
  }

  /// Симулятор вимикає лише його власна команда: сигнал процесам він сприймає як збій і піднімає їх знову.
  private static func shutdownSimulators() {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    task.arguments = ["simctl", "shutdown", "all"]
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    try? task.run()
  }

  // ── На вимогу ──────────────────────────────────────────────────────────

  func refreshPorts() { ports = PortScanner.scan(processes: processes) }

  func loadContext(for app: String) {
    if app == "Chrome" { browserTabs = BrowserTabs.chrome() ?? [] }
    if app == "VS Code" { editorFolders = EditorWindows.folders() }
  }

  func focusTab(_ tab: BrowserTabs.Tab) { BrowserTabs.focus(tab) }

  func closeTab(_ tab: BrowserTabs.Tab) {
    if BrowserTabs.close(tab) { browserTabs.removeAll { $0.id == tab.id } }
  }

  /// Клік по сесії: сама розмова у VS Code, а якщо вона живе деінде - її застосунок.
  func focus(_ row: Workload.SessionRow) {
    if EditorWindows.open(row.session) { return }
    let parents = Dictionary(processes.map { ($0.pid, $0.ppid) }, uniquingKeysWith: { first, _ in first })
    ClaudeSessions.focus(pid: row.session.pid, directory: row.session.directory, parents: parents)
  }
}
