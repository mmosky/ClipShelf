// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "ClipShelf", platforms: [.macOS(.v26)],
    targets: [.executableTarget(name: "ClipShelf")],
    swiftLanguageModes: [.v5]
)
