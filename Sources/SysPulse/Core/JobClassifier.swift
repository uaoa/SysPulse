import Foundation

/// Вид важкої роботи. Порядок - порядок у вікні: згори те, що найбільше впливає на ноут.
enum JobKind: Int, Sendable, CaseIterable, Comparable {
  case deploy, build, tests, types, ios, simulator, video, speech, machine, bench, other, server

  static func < (a: JobKind, b: JobKind) -> Bool { a.rawValue < b.rawValue }

  var symbol: String {
    switch self {
    case .deploy: return "paperplane"
    case .build: return "hammer"
    case .tests: return "checklist"
    case .types: return "chevron.left.forwardslash.chevron.right"
    case .ios: return "iphone"
    case .simulator: return "apps.iphone"
    case .video: return "film"
    case .speech: return "waveform"
    case .machine: return "desktopcomputer"
    case .bench: return "gauge.with.needle"
    case .other: return "gearshape.2"
    case .server: return "network"
    }
  }
}

/// Впізнає роботу за командою запуску.
enum JobClassifier {
  struct Match: Equatable, Sendable {
    let kind: JobKind
    let title: String
    /// Обгортка (`run-once`, `when-powered`): що саме робиться, видно з дітей.
    var wrapper = false
    /// Сама служба збірки: без діла вона просто тримає памʼять, тож роботою є лише під навантаженням.
    var service = false
  }

  /// Оболонки згадують чужі команди в аргументах (`zsh -c "npm test"`), тож за текстом їх не судимо.
  private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish"]
  private static let runtimes: Set<String> = ["node", "bun", "tsx", "npx", "bunx", "python3", "python"]

  static func match(name: String, argv raw: [String], path: String, cwd: String?) -> Match? {
    var argv = raw.filter { !$0.isEmpty }
    // Node перейменовує себе ("next-server (v16.1)", "node (vitest 3)"): назва приходить одним аргументом.
    if let title = argv.first, title.hasPrefix("next-server") { return Match(kind: .server, title: "Next.js") }
    if let title = argv.first, title.contains("(vitest") { return Match(kind: .tests, title: "Тести") }
    if argv.count == 1, let only = argv.first, !only.hasPrefix("/"), only.contains(" ") {
      argv = only.split(separator: " ").map(String.init)
    }
    let program = base(argv.first ?? name)

    if path.contains("Virtualization.framework"), path.contains("VirtualMachine") {
      return Match(kind: .machine, title: "Віртуальна машина")
    }
    switch program {
    case "launchd_sim": return Match(kind: .simulator, title: "Симулятор iOS")
    case "xcodebuild": return Match(kind: .ios, title: "Збірка iOS")
    case "SWBBuildService", "XCBBuildService": return Match(kind: .ios, title: "Збірка Xcode", service: true)
    case "swift-build", "swift-frontend", "swift-test": return Match(kind: .build, title: "Збірка Swift")
    case "ffmpeg": return Match(kind: .video, title: "Кодування відео")
    case "parakeet-mlx", "mlx_whisper", "whisper-cli": return Match(kind: .speech, title: "Розпізнавання мовлення")
    case "k6": return Match(kind: .bench, title: "Навантажувальний тест")
    default: break
    }

    let isShell = shells.contains(program)
    if isShell || runtimes.contains(program) {
      // Скрипт - перший аргумент не прапорець; `-c`/`-e` означає текст команди, а не файл.
      let rest = argv.dropFirst()
      if let first = rest.first, ["-c", "-lc", "-e", "-p", "--eval"].contains(first) { return nil }
      guard let at = rest.firstIndex(where: { !$0.hasPrefix("-") }) else { return nil }
      return script(argv[at], arguments: Array(argv[(at + 1)...]), program: program, cwd: cwd)
    }
    return script(argv.first ?? "", arguments: Array(argv.dropFirst()), program: program, cwd: cwd)
  }

  private static func script(_ path: String, arguments: [String], program: String, cwd: String?) -> Match? {
    let words = arguments.filter { !$0.hasPrefix("-") }
    switch base(path) {
    case "run-once.mjs", "heavy-run.mjs":
      guard let label = words.first else { return nil }
      let named = describe(label: label)
      return Match(kind: named.kind, title: named.title, wrapper: true)
    case "power.mjs" where arguments.first == "--wait" && arguments.count > 1:
      return Match(kind: .other, title: arguments.dropFirst().joined(separator: " "), wrapper: true)
    case "deploy-local.sh": return Match(kind: .deploy, title: "Викладка AOA")
    case "release-ios.sh": return Match(kind: .ios, title: "Реліз iOS")
    case "dev.sh" where (cwd ?? "").contains("aoa-ios") || path.contains("aoa-ios"):
      return Match(kind: .ios, title: "Збірка iOS")
    case "render.mjs" where !(path.contains("AOA-video") || (cwd ?? "").contains("AOA-video")):
      return Match(kind: .video, title: "Монтаж відео")
    case "remotion" where words.first == "render", "remotion-cli.js" where words.first == "render":
      return Match(kind: .video, title: "Монтаж відео")
    case "parakeet-mlx", "mlx_whisper": return Match(kind: .speech, title: "Розпізнавання мовлення")
    case "vite", "vite.js":
      return words.first == "build" ? Match(kind: .build, title: "Збірка") : Match(kind: .server, title: "Vite")
    case "render.mjs", "voice.mjs", "build.mjs":
      guard path.contains("AOA-video") || (cwd ?? "").contains("AOA-video") else { return nil }
      return Match(kind: .video, title: words.first.map { "Відео \"\($0)\"" } ?? "Відео")
    case "next":
      switch words.first {
      case "build": return Match(kind: .build, title: "Збірка сайту")
      case "dev", "start": return Match(kind: .server, title: "Next.js")
      default: return nil
      }
    case "vitest", "vitest.mjs": return Match(kind: .tests, title: "Тести")
    case "playwright" where words.first == "test",
      "cli.js" where path.contains("playwright") && words.first == "test":
      return Match(kind: .tests, title: "Браузерні тести")
    case "check" where program == "bun": return Match(kind: .types, title: "Перевірка типів")
    case "tsc", "tsgo":
      return arguments.contains("--lsp") ? nil : Match(kind: .types, title: "Перевірка типів")
    default: return nil
    }
  }

  /// Мітка черги людською мовою. Мітки інших проєктів ставить `lab run`: вид і назва проєкту, `video-shturman`.
  static func describe(label: String) -> (kind: JobKind, title: String) {
    func has(_ prefixes: String...) -> Bool { prefixes.contains { label.hasPrefix($0) } }
    if has("typecheck", "tsc", "ts-refs") { return (.types, "Перевірка типів") }
    if label == "vitest-scope" { return (.tests, "Тести правки") }
    if has("vitest", "test") { return (.tests, "Тести") }
    if has("next build", "next-build") { return (.build, "Збірка сайту") }
    if has("build") { return (.build, "Збірка") }
    if has("video") { return (.video, "Монтаж відео") }
    if has("asr") { return (.speech, "Розпізнавання мовлення") }
    if has("release-", "deploy") { return (.deploy, "Підготовка релізу") }
    if has("verify-main") { return (.tests, "Перевірка main") }
    if has("ios", "xcode") { return (.ios, "Збірка iOS") }
    if has("sim-") { return (.simulator, "Симулятор iOS") }
    if has("browser-", "widget-snapshot") { return (.bench, "Перевірка в браузері") }
    if has("analyze", "bench", "lighthouse", "loadtest", "k6") { return (.bench, "Замір \"\(label)\"") }
    return (.other, label)
  }

  private static func base(_ path: String) -> String { (path as NSString).lastPathComponent }
}
