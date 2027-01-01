import AppKit
import Foundation
import SwiftUI
import Testing

@testable import SysPulse

private let now = Date(timeIntervalSince1970: 1_798_460_000)
private let mb: UInt64 = 1_048_576

private func process(
  _ pid: Int32, parent: Int32 = 1, _ argv: [String], name: String? = nil, path: String = "", cwd: String? = nil,
  cpu: Double = 0, memory: UInt64 = 100, age: TimeInterval = 60, cpuTime: TimeInterval = 0
) -> ProcessInfo_ {
  let name = name ?? (argv.first.map { ($0 as NSString).lastPathComponent } ?? "")
  return ProcessInfo_(
    pid: pid, ppid: parent, name: name,
    memory: memory * mb, cpu: cpu, cpuTime: cpuTime, started: now.addingTimeInterval(-age),
    identity: ProcessIdentity(name: name, argv: argv, path: path.isEmpty ? (argv.first ?? "") : path, cwd: cwd))
}

private func session(
  _ pid: Int32, _ title: String, _ state: ClaudeSessions.State = .working, silent: TimeInterval = 10
) -> ClaudeSessions.Session {
  .init(pid: pid, id: "s\(pid)", title: title, directory: "/p/AOA", state: state, since: now.addingTimeInterval(-silent))
}

private func build(
  _ processes: [ProcessInfo_], _ sessions: [ClaudeSessions.Session] = [], _ aoa: AOAState = .init(),
  onBattery: Bool = false
) -> Workload {
  Workload(processes: processes, sessions: sessions, aoa: aoa, onBattery: onBattery, now: now)
}

@Suite struct BreakdownRows {
  private let work = build(
    [
      process(10, ["claude"], cpu: 0.2, memory: 300), process(11, ["claude"], memory: 100),
      process(13, parent: 10, ["node", "node_modules/.bin/vitest", "run"], cpu: 4, memory: 900),
      process(90, ["/Applications/Google Chrome.app/x"], cpu: 1, memory: 3000),
      process(91, ["/Applications/Tiny.app/x"], memory: 10),
      process(92, ["/System/Library/mds"], cpu: 0.5, memory: 200),
    ], [session(10, "Оплата"), session(11, "Кімната")])

  @Test func rowsAddUpToTheHeader() {
    let cpu = Breakdown(work, metric: .cpu, used: 7, format: { "\($0)" }).rows
    #expect(cpu.map(\.name).first == work.jobs[0].title)
    #expect(abs(cpu.reduce(0) { $0 + $1.value } - 7) < 0.001)
    #expect(abs(cpu.first { $0.name == "macOS" }!.value - 1.8) < 0.001)

    let used = Double(6000 * mb)
    let memory = Breakdown(work, metric: .memory, used: used, wired: Double(1000 * mb), format: { "\(Int($0 / Double(mb)))" }).rows
    #expect(memory.map(\.name) == ["Chrome", "Ядро macOS", work.jobs[0].title, "Спільне й закрите", "Сесії Claude", "Служби macOS"])
    #expect(memory[3].value == Double(490 * mb))
    #expect(memory[5].detail == "mds 200")
    #expect(memory[4].detail == "Оплата 300, Кімната 100")
  }

  /// macOS стискає памʼять, тож сума по процесах буває більшою за зайняте: відʼємного залишку бути не може.
  @Test func compressedMemoryDoesNotGoNegative() {
    let rows = Breakdown(work, metric: .memory, used: Double(1000 * mb), format: { "\($0)" }).rows
    #expect(rows.first { $0.name == "Служби macOS" }?.value == Double(200 * mb))
    #expect(!rows.contains { $0.name == "Спільне й закрите" })
  }

  @Test func smallOnesAreFoldedIntoRest() {
    let many = build((1...12).map { process(Int32($0), ["/Applications/App\($0).app/x"], memory: UInt64(100 + $0)) })
    let rows = Breakdown(many, metric: .memory, used: 0, format: { "\($0)" }).rows
    #expect(rows.count == 9)
    #expect(rows.last?.name == "Решта")
    #expect(rows.last?.value == Double((101 + 102 + 103 + 104) * mb))
  }
}

@Suite struct Attribution {
  @Test func jobIsCountedOnceAndNotInsideItsSession() {
    let work = build(
      [
        process(10, ["claude"], memory: 300),
        process(11, parent: 10, ["/bin/zsh", "-c", "npm test"], memory: 5),
        process(12, parent: 11, ["node", "scripts/run-once.mjs", "test", "vitest"], memory: 50),
        process(13, parent: 12, ["node", "node_modules/.bin/vitest", "run"], cpu: 2, memory: 900),
        process(14, parent: 13, ["node (vitest 1)"], cpu: 3, memory: 700),
      ], [session(10, "Оплата")])
    #expect(work.jobs.count == 1)
    #expect(work.jobs[0].kind == .tests)
    #expect(work.jobs[0].owner == "Оплата")
    #expect(work.jobs[0].usage == .init(cpu: 5, memory: 1650 * mb))
    #expect(work.sessions[0].usage.memory == 305 * mb)
    #expect(work.apps.isEmpty)
  }

  @Test func everythingInsideDeployBelongsToDeploy() {
    var aoa = AOAState()
    aoa.deploy = .init(
      pid: 20, frozen: true, stage: "Збірка", hint: "next build", progress: 0.4, remaining: 90, startedAt: now.addingTimeInterval(-60))
    let work = build(
      [
        process(20, ["bash", "scripts/deploy-local.sh"]),
        process(21, parent: 20, ["node", "node_modules/next/dist/bin/next", "build"], cpu: 6, memory: 8000),
        process(22, parent: 20, ["node", "node_modules/.bin/vitest", "run"], cpu: 2, memory: 2000),
      ], [], aoa)
    #expect(work.jobs.map(\.kind) == [.deploy])
    #expect(work.jobs[0].usage == .init(cpu: 8, memory: 10100 * mb))
    #expect(work.jobs[0].progress == 0.4)
    #expect(work.jobs[0].detail == "Збірка · next build")
    #expect(!work.jobs[0].stoppable)
  }

  @Test func ticketWaitsUntilItGetsASlot() {
    let processes = [
      process(30, ["node", "scripts/heavy-run.mjs", "ios-dev", "bash", "dev.sh"]),
      process(31, parent: 30, ["/usr/bin/xcodebuild", "build"], cpu: 4, memory: 1000),
      process(40, ["node", "scripts/heavy-run.mjs", "next-build", "next", "build"]),
    ]
    var aoa = AOAState()
    aoa.slots = [.init(name: "0", pid: 30, label: "ios-dev", startedAt: now, session: "s10")]
    aoa.queue = [.init(pid: 40, label: "next-build", priority: 2, since: now)]
    let work = build(processes + [process(10, ["claude"])], [session(10, "Застосунок")], aoa)
    #expect(work.jobs.map(\.title) == ["Збірка iOS"])
    #expect(work.jobs[0].owner == "Застосунок")
    #expect(work.queue.map(\.title) == ["Збірка сайту"])
    #expect(work.queue[0].reason == "наступний")
  }

  /// Однакові збірки двох проєктів мають різнитися: за текою з черги, самого процесу або сесії.
  @Test func jobsAndQueueNameTheirProject() {
    var aoa = AOAState()
    aoa.slots = [.init(name: "0", pid: 30, label: "video-rodovid", startedAt: now, cwd: "/u/Projects/about-me/rodovid")]
    aoa.queue = [.init(pid: 40, label: "ios-shturman", priority: 2, since: now, cwd: "/u/Projects/shturman")]
    let work = build(
      [
        process(10, ["claude"]),
        process(30, ["node", "scripts/heavy-run.mjs", "video-rodovid", "node"]),
        process(40, ["node", "scripts/heavy-run.mjs", "ios-shturman", "bash"]),
        process(50, parent: 10, ["ffmpeg", "-i", "a"], cwd: "/"),
      ], [session(10, "Ролик")], aoa)
    #expect(work.jobs.map(\.title) == ["Кодування відео", "Монтаж відео"])
    #expect(work.jobs.map(\.project) == [nil, "about-me"])
    #expect(work.queue.map(\.project) == ["shturman"])
  }

  @Test func projectComesFromTheFolder() {
    #expect(ProcessNames.project(at: "/u/Desktop/Personal/Projects/AOA/design") == "AOA")
    #expect(ProcessNames.project(at: "/u/Desktop/Work/SMART business/Git/hub/app") == "hub")
    #expect(ProcessNames.project(at: "/u/Desktop/Car old-new") == "Car old-new")
    #expect(ProcessNames.project(at: "/private/var/folders/x/T/aoa-commit-copy") == "AOA")
    #expect(ProcessNames.project(at: "/u/Desktop/Personal") == nil)
    #expect(ProcessNames.project(at: nil) == nil)
  }

  @Test func whenPoweredWaitsForCharger() {
    let waiting = process(50, ["node", "scripts/power.mjs", "--wait", "npm", "run", "rig"])
    #expect(build([waiting], onBattery: true).queue.map(\.reason) == ["чекає зарядку"])
    let running = build([waiting, process(51, parent: 50, ["xcodebuild", "test"], cpu: 1)])
    #expect(running.queue.isEmpty)
    #expect(running.jobs.map(\.kind) == [.ios])
  }

  @Test func renderShowsFrames() {
    var aoa = AOAState()
    aoa.renders = [.init(pid: 60, project: "business", phase: "render", frame: 300, frames: 1200, startedAt: now)]
    let work = build(
      [
        process(60, ["node", "render.mjs", "business"], cwd: "/p/AOA/design/AOA-video"),
        process(61, parent: 60, ["ffmpeg", "-i", "-"], cpu: 3, memory: 400),
      ], [], aoa)
    #expect(work.jobs.map(\.title) == ["Відео \"business\""])
    #expect(work.jobs[0].progress == 0.25)
  }

  @Test func idleXcodeServiceIsNotAJobAndSimulatorIsOneRow() {
    let work = build([
      process(70, ["/x/SWBBuildService"], memory: 200),
      process(80, ["launchd_sim", "/d/1"]), process(81, parent: 80, ["SpringBoard"], memory: 500),
      process(90, ["launchd_sim", "/d/2"]),
    ])
    #expect(work.jobs.map(\.kind) == [.simulator])
    #expect(work.jobs[0].usage.memory == 700 * mb)
    #expect(work.apps.map(\.name) == ["Xcode"])
  }

  @Test func shellTextIsNotAJob() {
    let words = [["zsh", "-c", "next build"], ["grep", "vitest"], ["tail", "-f", "build.log"], ["node", "-e", "vitest"]]
    for (index, argv) in words.enumerated() {
      #expect(process(Int32(100 + index), argv).identity.match == nil, "\(argv)")
    }
    #expect(process(1, ["/n/tsgo", "--lsp", "--stdio"]).identity.match == nil)
    #expect(process(1, ["next-server (v16.2)", "", ""]).identity.match?.kind == .server)
    #expect(process(1, ["bun", "check", "--no-script"]).identity.match?.kind == .types)
  }
}

@Suite struct Suggestions {
  @Test func onlyLongIdleSessionsAreForgotten() {
    let work = build(
      [process(1, ["claude"]), process(2, ["claude"]), process(3, ["claude"])],
      [session(1, "A", .idle, silent: 9 * 3600), session(2, "B", .idle, silent: 600), session(3, "C", .working, silent: 9 * 3600)])
    #expect(work.suggestions.map(\.targets) == [[.init(pid: 1, started: now.addingTimeInterval(-60))]])
  }

  @Test func briefSpikeIsNotStuck() {
    let path = "/Applications/Foo.app/Contents/MacOS/Foo"
    let spike = build([process(1, [path], cpu: 0.9, age: 36000, cpuTime: 100)])
    let stuck = build([process(1, [path], cpu: 0.9, age: 36000, cpuTime: 30000)])
    #expect(spike.suggestions.isEmpty)
    #expect(stuck.suggestions.count == 1)
    #expect(!stuck.suggestions[0].safe)
  }

  /// Одразу позначено лише те, що точно нікому не потрібне; решту вирішує людина.
  @Test func onlyCertainLeftoversArePreselected() {
    let teams = "/Applications/Microsoft Teams.app/Contents/MacOS/MSTeams"
    let work = build(
      [
        process(1, ["claude"]), process(2, ["/usr/bin/log", "stream"], age: 90000),
        process(3, [teams], memory: 900), process(4, parent: 3, ["/Applications/Microsoft Teams.app/Contents/Helpers/x"], memory: 600),
        process(5, ["python3", "server.py"], cwd: "/Users/z/Projects/Foo", age: 9000),
        process(6, ["python3", "server.py"], cwd: "/Users/z/Projects/Foo", age: 60),
        process(7, ["/Applications/Visual Studio Code.app/Contents/MacOS/Code"], memory: 3000),
      ] + (20..<26).map { process($0, ["/System/Library/SetStoreUpdateService"], memory: 3, age: 9000) },
      [session(1, "A", .idle, silent: 9 * 3600)])
    #expect(work.suggestions.filter(\.safe).flatMap(\.targets).map(\.pid).sorted() == [2, 20, 21, 22, 23, 24, 25])
    #expect(work.suggestions.filter { !$0.safe }.flatMap(\.targets).map(\.pid).sorted() == [1, 3, 5])
    #expect(work.suggestions.first(where: \.quit)?.memory == 1500 * mb)
  }

  @Test func fewCopiesOfServiceAreNormal() {
    let work = build((20..<23).map { process($0, ["/System/Library/SetStoreUpdateService"], age: 9000) })
    #expect(work.suggestions.isEmpty)
  }
}

@Suite struct Reading {
  @Test func argumentsStopBeforeEnvironment() {
    func buffer(_ argc: Int32, _ strings: [String]) -> ArraySlice<UInt8> {
      var bytes = withUnsafeBytes(of: argc) { Array($0) }
      bytes += Array("/usr/bin/node".utf8) + [0, 0, 0]
      for string in strings { bytes += Array(string.utf8) + [0] }
      return bytes[...]
    }
    #expect(ProcessSampler.parseArguments(buffer(3, ["node", "next", "build", "TOKEN=x"]))?.argv == ["node", "next", "build"])
    #expect(ProcessSampler.parseArguments(buffer(3, ["node", "", "build", "TOKEN=x"]))?.argv == ["node", "", "build"])
    #expect(ProcessSampler.parseArguments([1, 0]) == nil)
  }

  @Test func readsWhatAOAScriptsWrite() throws {
    let root = NSTemporaryDirectory() + "syspulse-test-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: root) }
    func write(_ path: String, _ text: String) throws {
      let url = URL(fileURLWithPath: root + "/" + path)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try text.write(to: url, atomically: true, encoding: .utf8)
    }
    try write("slots/0/pid", "5")
    try write("slots/0/run.json", #"{"pid":5,"label":"vitest run","startedAt":1798459000000,"session":"abc"}"#)
    try write("slots/1/pid", "6")
    try write("slots/queue/7-1.json", #"{"pid":7,"label":"analyze","priority":3,"since":1798459000000}"#)
    try write("slots/queue/8-1.json", #"{"pid":8,"label":"release-build","priority":0,"since":1798459900000}"#)
    try write("lock/pid", "9\n")
    try write("lock/live.json", #"{"pid":9,"startedAt":1798459000,"label":"Збірка","hint":"","pct":42,"remS":75}"#)
    try write("renders/11.json", #"{"pid":11,"project":"business","phase":"render","startedAt":1798459000000,"jobs":[{"phase":"render","frame":10,"frames":40}]}"#)
    try write("renders/12.json", #"{"pid":12,"project":"old","finishedAt":1,"jobs":[]}"#)
    let paths = AOAState.Paths(
      slots: root + "/slots", deployLock: root + "/lock", autoDeploy: root + "/auto", renders: root + "/renders")
    let state = AOAState.read(from: paths, now: Date(), alive: { $0 != 6 })
    #expect(state.slots.map(\.pid) == [5])
    #expect(state.queue.map(\.pid) == [8, 7])
    #expect(state.deploy?.progress == 0.42)
    #expect(state.deploy?.frozen == false)
    #expect(state.renders.map(\.frame) == [10])
    #expect(AOAState.readDeploy(from: paths, alive: { _ in false }) == nil)
  }

  /// Віддана застосунком памʼять ще лежить у нього, але зайнятою вже не є.
  @Test func returnedMemoryIsNotUsed() throws {
    let size = 600 << 20
    let block = try #require(mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0))
    defer { munmap(block, size) }
    memset(block, 1, size)
    let metrics = SystemMetrics()
    let before = metrics.collect()
    #expect(madvise(block, size, MADV_FREE_REUSABLE) == 0)
    let after = metrics.collect()
    #expect(after.memReusable > before.memReusable + 300 * mb)
    #expect(after.memUsed + 300 * mb < before.memUsed)
  }

  @Test func processorTimeMatchesTheClock() {
    let sampler = ProcessSampler()
    _ = sampler.sample()
    let start = Date()
    while Date().timeIntervalSince(start) < 0.4 {}
    let mine = sampler.sample().first { $0.pid == getpid() }
    // Один потік крутиться весь проміжок: близько одного ядра, а не 0.02, як було без множника.
    #expect((mine?.cpu ?? 0) > 0.6)
    #expect((mine?.memory ?? 0) > mb)
  }

  @Test func diskWalkerAgreesWithDu() throws {
    let root = NSTemporaryDirectory() + "syspulse-disk-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: root) }
    try FileManager.default.createDirectory(atPath: root + "/a/b", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: root + "/skip", withIntermediateDirectories: true)
    let data = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    try data.write(to: URL(fileURLWithPath: root + "/a/b/one"))
    try data.write(to: URL(fileURLWithPath: root + "/skip/two"))
    link(root + "/a/b/one", root + "/a/hard")
    var linked = Set<UInt64>()
    let sizes = DiskWalker.sizes(under: root, except: [root + "/skip"], linked: &linked)
    #expect(Set(sizes.keys) == ["a"])
    #expect((3_000_000...3_100_000).contains(sizes["a"] ?? 0))
  }
}

@MainActor
@Suite struct Drawing {
  @Test func everySymbolExists() {
    let symbols = JobKind.allCases.map(\.symbol) + ["cpu", "memorychip", "internaldrive", "battery.50percent", "xmark"]
    for symbol in symbols {
      #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(symbol)")
    }
  }

  @Test func menuBarImageFitsBothPairs() {
    let one = MenuBarImage.make([.init(symbol: "memorychip", text: "61%")], alarm: false)
    let two = MenuBarImage.make([.init(symbol: "cpu", text: "7%"), .init(symbol: "memorychip", text: "61%")], alarm: true)
    #expect(two.size.width > one.size.width + 20)
    #expect(one.isTemplate && !two.isTemplate)
    #expect(Format.count(5, "сесія", "сесії", "сесій") == "5 сесій")
  }

  /// SYSPULSE_SHOTS=<тека> - зберегти знімки вікна з вигаданими даними, щоб подивитись очима.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["SYSPULSE_SHOTS"] != nil))
  func snapshots() throws {
    let dir = ProcessInfo.processInfo.environment["SYSPULSE_SHOTS"]!
    var snap = SystemSnapshot()
    snap.cpuTotal = 0.71
    snap.perCore = [0.3, 0.2, 0.4, 0.3, 0.9, 1, 0.8, 0.9, 0.7, 1, 0.9, 0.8]
    snap.coreIsPerformance = Array(repeating: false, count: 4) + Array(repeating: true, count: 8)
    snap.memTotal = 24576 * mb
    snap.memUsed = 17200 * mb
    snap.loadAverage = (9.4, 0, 0)
    snap.diskTotal = 494_000_000_000
    snap.diskFree = 70_000_000_000
    var aoa = AOAState()
    aoa.deploy = .init(pid: 20, frozen: true, stage: "Збірка", hint: "next build", progress: 0.42, remaining: 95, startedAt: Date().addingTimeInterval(-130))
    aoa.renders = [.init(pid: 60, project: "business", phase: "render", frame: 1930, frames: 7766, startedAt: Date().addingTimeInterval(-60))]
    aoa.queue = [
      .init(pid: 40, label: "ios-shturman", priority: 2, since: now, cwd: "/u/Projects/shturman"),
      .init(pid: 41, label: "vitest run", priority: 2, since: now, cwd: "/u/Projects/AOA"),
    ]
    let sessions = [
      session(10, "Оплата частинами на касі"), session(11, "Кімната: двері за NFC", .asking),
      session(12, "Лист після події", .idle, silent: 1200), session(13, "Стара розмова", .idle, silent: 40000),
    ]
    let work = Workload(
      processes: [
        process(10, ["claude"], cpu: 0.4, memory: 420), process(11, ["claude"], memory: 310),
        process(12, ["claude"], memory: 240), process(13, ["claude"], memory: 230),
        process(20, parent: 10, ["bash", "scripts/deploy-local.sh"]),
        process(21, parent: 20, ["node", "node_modules/next/dist/bin/next", "build"], cpu: 5.2, memory: 6100),
        process(60, parent: 11, ["node", "render.mjs", "business"], cwd: "/u/Projects/AOA/design/AOA-video", cpu: 2.4, memory: 1300),
        process(40, ["node", "scripts/heavy-run.mjs", "ios-dev", "bash"]),
        process(41, ["node", "scripts/heavy-run.mjs", "vitest", "vitest"]),
        process(70, ["next-server (v16.2)"], cwd: "/Users/z/Projects/AOA", cpu: 0.1, memory: 1900),
        process(90, ["/Applications/Google Chrome.app/x"], cpu: 0.3, memory: 3300),
        process(91, ["/Applications/Visual Studio Code.app/x"], cpu: 0.2, memory: 2100),
        process(92, ["/System/Library/x"], cpu: 0.2, memory: 1500),
        process(93, ["/Applications/Microsoft Teams.app/Contents/MacOS/MSTeams"], memory: 1500),
        process(94, ["/usr/bin/log", "stream"], memory: 8, age: 90000),
      ] + (200..<230).map { process($0, ["/System/Library/SetStoreUpdateService"], memory: 3, age: 9000) }, sessions: sessions, aoa: aoa, onBattery: false, now: now)
    let disk = DiskUsage()
    for (name, open) in [("panel", nil), ("optimize", nil), ("cpu", .cpu), ("memory", .memory), ("disk", .disk)] as [(String, Metric?)] {
      for dark in [false, true] {
        let content = PanelContent(
          view: .init(snapshot: snap, work: work, onBattery: name == "disk", measuring: false), monitor: Monitor(),
          settings: AppSettings(), disk: disk, open: open, optimizing: name == "optimize")
          .frame(width: 380, height: name == "panel" ? 860 : 580).background(Color(nsColor: .windowBackgroundColor))
        try save(content, dark: dark, to: "\(dir)/\(name)-\(dark ? "dark" : "light").png")
      }
    }
    try save(SettingsWindow(settings: AppSettings()).background(Color(nsColor: .windowBackgroundColor)), dark: false, to: "\(dir)/settings.png")
    let bar = MenuBarImage.make(
      [.init(symbol: "paperplane", text: "42%"), .init(symbol: "cpu", text: "71%"), .init(symbol: "memorychip", text: "70%")], alarm: false)
    try save(Image(nsImage: bar).padding(8).background(Color.white), dark: false, to: "\(dir)/menubar.png")
  }

  private func save(_ view: some View, dark: Bool, to path: String) throws {
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
  }
}

@Suite struct SessionLinkTests {
  @Test func opensInTheWindowThatHoldsTheFolder() {
    let open = ["/p/AOA", "/p/about-me", "/p"]
    #expect(ClaudeSessions.window(for: "/p/AOA/design", among: open) == "/p/AOA")
    #expect(ClaudeSessions.window(for: "/p/AOA-video", among: ["/p/AOA"]) == nil)
    #expect(ClaudeSessions.link("не номер") == nil)
    #expect(ClaudeSessions.link("f7055e5b-287b-4b34-a390-7e1ee976ce81")?.query() == "session=f7055e5b-287b-4b34-a390-7e1ee976ce81")
  }
}
