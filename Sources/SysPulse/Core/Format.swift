import Foundation

/// Числа у вигляді, зрозумілому з першого погляду.
enum Format {
  private static let locale = Locale(identifier: "uk_UA")

  static func decimal(_ value: Double) -> String { String(format: "%.1f", locale: locale, value) }

  static func bytes(_ value: UInt64) -> String {
    let gb = Double(value) / 1_073_741_824
    if gb >= 1 { return "\(decimal(gb)) ГБ" }
    let mb = Double(value) / 1_048_576
    if mb >= 1 { return String(format: "%.0f МБ", mb) }
    return String(format: "%.0f КБ", Double(value) / 1024)
  }

  /// Диск рахуємо як Finder: 1 ГБ = 10⁹.
  static func disk(_ value: UInt64) -> String {
    let gb = Double(value) / 1_000_000_000
    return gb >= 10 ? "\(Int(gb.rounded())) ГБ" : "\(decimal(gb)) ГБ"
  }

  /// "1 сесія", "3 сесії", "5 сесій".
  static func count(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
    let tens = n % 100, units = n % 10
    let word = (11...14).contains(tens) ? many : (units == 1 ? one : ((2...4).contains(units) ? few : many))
    return "\(n) \(word)"
  }

  static func percent(_ value: Double) -> String {
    "\(Int((value * 100).rounded()))%"
  }

  /// Тривалість словами: "2 дні", "3 год", "15 хв".
  static func duration(_ seconds: TimeInterval) -> String {
    if seconds < 60 { return "\(Int(seconds)) с" }
    if seconds < 3600 { return "\(Int(seconds / 60)) хв" }
    if seconds < 86400 {
      let hours = Int(seconds / 3600)
      let minutes = Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)
      return minutes > 0 ? "\(hours) год \(minutes) хв" : "\(hours) год"
    }
    let days = Int(seconds / 86400)
    let hours = Int(seconds.truncatingRemainder(dividingBy: 86400) / 3600)
    let word = count(days, "день", "дні", "днів")
    return hours > 0 ? "\(word) \(hours) год" : word
  }

  /// Стан ноута одним рядком. Рівень: 0 - спокійно, 1 - зайнятий, 2 - гальмує.
  static func verdict(_ snap: SystemSnapshot) -> (text: String, level: Int) {
    if snap.pressureLevel >= 4 { return ("Памʼяті не вистачає", 2) }
    if snap.swapOutsPerSec > 200 { return ("Памʼяті не вистачає, пише на диск", 2) }
    if snap.loadPerCore > 1.5 { return ("Процесор перевантажений", 2) }
    if snap.diskFull { return ("Диск майже повний", 2) }
    if snap.pressureLevel >= 2 { return ("Памʼяті обмаль", 1) }
    if snap.cpuTotal > 0.85 { return ("Процесор зайнятий", 1) }
    return ("Усе спокійно", 0)
  }
}
