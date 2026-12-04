// swift-tools-version: 6.0
import PackageDescription

// PhoneClawGateway — macOS 图形客户端
//
// 主窗口 + 菜单栏，运行 MacGateway（Bonjour 广播 + 多提供方路由 + /pair 鉴权），
// 把本机模型服务暴露给局域网内的 PhoneClaw 手机端。

let package = Package(
    name: "PhoneClawGateway",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "../LocalPackages/PhoneClawShared"),
    ],
    targets: [
        .executableTarget(
            name: "PhoneClawGateway",
            dependencies: [
                .product(name: "PhoneClawRemoteProtocol", package: "PhoneClawShared"),
            ],
            path: "Sources/PhoneClawGateway",
            resources: [
                .copy("Resources/AppIcon.icns")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PhoneClawGatewayTests",
            dependencies: [
                "PhoneClawGateway",
                .product(name: "PhoneClawRemoteProtocol", package: "PhoneClawShared"),
            ],
            path: "Tests/PhoneClawGatewayTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
