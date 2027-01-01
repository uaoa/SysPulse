import AppKit
import SwiftUI

/// Той самий вигляд, що у Вахти (`vahta/Shared/Look.swift`): кільця, іконки на підфарбованому колі, картки. Без анімацій і
/// тіней: кожен зайвий кадр - робота для процесора.
///
/// Колір каже лише про стан: зелений - гаразд, синій - звичайна робота, помаранчевий - зверни увагу, червоний - дій, сірий - тло.
enum Tone {
  case good, calm, notice, alarm, quiet
  var color: Color {
    switch self {
    case .good: return .green
    case .calm: return .blue
    case .notice: return .orange
    case .alarm: return .red
    case .quiet: return .gray
    }
  }
  static func level(_ level: Int) -> Tone { level >= 2 ? .alarm : level == 1 ? .notice : .good }
}

struct Bar: View {
  let value: Double
  var tone: Tone = .calm

  var body: some View {
    GeometryReader { geometry in
      ZStack(alignment: .leading) {
        Capsule().fill(.quaternary)
        Capsule().fill(tone.color).frame(width: max(0, min(1, value)) * geometry.size.width)
      }
    }
    .frame(height: 4)
  }
}

struct Ring: View {
  let share: Double
  let tone: Tone
  let icon: String
  var size: CGFloat = 40

  var body: some View {
    ZStack {
      Circle().stroke(.quaternary, lineWidth: size / 10)
      Circle().trim(from: 0, to: min(1, max(0, share)))
        .stroke(tone.color, style: .init(lineWidth: size / 10, lineCap: .round))
        .rotationEffect(.degrees(-90))
      Image(systemName: icon).font(.system(size: size * 0.38, weight: .medium)).foregroundStyle(tone.color)
    }
    .padding(size / 20)
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }
}

/// Іконка на ледь підфарбованому колі: великий знак стану й знак кожного рядка.
struct Badge: View {
  let icon: String
  let tone: Tone
  var size: CGFloat = 28

  var body: some View {
    Image(systemName: icon)
      .font(.system(size: size * 0.45, weight: .semibold))
      .foregroundStyle(tone == .quiet ? AnyShapeStyle(.secondary) : AnyShapeStyle(tone.color))
      .frame(width: size, height: size)
      .background(tone.color.opacity(0.14), in: .circle)
      .accessibilityHidden(true)
  }
}

/// Процесор, памʼять чи диск: кільце, число, дрібниця. Клік розгортає, чим зайнято.
struct Gauge: View {
  let symbol: String
  let title: String
  let value: Double
  let detail: String
  let tone: Tone
  let open: Bool

  var body: some View {
    VStack(spacing: 6) {
      Ring(share: value, tone: tone, icon: symbol, size: 48)
      VStack(spacing: 0) {
        Text(Format.percent(value)).font(.title3.weight(.semibold)).monospacedDigit()
        Text(title).font(.caption)
        Text(detail).font(.caption).monospacedDigit().foregroundStyle(.secondary)
      }
      .lineLimit(1)
      .minimumScaleFactor(0.8)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 12).padding(.horizontal, 6)
    .background(open ? AnyShapeStyle(tone.color.opacity(0.14)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: .rect(cornerRadius: 12))
    .contentShape(.rect(cornerRadius: 12))
    .accessibilityElement(children: .combine)
  }
}

/// Розділ вікна: заголовок з іконкою і рядки на картці.
struct Card<Content: View>: View {
  let title: String
  let icon: String
  var tone: Tone = .quiet
  var trailing: String?
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 6) {
        Image(systemName: icon).foregroundStyle(tone == .quiet ? AnyShapeStyle(.secondary) : AnyShapeStyle(tone.color)).accessibilityHidden(true)
        Text(title)
        Spacer()
        if let trailing { Text(trailing).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
      }
      .font(.callout.weight(.semibold))
      content
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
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
        // Іконка відрізняє процесор від відсотка готовності поруч.
        Text("\(Image(systemName: "cpu")) \(Format.percent(share))")
          .foregroundStyle(share > 0.5 ? Tone.notice.color : Color.secondary)
          .help("Частка всього процесора: \(Format.decimal(usage.cpu)) ядра з \(cores)")
      }
      Text(Format.bytes(usage.memory)).frame(minWidth: 52, alignment: .trailing)
    }
    .font(.caption)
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
          .font(.caption.weight(.medium))
          .foregroundStyle(armed ? Color.red : Color.primary)
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background(Capsule().fill((armed ? Color.red : Color.primary).opacity(0.1)))
      } else {
        Image(systemName: "xmark")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(force ? Color.red : Color.secondary)
          .frame(width: 24, height: 24)
          .contentShape(Rectangle())
      }
    }
    .buttonStyle(.plain)
    .fixedSize()
    .help(help)
    .accessibilityLabel(help)
  }
}
