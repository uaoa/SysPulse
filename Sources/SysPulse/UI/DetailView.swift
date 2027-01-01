import AppKit
import SwiftUI

/// Вікно з menu bar. Порядок - за питаннями людини: чи все гаразд, що зараз працює і скільки бере, що чекає,
/// які сесії відкриті, хто займає решту. Клік по блоку шапки показує, чим він зайнятий. Порти й PID - за перемикачем у налаштуваннях.
struct DetailView: View {
  @ObservedObject var monitor: Monitor
  @ObservedObject var settings: AppSettings
  @ObservedObject var disk: DiskUsage

  var body: some View {
    PanelContent(view: monitor.view, monitor: monitor, settings: settings, disk: disk)
    .frame(width: 380, height: 580)
    .background(WindowVisibility { monitor.setOpen($0) })
  }
}

struct PanelContent: View {
  let view: Monitor.View
  @ObservedObject var monitor: Monitor
  @ObservedObject var settings: AppSettings
  @ObservedObject var disk: DiskUsage
  /// Який блок шапки розгорнуто; водночас лише один.
  @State var open: Metric?
  @State var optimizing = false
  /// Де людина змінила початкову позначку.
  @State private var flipped: Set<String> = []
  @State private var expanded: Set<String> = []
  @Environment(\.openSettings) private var openSettings

  private var snapshot: SystemSnapshot { view.snapshot }
  private var work: Workload { view.work }
  private var cores: Int { snapshot.perCore.count }

  var body: some View {
    VStack(spacing: 0) {
      header.padding(14)
      Divider()
      ScrollViewReader { scroll in
        ScrollView {
          VStack(alignment: .leading, spacing: 18) {
            if optimizing { optimizeSection.id("optimize") }
            switch open {
            case .cpu: cpuSection.id(Metric.cpu)
            case .memory: memorySection.id(Metric.memory)
            case .disk: diskSection.id(Metric.disk)
            case nil: EmptyView()
            }
            jobsSection
            if !work.queue.isEmpty { queueSection }
            if !work.sessions.isEmpty { sessionsSection }
            appsSection
            if settings.showDetails { detailsSection }
          }
          .padding(14)
        }
        // Розгорнуте стоїть угорі списку: якщо він прокручений, інакше здалося б, що клік не спрацював.
        .onChange(of: open) { _, metric in
          if let metric { scroll.scrollTo(metric, anchor: .top) }
        }
        .onChange(of: optimizing) { _, on in
          if on { scroll.scrollTo("optimize", anchor: .top) }
        }
      }
      Divider()
      footer
    }
  }

  // ── Шапка ──────────────────────────────────────────────────────────────

  private var header: some View {
    let verdict = Format.verdict(snapshot)
    return VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 7) {
        Circle().fill(Palette.level(verdict.level)).frame(width: 8, height: 8)
        Text(verdict.text).font(.system(size: 13, weight: .semibold))
        Spacer()
        if view.onBattery {
          Image(systemName: "battery.50percent")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .help("На батареї: збірки, тести й викладка AOA чекають зарядку")
            .accessibilityLabel("На батареї")
        }
        Button {
          optimizing.toggle()
        } label: {
          Label("Оптимізувати", systemImage: "sparkles")
        }
        .controlSize(.small)
        .help("Показати зайве й зависле і прибрати одним кліком")
      }
      HStack(alignment: .top, spacing: 16) {
        gauge(
          .cpu, symbol: "cpu", title: "Процесор", value: snapshot.cpuTotal,
          detail: "черга \(Format.decimal(snapshot.loadAverage.0))", alarm: snapshot.loadPerCore > 1.5,
          help: "Показати, чим зайнятий процесор. Черга - скільки процесів хочуть його одночасно: більше за \(cores) - хтось чекає."
        )
        gauge(
          .memory, symbol: "memorychip", title: "Памʼять", value: snapshot.memUsedShare,
          detail: "\(Format.bytes(snapshot.memUsed)) з \(Format.bytes(snapshot.memTotal))",
          alarm: snapshot.pressureLevel >= 4 || snapshot.swapOutsPerSec > 200, help: "Показати, чим зайнята памʼять")
        gauge(
          .disk, symbol: "internaldrive", title: "Диск", value: snapshot.diskUsedShare,
          detail: "вільно \(Format.disk(snapshot.diskFree))", alarm: snapshot.diskFull,
          help: "Показати, чим зайнятий диск")
      }
    }
  }

  private func gauge(
    _ metric: Metric, symbol: String, title: String, value: Double, detail: String, alarm: Bool, help: String
  ) -> some View {
    Button {
      open = open == metric ? nil : metric
      if open == .disk { disk.open() }
    } label: {
      Gauge(symbol: symbol, title: title, value: value, detail: detail, alarm: alarm, open: open == metric)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
  }

  // ── Чим зайнято ────────────────────────────────────────────────────────

  private var cpuSection: some View {
    let share = { (value: Double) in value / Double(max(1, cores)) }
    let format = { (value: Double) in
      share(value) < 0.01 ? "<1%" : Format.percent(share(value))
    }
    return VStack(alignment: .leading, spacing: 10) {
      SectionTitle(text: "Чим зайнятий процесор")
      if view.measuring {
        Text("Рахує…").font(.system(size: 10)).foregroundStyle(.secondary)
      } else {
        ForEach(Breakdown(work, metric: .cpu, used: snapshot.cpuTotal * Double(cores), format: format).rows) { row in
          usageRow(row.name, value: format(row.value), share: share(row.value), detail: row.detail)
        }
      }
      coreBars
    }
  }

  private var memorySection: some View {
    let used = Double(snapshot.memUsed)
    let format = { (value: Double) in Format.bytes(UInt64(max(0, value))) }
    return VStack(alignment: .leading, spacing: 10) {
      SectionTitle(text: "Чим зайнята памʼять")
      ForEach(Breakdown(work, metric: .memory, used: used, wired: Double(snapshot.memWired), format: format).rows) { row in
        usageRow(row.name, value: format(row.value), share: used == 0 ? 0 : row.value / used, detail: row.detail)
      }
      Text(
        "Не рахуємо, бо macOS забере за потреби: віддане застосунками \(Format.bytes(snapshot.memReusable)), кеш файлів \(Format.bytes(snapshot.memCached)). Своп \(Format.bytes(snapshot.swapUsed))"
      )
      .font(.system(size: 10))
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .help("Моніторинг системи віддане застосунками вважає зайнятим, тож його число більше")
    }
  }

  private var coreBars: some View {
    HStack(alignment: .bottom, spacing: 3) {
      ForEach(Array(snapshot.perCore.enumerated()), id: \.offset) { index, value in
        let fast = snapshot.coreIsPerformance.indices.contains(index) && snapshot.coreIsPerformance[index]
        VStack(spacing: 2) {
          RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.1))
            .overlay(alignment: .bottom) {
              RoundedRectangle(cornerRadius: 2).fill(Color.accentColor).frame(height: max(1, value * 24))
            }
            .frame(height: 24)
          Text(fast ? "P" : "E").font(.system(size: 8)).foregroundStyle(.tertiary)
        }
      }
    }
    .help("Кожне ядро окремо: P - швидкі, E - ощадні")
  }

  // ── Зараз працює ───────────────────────────────────────────────────────

  private var jobsSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionTitle(text: "Зараз працює")
      if work.jobs.isEmpty {
        Text("Ні викладки, ні збірок, ні тестів")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      }
      ForEach(work.jobs) { job in jobRow(job) }
    }
  }

  private func jobRow(_ job: Workload.Job) -> some View {
    HStack(alignment: .top, spacing: 9) {
      Image(systemName: job.kind.symbol)
        .font(.system(size: 13))
        .foregroundStyle(job.kind == .server ? Color.secondary : Color.accentColor)
        .frame(width: 18, height: 16)
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          titled(job.title, project: job.project, weight: .medium)
          Spacer(minLength: 6)
          UsageText(usage: job.usage, cores: cores, measuring: view.measuring)
        }
        if let progress = job.progress { Bar(value: progress) }
        Text(jobSubtitle(job)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
      }
      if job.stoppable {
        stop(job.targets, help: "Зупинити \"\(job.title)\"", simulators: job.kind == .simulator)
      } else {
        Color.clear.frame(width: 20, height: 20)
          .help("Викладку зупиняють у терміналі: обірвана посередині лишає сайт наполовину оновленим")
      }
    }
  }

  /// Що робиться і для якого проєкту: з однакових "Збірка" видно, чия це.
  private func titled(_ title: String, project: String?, weight: Font.Weight) -> some View {
    HStack(spacing: 5) {
      Text(title).font(.system(size: 12, weight: weight)).lineLimit(1).layoutPriority(1)
      if let project { Text(project).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1) }
    }
  }

  private func jobSubtitle(_ job: Workload.Job) -> String {
    var parts: [String] = []
    if let progress = job.progress { parts.append(Format.percent(progress)) }
    if let remaining = job.remaining { parts.append("ще ~\(Format.duration(remaining))") }
    if let detail = job.detail, !detail.isEmpty { parts.append(detail) }
    parts.append("іде \(Format.duration(max(0, Date().timeIntervalSince(job.startedAt))))")
    if let owner = job.owner { parts.append(owner) }
    return parts.joined(separator: " · ")
  }

  private var queueSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionTitle(text: "Чекають", trailing: "\(work.queue.count)")
      ForEach(work.queue) { row in
        HStack(alignment: .top, spacing: 9) {
          Image(systemName: row.kind.symbol).font(.system(size: 13)).foregroundStyle(.secondary)
            .frame(width: 18, height: 16)
          VStack(alignment: .leading, spacing: 2) {
            titled(row.title, project: row.project, weight: .regular)
            Text([row.reason, row.owner].compactMap { $0 }.joined(separator: " · "))
              .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
          }
          Spacer(minLength: 6)
          if !row.targets.isEmpty { stop(row.targets, help: "Прибрати з черги") }
        }
      }
    }
  }

  // ── Сесії Claude ───────────────────────────────────────────────────────

  private var sessionsSection: some View {
    let active = work.sessions.filter { $0.session.state != .idle }
    let idle = work.sessions.filter { $0.session.state == .idle }
    let total = work.sessions.reduce(UInt64(0)) { $0 + $1.usage.memory }
    return VStack(alignment: .leading, spacing: 10) {
      SectionTitle(text: "Сесії Claude", trailing: "\(work.sessions.count) · \(Format.bytes(total))")
      ForEach(active) { row in sessionRow(row) }
      if !idle.isEmpty {
        disclosure(
          "sessions", title: "\(idle.count) без діла",
          usage: idle.reduce(into: Workload.Usage()) { $0 += $1.usage })
        if expanded.contains("sessions") {
          ForEach(idle) { row in sessionRow(row).padding(.leading, 16) }
        }
      }
    }
  }

  private func sessionRow(_ row: Workload.SessionRow) -> some View {
    HStack(alignment: .top, spacing: 9) {
      Button {
        monitor.focus(row)
      } label: {
        HStack(alignment: .top, spacing: 9) {
          Circle().fill(sessionColor(row.session.state)).frame(width: 7, height: 7)
            .frame(width: 18, height: 16)
          VStack(alignment: .leading, spacing: 2) {
            Text(row.session.title).font(.system(size: 12)).lineLimit(1)
            Text(sessionSubtitle(row.session)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
          }
          Spacer(minLength: 6)
          UsageText(usage: row.usage, cores: cores, measuring: view.measuring)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Відкрити вікно, де йде ця розмова")
      stop([row.target], help: "Закрити сесію \"\(row.session.title)\"")
    }
  }

  private func sessionColor(_ state: ClaudeSessions.State) -> Color {
    switch state {
    case .working: return .green
    case .asking: return .blue
    case .idle: return .secondary.opacity(0.5)
    }
  }

  private func sessionSubtitle(_ session: ClaudeSessions.Session) -> String {
    let project = (session.directory as NSString).lastPathComponent
    let time = Format.duration(max(0, Date().timeIntervalSince(session.since)))
    switch session.state {
    case .working: return "\(project) · працює \(time)"
    case .asking: return "\(project) · потребує відповіді \(time)"
    case .idle: return "\(project) · мовчить \(time)"
    }
  }

  // ── Оптимізація ────────────────────────────────────────────────────────

  private func isChosen(_ item: Workload.Suggestion) -> Bool { item.safe != flipped.contains(item.id) }

  private var optimizeSection: some View {
    let chosen = work.suggestions.filter(isChosen)
    let memory = chosen.reduce(UInt64(0)) { $0 + $1.memory }
    return VStack(alignment: .leading, spacing: 10) {
      SectionTitle(text: "Оптимізація")
      if work.suggestions.isEmpty {
        Text("Зайвого й завислого немає").font(.system(size: 12)).foregroundStyle(.secondary)
      }
      ForEach(work.suggestions) { item in
        Button {
          if flipped.remove(item.id) == nil { flipped.insert(item.id) }
        } label: {
          HStack(alignment: .top, spacing: 9) {
            Image(systemName: isChosen(item) ? "checkmark.circle.fill" : "circle")
              .font(.system(size: 14))
              .foregroundStyle(isChosen(item) ? Color.accentColor : Color.secondary)
              .frame(width: 18, height: 16)
            VStack(alignment: .leading, spacing: 2) {
              Text(item.title).font(.system(size: 12)).lineLimit(1)
              Text(item.reason).font(.system(size: 10)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Text(Format.bytes(item.memory)).font(.system(size: 11)).monospacedDigit()
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen(item) ? .isSelected : [])
      }
      HStack {
        if monitor.optimizing {
          Text("Прибирає…").foregroundStyle(.secondary)
        } else if let text = monitor.optimized {
          Text(text).foregroundStyle(.secondary)
        }
        Spacer()
        if !work.suggestions.isEmpty {
          Button(chosen.isEmpty ? "Нічого не вибрано" : "Звільнити ~\(Format.bytes(memory))") { monitor.optimize(chosen) }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(chosen.isEmpty || monitor.optimizing)
        }
      }
      .font(.system(size: 11))
    }
  }

  // ── Решта ──────────────────────────────────────────────────────────────

  private var appsSection: some View {
    let limit = expanded.contains("all-apps") ? 25 : 5
    return VStack(alignment: .leading, spacing: 8) {
      SectionTitle(text: "Застосунки й служби")
      ForEach(work.apps.prefix(limit)) { app in
        let key = "app-\(app.name)"
        disclosure(key, title: app.name, subtitle: appSubtitle(app), usage: app.usage) {
          monitor.loadContext(for: app.name)
        }
        if expanded.contains(key) { appDetails(app).padding(.leading, 16) }
      }
      if work.apps.count > 5 {
        Button(expanded.contains("all-apps") ? "Згорнути" : "Показати більше") { toggle("all-apps") }
          .buttonStyle(.plain)
          .font(.system(size: 11))
          .foregroundStyle(Color.accentColor)
      }
    }
  }

  private func appSubtitle(_ app: Workload.AppGroup) -> String? {
    guard app.name == "VS Code", !monitor.editorFolders.isEmpty else { return nil }
    return monitor.editorFolders.map(\.name).joined(separator: ", ")
  }

  @ViewBuilder
  private func appDetails(_ app: Workload.AppGroup) -> some View {
    if app.name == "Chrome", !monitor.browserTabs.isEmpty {
      // Памʼяті біля вкладки немає: Chrome не каже, який процес обслуговує яку вкладку.
      ForEach(monitor.browserTabs) { tab in
        HStack(spacing: 6) {
          Button {
            monitor.focusTab(tab)
          } label: {
            Text(tab.title).font(.system(size: 11)).lineLimit(1)
              .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          StopButton(help: "Закрити вкладку \"\(tab.title)\"") { monitor.closeTab(tab) }
        }
      }
    } else {
      ForEach(app.members.prefix(12)) { member in
        HStack(spacing: 6) {
          Text(member.name).font(.system(size: 11)).lineLimit(1)
          if settings.showDetails {
            Text(String(member.pid)).font(.system(size: 10)).monospacedDigit().foregroundStyle(.tertiary)
          }
          Spacer(minLength: 6)
          UsageText(
            usage: .init(cpu: member.cpu, memory: member.memory), cores: cores, measuring: view.measuring)
          if app.stoppable {
            stop([.init(pid: member.pid, started: member.started)], help: "Зупинити \(member.name)")
          }
        }
      }
    }
  }

  // ── Деталі ─────────────────────────────────────────────────────────────

  private var detailsSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionTitle(text: "Відкриті порти")
      ForEach(monitor.ports) { port in
        HStack(spacing: 6) {
          Text(":\(String(port.port))").font(.system(size: 11)).monospacedDigit().frame(width: 52, alignment: .leading)
          Text([port.meaning, port.owner].compactMap { $0 }.joined(separator: " · "))
            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
          Spacer(minLength: 6)
          stop([.init(pid: port.pid, started: port.started)], help: "Звільнити порт \(port.port)")
        }
      }
    }
    .onAppear { monitor.refreshPorts() }
  }

  // ── Диск ───────────────────────────────────────────────────────────────

  private var diskSection: some View {
    let used = snapshot.diskTotal - snapshot.diskFree
    let known = disk.items.reduce(UInt64(0)) { $0 + $1.bytes }
    return VStack(alignment: .leading, spacing: 10) {
      SectionTitle(text: "Чим зайнятий диск", trailing: "\(Format.disk(used)) з \(Format.disk(snapshot.diskTotal))")
      ForEach(disk.items) { item in
        Button {
          NSWorkspace.shared.open(URL(fileURLWithPath: item.path))
        } label: {
          usageRow(
            item.name, value: Format.disk(item.bytes), share: used == 0 ? 0 : Double(item.bytes) / Double(used),
            detail: item.top.map { "\($0.name) \(Format.disk($0.bytes))" }.joined(separator: ", "))
        }
        .buttonStyle(.plain)
        .help("Відкрити у Finder. Розмір приблизний: спільні копії файлів macOS рахує один раз, а тут вони окремо")
      }
      if !disk.items.isEmpty, used > known {
        usageRow(
          "Система й інше", value: Format.disk(used - known), share: Double(used - known) / Double(used), detail: "")
      }
      HStack {
        if let name = disk.scanning {
          Text(name.isEmpty ? "Рахує…" : "Рахує: \(name)")
        } else if let date = disk.date {
          Text("Пораховано \(Format.duration(max(0, Date().timeIntervalSince(date)))) тому")
          Spacer()
          Button("Порахувати знову") { disk.refresh() }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
        }
      }
      .font(.system(size: 10))
      .foregroundStyle(.secondary)
    }
  }

  private func usageRow(_ name: String, value: String, share: Double, detail: String) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack {
        Text(name).font(.system(size: 12)).lineLimit(1)
        Spacer(minLength: 6)
        Text(value).font(.system(size: 11)).monospacedDigit()
      }
      Bar(value: share)
      if !detail.isEmpty {
        Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
      }
    }
    .contentShape(Rectangle())
  }

  // ── Підвал ─────────────────────────────────────────────────────────────

  private var footer: some View {
    HStack {
      Button("Налаштування") {
        // Додаток без іконки в Dock сам наперед не виходить: без цього вікно відкрилось би під іншими.
        NSApp.activate()
        openSettings()
      }
      Spacer()
      Button("Вийти") { NSApp.terminate(nil) }
    }
    .buttonStyle(.plain)
    .font(.system(size: 11))
    .foregroundStyle(.secondary)
    .padding(.horizontal, 14)
    .padding(.vertical, 9)
  }

  // ── Дрібне ─────────────────────────────────────────────────────────────

  private func toggle(_ key: String) {
    if expanded.remove(key) == nil { expanded.insert(key) }
  }

  private func disclosure(
    _ key: String, title: String, subtitle: String? = nil, usage: Workload.Usage, onOpen: @escaping () -> Void = {}
  ) -> some View {
    Button {
      toggle(key)
      if expanded.contains(key) { onOpen() }
    } label: {
      HStack(spacing: 7) {
        Image(systemName: expanded.contains(key) ? "chevron.down" : "chevron.right")
          .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary).frame(width: 10)
        VStack(alignment: .leading, spacing: 1) {
          Text(title).font(.system(size: 12)).lineLimit(1)
          if let subtitle { Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1) }
        }
        Spacer(minLength: 6)
        UsageText(usage: usage, cores: cores, measuring: view.measuring)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func stop(
    _ targets: [Workload.Target], help: String, label: String? = nil, simulators: Bool = false
  ) -> some View {
    StopButton(help: help, label: label, force: monitor.needsForce(targets)) {
      monitor.stop(targets, simulators: simulators)
    }
  }
}
