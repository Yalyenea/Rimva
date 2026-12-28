// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Rimva",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Rimva", targets: ["Rimva"])],
    targets: [
        .binaryTarget(
            name: "Sparkle",
            url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.1/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "a2117a9371eae8058cee212525e16c0613b553ab068e66e70642e3b0a3ef9628"
        ),
        .target(name: "RimvaCore", resources: [.process("Resources")]),
        .executableTarget(name: "Rimva", dependencies: ["RimvaCore", "Sparkle"]),
        .testTarget(name: "RimvaCoreTests", dependencies: ["RimvaCore"]),
        .testTarget(name: "RimvaTests", dependencies: ["Rimva"])
    ]
)
