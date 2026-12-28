import Darwin
import Foundation

/// Те, що не змінюється за життя процесу. Розпізнавання рядків - найдорожча частина кроку, тож робимо його раз.
final class ProcessIdentity: Sendable {
  /// Аргументи запуску; порожньо, коли ядро їх не віддає.
  let argv: [String]
  /// Повний шлях до бінарника.
  let path: String
  let cwd: String?
  /// Яка це робота; nil - звичайний процес.
  let match: JobClassifier.Match?
  /// Застосунок чи служба, якій належить процес.
  let app: String

  init(name: String, argv: [String], path: String, cwd: String?) {
    self.argv = argv
    self.path = path
    self.cwd = cwd
    match = JobClassifier.match(name: name, argv: argv, path: path, cwd: cwd)
    app = ProcessNames.app(name: name, path: path.isEmpty ? (argv.first ?? "") : path)
  }
}

/// Один процес у знімку.
struct ProcessInfo_: Identifiable, Sendable {
  var id: Int32 { pid }
  let pid: Int32
  let ppid: Int32
  let name: String
  /// Памʼять як у Activity Monitor (`phys_footprint`): зі стиснутим і без спільних бібліотек, які RSS рахує
  /// кожному процесу окремо.
  let memory: UInt64
  /// Ядер зайнято від попереднього знімка: 1.0 = одне ядро повністю.
  var cpu: Double
  /// Процесорний час за все життя, секунди.
  var cpuTime: TimeInterval = 0
  let started: Date
  let identity: ProcessIdentity

  func runtime(at now: Date) -> TimeInterval { max(0, now.timeIntervalSince(started)) }
}

/// Збирач процесів.
///
/// Один `sysctl(KERN_PROC_ALL)` дає список, далі один `proc_pid_rusage` на процес: памʼять і процесорний час разом.
/// Аргументи й робоча тека не змінюються за життя процесу, тож читаються один раз і лежать у кеші.
/// Працює лише при відкритому вікні.
final class ProcessSampler {
  private struct Cached {
    let started: Date
    let name: String
    let identity: ProcessIdentity
    /// Прочитано в перші секунди життя: між fork та exec там ще аргументи батька, тож перечитаємо.
    let provisional: Bool
  }

  private var previousCPU: [Int32: (started: Date, seconds: Double)] = [:]
  private var previousTime: Date?
  private var identities: [Int32: Cached] = [:]
  private var table: [kinfo_proc] = []

  /// Скільки процесів система не дала оглянути (служби root).
  private(set) var systemOnly = 0

  /// Секунд в одній одиниці лічильника. На Apple Silicon одиниця - 125/3 нс, а не наносекунда: без множника
  /// завантаження виходить у 42 рази меншим за справжнє.
  static let secondsPerTick: Double = {
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    return Double(timebase.numer) / Double(max(1, timebase.denom)) / 1_000_000_000
  }()

  func sample() -> [ProcessInfo_] {
    systemOnly = 0
    let count = readTable()
    let now = Date()
    let elapsed = previousTime.map { now.timeIntervalSince($0) } ?? 0
    var result: [ProcessInfo_] = []
    result.reserveCapacity(count)
    var cpuNow: [Int32: (started: Date, seconds: Double)] = [:]
    cpuNow.reserveCapacity(count)
    var known: [Int32: Cached] = [:]
    known.reserveCapacity(count)

    for index in 0..<count {
      let pid = table[index].kp_proc.p_pid
      guard pid > 0 else { continue }
      guard let usage = Self.usage(pid) else {
        systemOnly += 1
        continue
      }
      let start = table[index].kp_proc.p_un.__p_starttime
      let started = Date(
        timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
      let name = Self.string(table[index].kp_proc.p_comm)
      let seconds = Double(usage.ri_user_time &+ usage.ri_system_time) * Self.secondsPerTick

      var cpu = 0.0
      if elapsed > 0.05, let before = previousCPU[pid], before.started == started {
        cpu = max(0, seconds - before.seconds) / elapsed
      } else if elapsed > 0.05, started > previousTime ?? now {
        // Народився між замірами: увесь його час припадає на цей проміжок.
        cpu = seconds / elapsed
      }
      cpuNow[pid] = (started, seconds)

      let entry: Cached
      if let cached = identities[pid], cached.started == started, cached.name == name, !cached.provisional {
        entry = cached
      } else {
        let arguments = Self.arguments(pid)
        entry = Cached(
          started: started, name: name,
          identity: ProcessIdentity(
            name: name, argv: arguments?.argv ?? [], path: arguments?.path ?? "", cwd: Self.workingDirectory(pid)),
          provisional: now.timeIntervalSince(started) < 3)
      }
      known[pid] = entry

      result.append(
        ProcessInfo_(
          pid: pid, ppid: table[index].kp_eproc.e_ppid, name: name, memory: usage.ri_phys_footprint,
          cpu: cpu, cpuTime: seconds, started: started, identity: entry.identity))
    }
    previousCPU = cpuNow
    previousTime = now
    identities = known
    return result
  }

  /// Вікно закрили: старий замір не годиться для різниці, а буфер і кеш памʼяті не варті.
  func reset() {
    previousCPU = [:]
    previousTime = nil
    identities = [:]
    table = []
  }

  private func readTable() -> Int {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
    let stride = MemoryLayout<kinfo_proc>.stride
    // Між двома викликами процесів може побільшати: беремо із запасом і пробуємо ще раз.
    for _ in 0..<3 {
      var length = 0
      guard sysctl(&mib, 4, nil, &length, nil, 0) == 0, length > 0 else { return 0 }
      let needed = length / stride + 64
      if table.count < needed { table = [kinfo_proc](repeating: kinfo_proc(), count: needed) }
      length = table.count * stride
      if sysctl(&mib, 4, &table, &length, nil, 0) == 0 { return min(table.count, length / stride) }
    }
    return 0
  }

  private static func usage(_ pid: Int32) -> rusage_info_v4? {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
      }
    }
    return status == 0 ? info : nil
  }

  private static func string<T>(_ tuple: T) -> String {
    withUnsafeBytes(of: tuple) { raw in
      String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }
  }

  /// Коли стартував процес із цим pid; nil - такого немає. Перед зупинкою звіряємо, що pid досі той самий.
  static func startTime(_ pid: Int32) -> Date? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else {
      return nil
    }
    let start = info.kp_proc.p_un.__p_starttime
    return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
  }

  private static func arguments(_ pid: Int32) -> (path: String, argv: [String])? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var length = 0
    guard sysctl(&mib, 3, nil, &length, nil, 0) == 0, length > 4 else { return nil }
    var buffer = [UInt8](repeating: 0, count: length)
    guard sysctl(&mib, 3, &buffer, &length, nil, 0) == 0 else { return nil }
    return parseArguments(buffer[..<min(length, buffer.count)])
  }

  /// Буфер KERN_PROCARGS2: argc, шлях до бінарника, вирівнювання нулями, рівно argc рядків, далі змінні середовища.
  /// Рахуємо рядки разом із порожніми: інакше замість порожнього аргументу до списку потрапила б змінна
  /// середовища, а там бувають токени.
  static func parseArguments(_ raw: ArraySlice<UInt8>) -> (path: String, argv: [String])? {
    let buffer = Array(raw)
    guard buffer.count > 4 else { return nil }
    let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
    var cursor = 4
    func next() -> String? {
      guard cursor < buffer.count else { return nil }
      let end = buffer[cursor...].firstIndex(of: 0) ?? buffer.count
      defer { cursor = end + 1 }
      return String(decoding: buffer[cursor..<end], as: UTF8.self)
    }
    guard let path = next() else { return nil }
    while cursor < buffer.count, buffer[cursor] == 0 { cursor += 1 }
    var argv: [String] = []
    for _ in 0..<max(0, argc) {
      guard let value = next() else { break }
      argv.append(value)
    }
    return (path, argv)
  }

  /// Робоча тека процесу; чужих процесів ядро не показує.
  private static func workingDirectory(_ pid: Int32) -> String? {
    var info = proc_vnodepathinfo()
    let size = proc_pidinfo(
      pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(MemoryLayout<proc_vnodepathinfo>.size))
    guard size > 0 else { return nil }
    let path = string(info.pvi_cdir.vip_path)
    return path.isEmpty ? nil : path
  }
}
