// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Lino",
  platforms: [.iOS(.v17), .macOS(.v14)],
  products: [.library(name: "Lino", targets: ["Lino"])],
  targets: [
    .target(name: "Lino"),
    .testTarget(name: "LinoTests", dependencies: ["Lino"]),
  ],
  swiftLanguageModes: [.v6]
)
