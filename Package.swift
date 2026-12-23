// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "EQ4mac",
    platforms: [.macOS(.v14)],
    targets: [
        // Real-time audio code. Plain C so nothing on the audio thread can allocate or lock.
        .target(name: "EQCore",
                linkerSettings: [.linkedFramework("Accelerate"), .linkedFramework("CoreAudio")]),
        .target(name: "EQKit", dependencies: ["EQCore"]),
        .executableTarget(name: "EQ4mac", dependencies: ["EQKit"]),
        .executableTarget(name: "eqtests", dependencies: ["EQKit", "EQCore"]),
    ]
)
