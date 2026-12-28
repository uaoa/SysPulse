import Darwin
import Foundation

/// Чим зайнятий диск.
///
/// Скільки вільно - один `statfs`, це видно завжди. Розбивка по теках вимагає обійти мільйони файлів, тому вона
/// рахується лише коли людина її розгорнула, у фоні на енергоощадних ядрах, і результат зберігається на добу.
@MainActor
final class DiskUsage: ObservableObject {
  struct Item: Codable, Identifiable, Sendable, Equatable {
    var id: String { name }
    let name: String
    let bytes: UInt64
    /// Найбільше всередині: ".next 21 ГБ, node_modules 4 ГБ".
    let top: [Part]
    /// Що відкрити у Finder.
    let path: String
  }
  struct Part: Codable, Sendable, Equatable {
    let name: String
    let bytes: UInt64
  }
  private struct Saved: Codable {
    let date: Date
    let items: [Item]
  }

  @Published private(set) var items: [Item] = []
  @Published private(set) var date: Date?
  /// Яку теку рахує зараз; nil - нічого не йде.
  @Published private(set) var scanning: String?

  private static let key = "diskUsage"
  private static let fresh: TimeInterval = 86400

  init() {
    guard let data = UserDefaults.standard.data(forKey: Self.key),
      let saved = try? JSONDecoder().decode(Saved.self, from: data)
    else { return }
    items = saved.items
    date = saved.date
  }

  func open() {
    if let date, Date().timeIntervalSince(date) < Self.fresh { return }
    refresh()
  }

  func refresh() {
    guard scanning == nil else { return }
    scanning = ""
    Task.detached(priority: .background) {
      // Обхід не має гальмувати збірки: диск віддає йому лише вільний час.
      setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
      defer { setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_DEFAULT) }
      var result: [Item] = []
      for group in DiskGroup.all {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.scanning = group.name } }
        let item = group.measure()
        if item.bytes > 100_000_000 { result.append(item) }
      }
      let done = result.sorted { $0.bytes > $1.bytes }
      DispatchQueue.main.async { MainActor.assumeIsolated { self.finish(done) } }
    }
  }

  private func finish(_ done: [Item]) {
    items = done
    date = Date()
    scanning = nil
    if let data = try? JSONEncoder().encode(Saved(date: Date(), items: done)) {
      UserDefaults.standard.set(data, forKey: Self.key)
    }
  }
}

/// Група тек під однією назвою. Файл потрапляє лише до однієї групи: вкладене чуже названо у `except`.
struct DiskGroup: Sendable {
  let name: String
  let paths: [String]
  var except: Set<String> = []
  /// Теки, вміст яких за назвами нічого не каже: показуємо одним рядком під цим імʼям.
  var whole: [String: String] = [:]

  /// Теки чужих застосунків (`Containers`, `Group Containers`), Фото й Музику не читаємо: macOS питала б дозвіл
  /// на кожну. Вони лишаються в "Система й інше".
  static let all: [DiskGroup] = {
    let home = NSHomeDirectory()
    let projects = home + "/Desktop/Personal/Projects"
    let ios = [projects + "/aoa-ios", projects + "/aoa-ios-wt"]
    let claudeApp = home + "/Library/Application Support/Claude"
    let xcode = "/Applications/Xcode.app"
    return [
      DiskGroup(name: "AOA", paths: [projects + "/AOA", home + "/.aoa"]),
      DiskGroup(
        name: "Xcode, симулятори й AOA iOS",
        paths: ios + [
          home + "/Library/Developer", "/Library/Developer", xcode,
          "/System/Library/AssetsV2/com_apple_MobileAsset_iOSSimulatorRuntime",
        ],
        whole: [
          "/System/Library/AssetsV2/com_apple_MobileAsset_iOSSimulatorRuntime": "образи iOS",
          xcode: "Xcode", ios[0]: "aoa-ios",
        ]),
      DiskGroup(name: "Інші проєкти", paths: [projects], except: Set(ios + [projects + "/AOA"])),
      DiskGroup(name: "Claude", paths: [home + "/.claude", claudeApp]),
      DiskGroup(name: "Застосунки", paths: ["/Applications", home + "/Applications"], except: [xcode]),
      DiskGroup(
        name: "Дані застосунків", paths: [home + "/Library/Application Support"], except: [claudeApp]),
      DiskGroup(
        name: "Кеші й пакети",
        paths: ["/Library/Caches", "/.cache", "/.bun", "/.npm", "/.nvm", "/.vscode"].map { home + $0 } + ["/opt/homebrew"]),
      DiskGroup(name: "Тимчасові файли", paths: ["/private/var/folders", "/private/tmp"],
        whole: ["/private/var/folders": "системні", "/private/tmp": "/tmp"]),
      DiskGroup(
        name: "Робочий стіл і документи", paths: [home + "/Desktop", home + "/Documents"], except: [projects]),
      DiskGroup(name: "Завантаження", paths: [home + "/Downloads"]),
      DiskGroup(name: "Відео", paths: [home + "/Movies"]),
    ]
  }()

  func measure() -> DiskUsage.Item {
    var parts: [String: UInt64] = [:]
    // Файл із кількома іменами займає місце один раз.
    var linked = Set<UInt64>()
    for path in paths {
      let sizes = DiskWalker.sizes(under: path, except: except, linked: &linked)
      if let name = whole[path] {
        parts[name, default: 0] += sizes.values.reduce(0, +)
      } else if paths.count > 1 {
        for (name, bytes) in sizes { parts[name.isEmpty ? "" : label(path, name), default: 0] += bytes }
      } else {
        for (name, bytes) in sizes { parts[name, default: 0] += bytes }
      }
    }
    let total = parts.values.reduce(0, +)
    let top = parts.filter { !$0.key.isEmpty && $0.value > max(500_000_000, total / 20) }
      .sorted { $0.value > $1.value }.prefix(3)
      .map { DiskUsage.Part(name: $0.key, bytes: $0.value) }
    return DiskUsage.Item(name: name, bytes: total, top: top, path: paths[0])
  }

  /// У групі з кількох тек "lib" саме по собі нічого не каже: додаємо, чия вона.
  private func label(_ path: String, _ name: String) -> String {
    "\((path as NSString).lastPathComponent)/\(name)"
  }
}

/// Обхід тек через `getattrlistbulk`: одним викликом ядро віддає сотні імен разом із розмірами, без `stat` на
/// кожен файл.
enum DiskWalker {
  /// Розмір на диску по безпосередніх дітях `root` (файли самого `root` - під порожнім імʼям). Чужі томи не рахує.
  static func sizes(
    under root: String, except: Set<String> = [], linked: inout Set<UInt64>
  ) -> [String: UInt64] {
    var info = stat()
    guard lstat(root, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return [:] }
    let device = info.st_dev
    var result: [String: UInt64] = [:]
    var stack: [(path: String, child: String)] = [(root, "")]
    let capacity = 128 * 1024
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 8)
    defer { buffer.deallocate() }

    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.commonattr =
      attrgroup_t(bitPattern: ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE)
      | attrgroup_t(ATTR_CMN_FILEID) | attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_ERROR)
    request.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE)

    while let (path, child) = stack.popLast() {
      let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
      guard fd >= 0 else { continue }
      defer { close(fd) }
      while true {
        let count = getattrlistbulk(fd, &request, buffer, capacity, UInt64(FSOPT_NOFOLLOW))
        guard count > 0 else { break }
        var entry = UnsafeRawPointer(buffer)
        for _ in 0..<count {
          let length = Int(entry.loadUnaligned(as: UInt32.self))
          defer { entry += length }
          let returned = entry.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
          var field = entry + 4 + MemoryLayout<attribute_set_t>.size
          // Порядок полів сталий; відсутні ядро пропускає, тож звіряємо кожне з маскою.
          if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 { field += 4 }
          guard returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 else { continue }
          let reference = field.loadUnaligned(as: attrreference_t.self)
          let name = String(
            cString: (field + Int(reference.attr_dataoffset)).assumingMemoryBound(to: CChar.self))
          field += MemoryLayout<attrreference_t>.size
          var sameDevice = true
          if returned.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 {
            sameDevice = field.loadUnaligned(as: dev_t.self) == device
            field += 4
          }
          var type: UInt32 = 0
          if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
            type = field.loadUnaligned(as: UInt32.self)
            field += 4
          }
          var fileID: UInt64 = 0
          if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
            fileID = field.loadUnaligned(as: UInt64.self)
            field += 8
          }
          if type == 2 {  // VDIR
            let next = path + "/" + name
            // Копії застосунків для перевірки підпису - клони APFS: на вигляд 88 ГБ Chrome, а місця не займають.
            if name.hasSuffix(".code_sign_clone") { continue }
            if sameDevice, !except.contains(next) { stack.append((next, child.isEmpty ? name : child)) }
            continue
          }
          var links: UInt32 = 1
          if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 {
            links = field.loadUnaligned(as: UInt32.self)
            field += 4
          }
          guard returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 else { continue }
          if links > 1, !linked.insert(fileID).inserted { continue }
          result[child, default: 0] += UInt64(max(0, field.loadUnaligned(as: off_t.self)))
        }
      }
    }
    return result
  }
}
