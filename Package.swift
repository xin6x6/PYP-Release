// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PYP",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "KillSwitchCore"),
        .executableTarget(name: "PYPKillSwitchExtension", dependencies: ["KillSwitchCore"]),
        .executableTarget(name: "PYP", dependencies: ["KillSwitchCore"], resources: [.copy("Assets")]),
    ]
)
