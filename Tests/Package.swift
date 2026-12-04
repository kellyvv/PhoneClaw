// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhoneClawCoreTests",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "../LocalPackages/PhoneClawShared"),
    ],
    targets: [
        .testTarget(
            name: "PhoneClawCoreTests",
            dependencies: [
                .product(name: "PhoneClawCore", package: "PhoneClawShared"),
                .product(name: "PhoneClawRemoteProtocol", package: "PhoneClawShared"),
                .product(name: "PhoneClawActivityContract", package: "PhoneClawShared"),
            ],
            path: ".",
            exclude: [
                "AudioTest",
                "fixtures/gemma4_canonical",
            ],
            sources: [
                "Tests/PhoneClawCoreTests",
            ],
            resources: [
                .copy("fixtures/golden_prompts.json"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
