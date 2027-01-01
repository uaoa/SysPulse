import AppKit
import SwiftUI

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
