import AppKit
import SwiftUI

/// Спільні дрібні елементи. Без анімацій і тіней: кожен зайвий кадр - робота для процесора.
enum Palette {
  static func level(_ level: Int) -> Color {
    level >= 2 ? .red : (level == 1 ? .orange : .green)
  }
}

struct Bar: View {
  let value: Double
  var color: Color = .accentColor

  var body: some View {
    GeometryReader { geometry in
      ZStack(alignment: .leading) {
        Capsule().fill(Color.primary.opacity(0.1))
        Capsule().fill(color).frame(width: max(0, min(1, value)) * geometry.size.width)
      }
    }
    .frame(height: 4)
  }
}

/// Процесор чи памʼять у шапці.
struct Gauge: View {
  let symbol: String
  let title: String
  let value: Double
  let detail: String
  let alarm: Bool
  /// Є що розгорнути; nil - ні.
  var open: Bool?

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 5) {
        Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(.secondary)
        Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
        if let open {
          Image(systemName: open ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
        }
      }
      Text(Format.percent(value)).font(.system(size: 22, weight: .semibold)).monospacedDigit()
      Bar(value: value, color: alarm ? .red : .accentColor)
      Text(detail).font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}

struct SectionTitle: View {
  let text: String
  var trailing: String?

  var body: some View {
    HStack {
      Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
      Spacer()
      if let trailing { Text(trailing).font(.system(size: 10)).monospacedDigit().foregroundStyle(.tertiary) }
    }
  }
}

/// Скільки бере рядок: частка всього процесора (разом дають число з шапки) і памʼять.
struct UsageText: View {
  let usage: Workload.Usage
  let cores: Int
  var measuring = false

  var body: some View {
    HStack(spacing: 8) {
      let share = usage.cpu / Double(max(1, cores))
      if !measuring, share >= 0.005 {
        Text("CPU \(Format.percent(share))")
          .foregroundStyle(share > 0.5 ? Color.orange : Color.secondary)
          .help("Частка всього процесора: \(Format.decimal(usage.cpu)) ядра з \(cores)")
      }
      Text(Format.bytes(usage.memory)).frame(minWidth: 48, alignment: .trailing)
    }
    .font(.system(size: 11))
    .monospacedDigit()
    .fixedSize()
  }
}

/// Зупинка у два кліки на тому самому місці. Окреме вікно підтвердження забрало б фокус, і панель menu bar
/// закрилась би разом із ним.
struct StopButton: View {
  let help: String
  var label: String?
  var force = false
  let action: () -> Void

  @State private var armed = false

  var body: some View {
    Button {
      if armed {
        armed = false
        action()
      } else {
        armed = true
        Task {
          try? await Task.sleep(for: .seconds(3))
          armed = false
        }
      }
    } label: {
      if armed || label != nil {
        Text(armed ? (force ? "Примусово?" : "Точно?") : (label ?? ""))
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(armed ? Color.red : Color.primary)
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .background(RoundedRectangle(cornerRadius: 5).fill((armed ? Color.red : Color.primary).opacity(0.1)))
      } else {
        Image(systemName: "xmark")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(force ? Color.red : Color.secondary)
          .frame(width: 20, height: 20)
          .contentShape(Rectangle())
      }
    }
    .buttonStyle(.plain)
    .fixedSize()
    .help(help)
    .accessibilityLabel(help)
  }
}

/// Коли вікно справді на екрані. `onAppear` тут ненадійний: панель menu bar живе й після закриття.
struct WindowVisibility: NSViewRepresentable {
  let changed: @MainActor (Bool) -> Void

  func makeNSView(context: Context) -> Probe { Probe(changed: changed) }
  func updateNSView(_ view: Probe, context: Context) {}

  final class Probe: NSView {
    private let changed: @MainActor (Bool) -> Void
    private var observer: NSObjectProtocol?

    init(changed: @escaping @MainActor (Bool) -> Void) {
      self.changed = changed
      super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
      if let observer { NotificationCenter.default.removeObserver(observer) }
      observer = nil
      guard let window else { return report(false) }
      observer = NotificationCenter.default.addObserver(
        forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.report(self?.window?.occlusionState.contains(.visible) ?? false) }
      }
      report(window.occlusionState.contains(.visible))
    }

    /// Після поточного проходу SwiftUI: змінювати стан посеред оновлення вигляду не можна.
    private func report(_ visible: Bool) {
      DispatchQueue.main.async { [changed] in changed(visible) }
    }
  }
}
