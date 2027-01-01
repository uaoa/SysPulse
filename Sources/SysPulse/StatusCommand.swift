import Foundation

/// `SysPulse --status`: той самий знімок текстом і скільки коштує сам замір.
enum StatusCommand {
  static func run() {
    let metrics = SystemMetrics()
    let sampler = ProcessSampler()
    _ = metrics.collect()
    _ = sampler.sample()
    usleep(1_000_000)

    let clock = ContinuousClock()
    var closed: [Duration] = []
    for _ in 0..<20 {
      closed.append(clock.measure { _ = SystemMetrics.idleProbe(metrics) })
    }
    usleep(1_000_000)
    let snapshot = metrics.collect()
    // Перший прохід читає аргументи всіх процесів, далі вони в кеші: міряємо сталий крок.
    var parts: [(String, [Duration])] = [("процеси", []), ("сесії", []), ("черга", []), ("живлення", []), ("розклад", [])]
    var processes: [ProcessInfo_] = []
    var sessions: [ClaudeSessions.Session] = []
    var aoa = AOAState()
    var onBattery = false
    var work = Workload()
    for _ in 0..<10 {
      usleep(150_000)
      parts[0].1.append(clock.measure { processes = sampler.sample() })
      parts[1].1.append(clock.measure { sessions = ClaudeSessions.read() })
      parts[2].1.append(clock.measure { aoa = AOAState.read() })
      parts[3].1.append(clock.measure { onBattery = SystemMetrics.onBattery() })
      parts[4].1.append(
        clock.measure { work = Workload(processes: processes, sessions: sessions, aoa: aoa, onBattery: onBattery) })
    }

    let cores = Double(max(1, snapshot.perCore.count))
    let line = { (usage: Workload.Usage) in "\(Format.percent(usage.cpu / cores)) · \(Format.bytes(usage.memory))" }
    print(Format.verdict(snapshot).text)
    print("Процесор \(Format.percent(snapshot.cpuTotal)) · памʼять \(Format.bytes(snapshot.memUsed)) з \(Format.bytes(snapshot.memTotal))")
    for job in work.jobs {
      let progress = job.progress.map { " \(Format.percent($0))" } ?? ""
      print("  йде     \(job.project.map { "\($0): " } ?? "")\(job.title)\(progress) · \(line(job.usage))\(job.owner.map { " · \($0)" } ?? "")\(job.detail.map { " · \($0)" } ?? "")")
    }
    for row in work.queue { print("  чекає   \(row.project.map { "\($0): " } ?? "")\(row.title) · \(row.reason)") }
    for row in work.sessions { print("  сесія   \(row.session.title) · \(row.session.state) · \(line(row.usage))") }
    for app in work.apps.prefix(8) { print("  решта   \(app.name) ×\(app.members.count) · \(line(app.usage))") }
    for item in work.suggestions { print("  зайве   \(item.title) · \(Format.bytes(item.memory))") }
    // Шапка й процеси за ту саму секунду, як у вікні: інакше залишок "ядро й служби root" був би випадковим.
    _ = metrics.collect()
    _ = sampler.sample()
    usleep(1_000_000)
    let same = metrics.collect()
    let current = Workload(processes: sampler.sample(), sessions: sessions, aoa: aoa, onBattery: onBattery)
    for (title, metric, used, format) in [
      ("Процесор", .cpu, same.cpuTotal * cores, { Format.percent($0 / cores) }),
      ("Памʼять", .memory, Double(same.memUsed), { Format.bytes(UInt64($0)) }),
    ] as [(String, Metric, Double, (Double) -> String)] {
      print("\(title), чим зайнято \(format(used)):")
      for row in Breakdown(current, metric: metric, used: used, wired: Double(same.memWired), format: format).rows {
        print("  \(format(row.value))  \(row.name)\(row.detail.isEmpty ? "" : " · \(row.detail)")")
      }
    }
    print("Віддане застосунками, не рахуємо: \(Format.bytes(same.memReusable)) · кеш файлів \(Format.bytes(same.memCached))")
    print("Диск: вільно \(Format.disk(snapshot.diskFree)) з \(Format.disk(snapshot.diskTotal))")
    if CommandLine.arguments.contains("--disk") {
      for group in DiskGroup.all {
        var item: DiskUsage.Item?
        let time = clock.measure { item = group.measure() }
        if let item {
          print("  диск    \(item.name) · \(Format.disk(item.bytes)) · \(item.top.map { "\($0.name) \(Format.disk($0.bytes))" }.joined(separator: ", ")) · \(time)")
        }
      }
    }
    let micros = { (values: [Duration]) in Int(values.sorted()[values.count / 2] / .microseconds(1)) }
    print("Крок із закритим вікном: \(micros(closed)) мкс. З відкритим (\(processes.count) процесів):")
    print("  " + parts.map { "\($0.0) \(micros($0.1)) мкс" }.joined(separator: " · "))
  }
}

extension SystemMetrics {
  /// Рівно те, що робить один крок із закритим вікном.
  static func idleProbe(_ metrics: SystemMetrics) -> (SystemSnapshot, AOAState.Deploy?) {
    (metrics.collect(), AOAState.readDeploy())
  }
}
