// swift-tools-version: 6.2
import PackageDescription

// Без `-Ounchecked`: він перетворює помилку арифметики на мовчазне сміття в цифрах, а виграш тут мікросекунди.
let package = Package(
  name: "SysPulse",
  platforms: [.macOS(.v14)],
  targets: [
    .executableTarget(name: "SysPulse", path: "Sources/SysPulse"),
    .testTarget(name: "SysPulseTests", dependencies: ["SysPulse"], path: "Tests/SysPulseTests"),
  ]
)
