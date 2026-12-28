import AppKit
import SwiftUI

/// Налаштування - звичайне вікно macOS, окремо від панелі menu bar.
struct SettingsWindow: View {
  @ObservedObject var settings: AppSettings
  @State private var launchAtLogin = LaunchAtLogin.isEnabled

  var body: some View {
    Form {
      Picker("Угорі екрана", selection: $settings.menuBarMode) {
        ForEach(MenuBarMode.allCases) { Text($0.title).tag($0) }
      }
      .pickerStyle(.radioGroup)
      Toggle("Запускати при вході", isOn: $launchAtLogin)
        .onChange(of: launchAtLogin) { _, on in
          if on { LaunchAtLogin.enable() } else { LaunchAtLogin.disable() }
          launchAtLogin = LaunchAtLogin.isEnabled
        }
      Toggle("Показувати ядра, порти й PID", isOn: $settings.showDetails)
    }
    .padding(24)
    .frame(width: 360)
    .fixedSize()
    .onAppear { launchAtLogin = LaunchAtLogin.isEnabled }
  }
}
