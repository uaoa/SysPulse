import ServiceManagement
import SwiftUI

/// Звичайний запуск - додаток у menu bar; `SysPulse --status` друкує те саме в термінал і виходить.
@main
enum Main {
  @MainActor
  static func main() {
    if CommandLine.arguments.contains("--status") {
      StatusCommand.run()
    } else {
      SysPulseApp.main()
    }
  }
}

struct SysPulseApp: App {
  @StateObject private var monitor = Monitor()
  @StateObject private var settings = AppSettings()
  @StateObject private var disk = DiskUsage()

  var body: some Scene {
    MenuBarExtra {
      DetailView(monitor: monitor, settings: settings, disk: disk)
    } label: {
      MenuBarLabel(state: monitor.menuBar, settings: settings)
    }
    .menuBarExtraStyle(.window)

    Settings { SettingsWindow(settings: settings) }
  }
}

/// Автозапуск при вході через SMAppService - без сторонніх агентів і скриптів.
enum LaunchAtLogin {
  static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
  static func enable() { try? SMAppService.mainApp.register() }
  static func disable() { try? SMAppService.mainApp.unregister() }
}
