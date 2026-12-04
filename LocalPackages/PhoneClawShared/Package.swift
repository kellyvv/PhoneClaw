// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhoneClawShared",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "PhoneClawCore",
            targets: ["PhoneClawCore"]
        ),
        .library(
            name: "PhoneClawRemoteProtocol",
            targets: ["PhoneClawRemoteProtocol"]
        ),
        .library(
            name: "PhoneClawActivityContract",
            targets: ["PhoneClawActivityContract"]
        ),
    ],
    targets: [
        .target(
            name: "PhoneClawCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "PhoneClawRemoteProtocol",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "PhoneClawActivityContract",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
