import AppKit
import SwiftUI

/// Рядок у menu bar: іконка й число для процесора та памʼяті, а під час викладки ще й літачок з відсотком.
///
/// `MenuBarExtra` міряє вміст як одну іконку й обрізає все після першої пари "іконка + текст". Тому малюємо одне
/// готове зображення: система бачить одну картинку правильної ширини. Перемальовується, лише коли змінилось число.
struct MenuBarLabel: View {
  @ObservedObject var state: MenuBarState
  @ObservedObject var settings: AppSettings

  var body: some View {
    let value = state.value
    Image(nsImage: MenuBarImage.make(parts(value), alarm: value.alarm))
      .help(value.verdict)
      .accessibilityLabel(
        "Процесор \(value.cpu)%, памʼять \(value.memory)%\(value.deploying ? ", іде викладка" : "")")
  }

  private func parts(_ value: MenuBarState.Value) -> [MenuBarImage.Part] {
    var parts: [MenuBarImage.Part] = []
    if value.deploying {
      parts.append(.init(symbol: JobKind.deploy.symbol, text: value.deployPercent.map { "\($0)%" } ?? ""))
    }
    if settings.menuBarMode.showsCPU { parts.append(.init(symbol: "cpu", text: "\(value.cpu)%")) }
    if settings.menuBarMode.showsMemory { parts.append(.init(symbol: "memorychip", text: "\(value.memory)%")) }
    return parts
  }
}

enum MenuBarImage {
  struct Part: Equatable {
    let symbol: String
    let text: String
  }

  private static let height: CGFloat = 18
  private static let gap: CGFloat = 3
  private static let between: CGFloat = 8

  static func make(_ parts: [Part], alarm: Bool) -> NSImage {
    // Шаблонне зображення система фарбує сама під світлий чи темний рядок; тривога - завжди червона.
    let color: NSColor = alarm ? .systemRed : .black
    let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
      .applying(.init(paletteColors: [color]))

    let drawn = parts.map { part in
      (
        icon: NSImage(systemSymbolName: part.symbol, accessibilityDescription: nil)?
          .withSymbolConfiguration(config),
        text: NSAttributedString(string: part.text, attributes: [.font: font, .foregroundColor: color])
      )
    }
    var width: CGFloat = 0
    for (index, item) in drawn.enumerated() {
      if index > 0 { width += between }
      width += item.icon?.size.width ?? 0
      if item.text.length > 0 { width += gap + ceil(item.text.size().width) }
    }

    let image = NSImage(size: NSSize(width: max(1, ceil(width)), height: height), flipped: false) { _ in
      var x: CGFloat = 0
      for (index, item) in drawn.enumerated() {
        if index > 0 { x += between }
        if let icon = item.icon {
          icon.draw(at: NSPoint(x: x, y: (height - icon.size.height) / 2), from: .zero, operation: .sourceOver, fraction: 1)
          x += icon.size.width
        }
        if item.text.length > 0 {
          x += gap
          let size = item.text.size()
          item.text.draw(at: NSPoint(x: x, y: (height - size.height) / 2))
          x += ceil(size.width)
        }
      }
      return true
    }
    image.isTemplate = !alarm
    return image
  }
}
