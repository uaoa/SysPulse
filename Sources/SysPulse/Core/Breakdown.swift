import Foundation

/// Що розгортає клік по блоку в шапці.
enum Metric: Sendable {
  case cpu, memory, disk
}

/// Чим зайнятий процесор чи памʼять, від найбільшого.
///
/// Рядки разом дають число з шапки, а дрібне складається в "Решта". Те, чого macOS не показує по процесах, для
/// процесора додається до "macOS". Для памʼяті це окремі рядки: ядро відоме точно, а в залишку поруч зі службами
/// root лежить і спільна памʼять застосунків, тож назвати його "macOS" було б неправдою.
struct Breakdown: Sendable {
  struct Row: Identifiable, Sendable, Equatable {
    var id: String
    let name: String
    /// Зайнятих ядер або байтів.
    var value: Double
    var detail = ""
  }

  private(set) var rows: [Row] = []

  private static let limit = 8

  /// `used` - скільки зайнято за лічильниками ядра: ядер або байтів; `wired` - памʼять самого ядра.
  init(_ work: Workload, metric: Metric, used: Double, wired: Double = 0, format: @escaping (Double) -> String) {
    let value = { (usage: Workload.Usage) in metric == .cpu ? usage.cpu : Double(usage.memory) }
    // Менше за це - шум: 5% одного ядра (пів відсотка процесора) або 50 МБ.
    let floor = metric == .cpu ? 0.05 : 50 * 1_048_576.0
    let top = { (parts: [(name: String, value: Double)]) in
      parts.filter { $0.value >= floor }.sorted { $0.value > $1.value }.prefix(3)
        .map { "\($0.name) \(format($0.value))" }.joined(separator: ", ")
    }

    var all = work.jobs.map { Row(id: $0.id, name: $0.title, value: value($0.usage), detail: $0.owner ?? "") }
    if !work.sessions.isEmpty {
      all.append(
        Row(
          id: "sessions", name: "Сесії Claude", value: work.sessions.reduce(0) { $0 + value($1.usage) },
          detail: top(work.sessions.map { ($0.session.title, value($0.usage)) })))
    }
    all += work.apps.filter { $0.name != ProcessNames.system }
      .map { Row(id: "app-\($0.name)", name: $0.name, value: value($0.usage)) }

    let system = work.apps.first { $0.name == ProcessNames.system }
    let services = system.map { value($0.usage) } ?? 0
    let kernel = metric == .memory ? wired : 0
    let hidden = max(0, used - kernel - services - all.reduce(0) { $0 + $1.value })
    var parts = Dictionary(
      (system?.members ?? []).map { ($0.name, metric == .cpu ? $0.cpu : Double($0.memory)) }, uniquingKeysWith: +
    ).map { (name: $0.key, value: $0.value) }
    if metric == .cpu { parts.append(("ядро й служби root", hidden)) }
    all.append(
      Row(
        id: "app-\(ProcessNames.system)", name: metric == .cpu ? ProcessNames.system : "Служби macOS",
        value: metric == .cpu ? services + hidden : services, detail: top(parts)))
    if metric == .memory {
      all.append(Row(id: "kernel", name: "Ядро macOS", value: kernel, detail: "драйвери, відеопамʼять, таблиці памʼяті"))
      all.append(
        Row(id: "hidden", name: "Спільне й закрите", value: hidden, detail: "спільна памʼять застосунків, екран, служби root"))
    }

    all.sort { ($0.value, $1.name) > ($1.value, $0.name) }
    let shown = all.filter { $0.value >= floor }.prefix(Self.limit)
    rows = Array(shown)
    let rest = all.reduce(0) { $0 + $1.value } - shown.reduce(0) { $0 + $1.value }
    if rest >= floor { rows.append(Row(id: "rest", name: "Решта", value: rest)) }
  }
}
