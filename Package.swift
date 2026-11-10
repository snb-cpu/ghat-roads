// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "GhatRoads",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "GhatRoads", path: "Sources/GhatRoads")]
)
