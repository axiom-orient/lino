// swift-tools-version: 6.3
import PackageDescription

let package = Package(
  name: "Lino",
  platforms: [.iOS(.v17), .macOS(.v26)],
  products: [.library(name: "Lino", targets: ["Lino"])],
  targets: [
    .target(name: "LinoCore"),
    .target(name: "Lino", dependencies: ["LinoCore"]),
    .testTarget(name: "LinoTests", dependencies: ["Lino"]),
  ],
  swiftLanguageModes: [.v6]
)
